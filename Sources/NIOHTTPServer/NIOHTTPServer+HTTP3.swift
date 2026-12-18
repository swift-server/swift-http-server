//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift HTTP Server open source project
//
// Copyright (c) 2026 Apple Inc. and the Swift HTTP Server project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of Swift HTTP Server project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

#if HTTP3
import HTTP3
import Logging
import NIOCore
import NIOEmbedded
import NIOExtras
import NIOHTTP3
import NIOHTTPTypes
import NIOPosix
import NIOQUIC
import NIOQUICHelpers
import NIOSSL
import ServiceLifecycle
import X509

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer {
    /// An inbound HTTP/3 request stream.
    struct HTTP3Stream: Sendable {
        /// The stream channel.
        var channel: NIOAsyncChannel<HTTPRequestPart, HTTPResponsePart>

        /// Yields when the client stops waiting for a response, so the request handler can be cancelled.
        /// Paired with the continuation held by this stream's ``ClientClosedMonitor``.
        var clientClosed: AsyncStream<Void>

        #if UnstableHTTPDatagrams
        /// The unreliable datagram stream future. `nil` if HTTP datagram support was not enabled by the server.
        var datagramStreamFuture: EventLoopFuture<HTTP3UnreliableDatagramStream>?
        #endif
    }

    /// An inbound HTTP/3 connection.
    struct HTTP3Connection: Sendable {
        /// The QUIC connection channel.
        var channel: any Channel

        /// The HTTP/3 connection object, for iterating its inbound request streams.
        var connection: HTTP3ServerConnection<HTTP3Stream>

        /// The context built for the connection when its pipeline was set up, which the connection channel's
        /// ``ConnectionEventsHandler`` keeps current.
        var context: ConnectionContext
    }

    func serveHTTP3<Handler: NIOHTTPServerConnectionHandler>(
        connectionStream: AsyncStream<HTTP3Connection>,
        connectionHandler: Handler
    ) async {
        // We don't use a `withThrowingDiscardingTaskGroup` here because an error thrown from the body or a child task
        // would immediately propagate upwards, cancelling all child tasks and bringing down the entire server. We
        // instead use a non-throwing discarding task group so that errors in the body must be caught and handled
        // directly.
        await withDiscardingTaskGroup { connectionGroup in
            for await connection in connectionStream {
                connectionGroup.addTask {
                    await self.dispatchHTTP3Connection(connection, handler: connectionHandler)
                }
            }
        }
    }

    /// Builds the per-connection ``Connection`` for a HTTP/3 connection and dispatches it, alongside its
    /// ``ConnectionContext``, to the connection handler. Errors from the connection handler are logged.
    func dispatchHTTP3Connection<Handler: NIOHTTPServerConnectionHandler>(
        _ http3Connection: HTTP3Connection,
        handler: Handler
    ) async {
        let context = http3Connection.context

        let connection = Connection(
            server: self,
            context: context,
            httpProtocol: .http3(connection: http3Connection.connection, connectionChannel: http3Connection.channel)
        )

        do {
            try await handler.handleConnection(connection: connection, context: context)
        } catch {
            self.logger.debug(
                "Error thrown by connection handler",
                error: error
            )
        }
    }

    /// Drives the request loop on a HTTP/3 connection by iterating the stream channels and handling each stream
    /// concurrently.
    ///
    /// - Note: Stream iteration errors are logged but do not propagate to the caller.
    func handleHTTP3Connection<Handler: HTTPServerRequestHandler>(
        connection: HTTP3ServerConnection<HTTP3Stream>,
        handler: Handler,
        context: ConnectionContext
    ) async
    where
        Handler.RequestContext == RequestContext,
        Handler.Reader == Reader,
        Handler.ResponseSender == ResponseSender
    {
        await withDiscardingTaskGroup { streamGroup in
            for await stream in connection.inbound {
                streamGroup.addTask {
                    await stream.channel.withRequest(
                        clientClosed: stream.clientClosed,
                        logger: self.logger,
                        context: context
                    ) { request, context, inboundIterator, outbound in
                        #if UnstableHTTPDatagrams
                        if let datagramStreamFuture = stream.datagramStreamFuture {
                            await self.invokeDatagramsEnabledHandler(
                                request: request,
                                requestContext: context,
                                inboundIterator: inboundIterator,
                                outbound: outbound,
                                datagramStreamFuture: datagramStreamFuture,
                                handler: handler
                            )
                            return
                        }
                        #endif  // UnstableHTTPDatagrams

                        await self.invokeHandler(
                            request: request,
                            requestContext: context,
                            inboundIterator: inboundIterator,
                            outbound: outbound,
                            handler: handler
                        )
                    }
                }
            }
        }
    }

    /// Binds QUIC listeners to `address` as sibling child tasks of `group`, and returns the address they share.
    ///
    /// Each socket yields its address to `addressContinuation` once bound, and this consumes all of them, so the
    /// caller never publishes an address the group is still binding to.
    func addHTTP3Listeners<Handler: NIOHTTPServerConnectionHandler>(
        to group: inout ThrowingDiscardingTaskGroup<any Error>,
        address: NIOCore.SocketAddress,
        configuration: ListenerConfiguration.HTTP3,
        addressContinuation: AsyncThrowingStream<NIOCore.SocketAddress, any Error>.Continuation,
        addressStreamIterator: inout sending AsyncThrowingStream<NIOCore.SocketAddress, any Error>.AsyncIterator,
        connectionHandler: Handler
    ) async throws -> NIOCore.SocketAddress {
        let (eventLoops, socketGroup) = try self.resolveHTTP3Listeners(
            using: configuration.http3Configuration.quicConfiguration.datagramSocketGroupFactory
        )
        let sharesPort = eventLoops.count > 1

        // We need the resolved address of the first socket to use with the remaining binds.
        self.addHTTP3Listener(
            to: &group,
            address: address,
            eventLoop: eventLoops[0],
            socket: HTTP3ListenerSocket(index: 0, socketGroup: socketGroup, sharesPort: sharesPort),
            configuration: configuration,
            addressContinuation: addressContinuation,
            connectionHandler: connectionHandler
        )
        let resolvedAddress = try await self.nextBoundAddress(from: &addressStreamIterator)

        for (offset, eventLoop) in eventLoops.dropFirst().enumerated() {
            self.addHTTP3Listener(
                to: &group,
                address: resolvedAddress,
                eventLoop: eventLoop,
                socket: HTTP3ListenerSocket(index: offset + 1, socketGroup: socketGroup, sharesPort: sharesPort),
                configuration: configuration,
                addressContinuation: addressContinuation,
                connectionHandler: connectionHandler
            )
        }

        // Await and discard the remaining addresses so that all sockets are bound when we return from this function.
        for _ in eventLoops.dropFirst() {
            _ = try await self.nextBoundAddress(from: &addressStreamIterator)
        }

        return resolvedAddress
    }

    /// Asks the socket group factory how many datagram sockets to bind, and returns the event loops to bind
    /// them on.
    ///
    /// With no factory, or one that declines, we fall back to a single socket, on the next available event loop.
    func resolveHTTP3Listeners(
        using factory: QUICDatagramSocketGroupFactory?
    ) throws -> (eventLoops: [any EventLoop], socketGroup: (any QUICDatagramSocketGroup)?) {
        let eventLoops = Array(self.eventLoopGroup.makeIterator())

        guard let factory,
            let socketGroup = try factory.makeSocketGroup(
                availableEventLoops: eventLoops.count,
                logger: self.logger
            )
        else {
            return ([self.eventLoopGroup.next()], nil)
        }

        let socketCount = socketGroup.socketCount
        guard socketCount > 0, socketCount <= eventLoops.count else {
            throw NIOHTTPServerConfigurationError.datagramSocketGroupCountOutOfRange(
                requested: socketCount,
                available: eventLoops.count
            )
        }
        return (Array(eventLoops.prefix(socketCount)), socketGroup)
    }

    /// Adds a child task to `group` that binds a QUIC listener at `address` on `eventLoop` and serves HTTP/3
    /// connections on it until the task is cancelled or the server shuts down gracefully.
    ///
    /// - Note: The bind address is yielded to the provided `addressContinuation` immediately after the UDP socket has
    ///   been bound.
    func addHTTP3Listener<Handler: NIOHTTPServerConnectionHandler>(
        to group: inout ThrowingDiscardingTaskGroup<any Error>,
        address: NIOCore.SocketAddress,
        eventLoop: any EventLoop,
        socket: HTTP3ListenerSocket,
        configuration: ListenerConfiguration.HTTP3,
        addressContinuation: AsyncThrowingStream<NIOCore.SocketAddress, any Error>.Continuation,
        connectionHandler: Handler
    ) {
        let executor = eventLoop as? any TaskExecutor
        group.addTask(name: "HTTP/3 over \(address) on \(eventLoop)", executorPreference: executor) {
            try await self.withHTTP3Channel(
                address: address,
                eventLoop: eventLoop,
                socket: socket,
                configuration: configuration,
                addressContinuation: addressContinuation
            ) { _, connectionStream in
                await self.serveHTTP3(
                    connectionStream: connectionStream,
                    connectionHandler: connectionHandler
                )
            }
        }
    }

    /// Provides a configured HTTP/3 channel and the sequence of its inbound connections. The underlying socket is
    /// closed when either returning or throwing from the `body` closure.
    func withHTTP3Channel(
        address: NIOCore.SocketAddress,
        eventLoop: any EventLoop,
        socket: HTTP3ListenerSocket,
        configuration: ListenerConfiguration.HTTP3,
        addressContinuation: AsyncThrowingStream<NIOCore.SocketAddress, any Error>.Continuation,
        _ body: (any Channel, AsyncStream<HTTP3Connection>) async throws -> Void
    ) async throws {
        var bootstrap = DatagramBootstrap(group: eventLoop)

        if socket.sharesPort {
            bootstrap = bootstrap.channelOption(ChannelOptions.socketOption(.so_reuseport), value: 1)
        }

        let quicChannel: any Channel
        let connectionStream: AsyncStream<HTTP3Connection>

        do {
            (quicChannel, connectionStream) = try await bootstrap.bind(to: address) { channel in
                channel.eventLoop.makeCompletedFuture {
                    // Set don't fragment on IP sockets for QUIC per RFC 9000, § 14.
                    switch address {
                    case .v4, .v6:
                        try QUICDontFragment.set(on: channel)
                    case .unixDomainSocket:
                        break
                    }
                    let connectionStream = try self.setupQUICChannel(
                        channel: channel,
                        configuration: configuration,
                        socket: socket
                    )
                    return (channel, connectionStream)
                }
            }
        } catch {
            addressContinuation.finish(throwing: error)
            throw error
        }

        try await withTaskCancellationHandler {
            try await withGracefulShutdownHandler {
                if Task.isCancelled || Task.isShuttingDownGracefully {
                    // The cancellation/shutdown handler will have closed the socket. Just await the closeFuture here.
                    try? await quicChannel.closeFuture.get()
                    return
                }

                guard let localAddress = quicChannel.localAddress else {
                    addressContinuation.finish(throwing: ListeningAddressError.addressOrPortNotAvailable)
                    throw ListeningAddressError.addressOrPortNotAvailable
                }

                // A socket does not join its real reuseport group until it is bound, so this comes after the bind.
                if let socketGroup = socket.socketGroup {
                    do {
                        try await quicChannel.eventLoop.submit {
                            let adopted: Void? = try quicChannel.pipeline.syncOperations
                                .withUnsafeTransportIfAvailable(of: NIOBSDSocket.Handle.self) { socketFD in
                                    try socketGroup.socketBound(socketFD, socketIndex: socket.index)
                                }
                            guard adopted != nil else {
                                preconditionFailure("The channel does not expose its underlying socket handle.")
                            }
                        }.get()
                    } catch {
                        addressContinuation.finish(throwing: error)
                        try? await quicChannel.close()
                        throw error
                    }
                }

                addressContinuation.yield(localAddress)

                do {
                    try await body(quicChannel, connectionStream)
                } catch {
                    try? await quicChannel.close()
                    throw error
                }

                try? await quicChannel.close()
            } onGracefulShutdown: {
                addressContinuation.finish(throwing: ListeningAddressError.serverClosed)
                quicChannel.pipeline.fireUserInboundEventTriggered(ChannelShouldQuiesceEvent())
            }
        } onCancel: {
            addressContinuation.finish(throwing: ListeningAddressError.serverClosed)
            quicChannel.close(promise: nil)
        }
    }

    /// Installs the QUIC handler on a bound datagram channel and returns the sequence of its inbound HTTP/3
    /// connections, which finishes once the QUIC handler stops accepting new connections.
    ///
    /// The QUIC connection channels `QUICHandler` creates are children of this datagram channel and run on its
    /// event loop, so a connection's whole lifetime stays on one loop.
    func setupQUICChannel(
        channel: any Channel,
        configuration: ListenerConfiguration.HTTP3,
        socket: HTTP3ListenerSocket
    ) throws -> AsyncStream<HTTP3Connection> {
        let (connectionStream, connectionsContinuation) = AsyncStream<HTTP3Connection>.makeStream()

        #if UnstableHTTPDatagrams
        let quicConfiguration = QUICConfiguration(
            configuration.http3Configuration.quicConfiguration,
            authenticationConfiguration: configuration.authenticationConfiguration,
            datagramConfiguration: configuration.http3Configuration.datagramConfiguration
        )
        #else
        let quicConfiguration = QUICConfiguration(
            configuration.http3Configuration.quicConfiguration,
            authenticationConfiguration: configuration.authenticationConfiguration
        )
        #endif

        let connectionIDGenerator =
            if let group = socket.socketGroup {
                group.makeConnectionIDGenerator(socketIndex: socket.index)
            } else {
                QUICConnectionID.RandomGenerator()
            }

        let quicHandler = QUICHandler(
            channel: channel,
            quicConfiguration: quicConfiguration,
            connectionLimits: QUICConnectionLimits(self.configuration.connectionLimits?.quic),
            // TODO: mTLS is not yet supported by NIOQUIC so we don't specify a value for `asyncVerifier`.
            asyncVerifier: nil,
            authenticator: configuration.quicAuthenticator,
            logger: self.logger,
            inboundConnectionInitializer: { connectionChannel, streamCreator in
                connectionChannel.eventLoop.makeCompletedFuture {
                    let context = ConnectionContext(
                        httpVersion: .http3,
                        remoteAddress: try? NIOHTTPServer.SocketAddress(connectionChannel.remoteAddress),
                        localAddress: try? NIOHTTPServer.SocketAddress(connectionChannel.localAddress),
                        validatedPeerCertificateChain: nil
                    )

                    // First in the pipeline, so that it sees the events the QUIC stack fires into the connection channel
                    // before any other handler can consume them.
                    let eventsHandler = ConnectionEventsHandler(connectionContext: context)
                    try connectionChannel.pipeline.syncOperations.addHandler(eventsHandler)

                    let connection = try self.setupHTTP3Connection(
                        http3Configuration: configuration.http3Configuration,
                        connectionChannel: connectionChannel,
                        streamCreator: streamCreator
                    )

                    // Don't hand the connection over yet: this initializer runs when the connection is created,
                    // before its handshake completes. See `HTTP3ConnectionActivationHandler`. It goes right after the
                    // events handler, which has to stay first.
                    try connectionChannel.pipeline.syncOperations.addHandler(
                        HTTP3ConnectionActivationHandler(
                            connection: HTTP3Connection(
                                channel: connectionChannel,
                                connection: connection,
                                context: context
                            ),
                            connectionsContinuation: connectionsContinuation
                        ),
                        position: .after(eventsHandler)
                    )
                }
            },
            inboundStreamInitializer: { streamChannel in
                do {
                    let http3Handler = try streamChannel.parent!.pipeline.syncOperations.handler(
                        type: HTTP3ConnectionHandler<
                            NIOQUIC.QUICStreamCreator,
                            HTTP3AsyncInboundStreamInitializer<HTTP3Stream>
                        >.self
                    )
                    return http3Handler.inboundStreamReceived(streamChannel)
                } catch {
                    return streamChannel.eventLoop.makeFailedFuture(error)
                }
            },
            noMoreConnections: {
                connectionsContinuation.finish()
            },
            connectionIDGenerator: connectionIDGenerator
        )

        try channel.pipeline.syncOperations.addHandler(quicHandler)

        return connectionStream
    }

    /// Configures the connection channel pipeline to serve HTTP/3, and returns the connection object.
    func setupHTTP3Connection(
        http3Configuration: NIOHTTPServerConfiguration.HTTP3,
        connectionChannel: any Channel,
        streamCreator: NIOQUIC.QUICStreamCreator,
    ) throws -> HTTP3ServerConnection<HTTP3Stream> {
        let connectionEventLoop = connectionChannel.eventLoop

        #if UnstableHTTPDatagrams
        let datagramsNegotiatedPromise =
            http3Configuration.datagramConfiguration.map { _ in connectionEventLoop.makePromise(of: Void.self) }
        let connectionManager = HTTP3ConnectionManager(
            eventLoop: connectionEventLoop,
            logger: self.logger,
            datagramsNegotiatedPromise: datagramsNegotiatedPromise
        )
        let loopBoundManager = NIOLoopBound(connectionManager, eventLoop: connectionChannel.eventLoop)
        #else
        let connectionManager = HTTP3ConnectionManager(eventLoop: connectionEventLoop, logger: self.logger)
        #endif

        var h3ServerConfig = HTTP3ServerConfiguration(http3Configuration)
        h3ServerConfig.rttProvider = {
            guard let syncOptions = connectionChannel.syncOptions else {
                // We should never reach this case; connection channels are `ChildChannel`s and
                // `ChildChannel` implements `syncOptions`.
                preconditionFailure("The connection channel does not have syncOptions set.")
            }

            guard let rtt = try? syncOptions.getOption(.rttEstimate) else {
                // Use the fallback RTT if there is an error obtaining the RTT estimate channel option.
                return NIOHTTPServerConfiguration.HTTP3.fallbackConnectionRTT
            }

            return rtt
        }

        #if UnstableHTTPDatagrams
        let h3Settings = HTTP3Settings(
            http3Configuration.connectionSettings,
            supportsDatagrams: http3Configuration.datagramConfiguration != nil
        )
        #else
        let h3Settings = HTTP3Settings(http3Configuration.connectionSettings)
        #endif

        let connection = try connectionChannel.pipeline.syncOperations.configureAsyncHTTP3ServerPipeline(
            configuration: h3ServerConfig,
            settings: h3Settings,
            streamCreator: streamCreator,
            logger: self.logger,
            streamInitializer: { streamInitializerParameters in
                let streamChannel = streamInitializerParameters.channel

                return streamChannel.eventLoop.makeCompletedFuture {
                    #if UnstableHTTPDatagrams
                    guard let datagramConfiguration = http3Configuration.datagramConfiguration,
                        let negotiationPromise = datagramsNegotiatedPromise
                    else {
                        let stream = try self.setupHTTP3Stream(streamChannel: streamChannel)
                        return HTTP3Stream(channel: stream.channel, clientClosed: stream.clientClosed)
                    }

                    // Create the unreliable stream only when we know the peer supports receiving datagrams.
                    let datagramStreamFuture = negotiationPromise.futureResult.map { _ in
                        let datagramStream = HTTP3UnreliableDatagramStream(
                            streamID: streamInitializerParameters.streamID,
                            connectionChannel: connectionChannel,
                            maxBufferedDatagrams: datagramConfiguration.maxBufferedStreamDatagrams
                        )
                        loopBoundManager.value.register(datagramStream: datagramStream)

                        return datagramStream
                    }

                    datagramStreamFuture.and(streamChannel.closeFuture).whenComplete { _ in
                        loopBoundManager.value.deregister(streamID: streamInitializerParameters.streamID)
                    }

                    let stream = try self.setupHTTP3Stream(streamChannel: streamChannel)
                    return HTTP3Stream(
                        channel: stream.channel,
                        clientClosed: stream.clientClosed,
                        datagramStreamFuture: datagramStreamFuture
                    )
                    #else
                    let stream = try self.setupHTTP3Stream(streamChannel: streamChannel)
                    return HTTP3Stream(channel: stream.channel, clientClosed: stream.clientClosed)
                    #endif
                }
            }
        )

        #if UnstableHTTPDatagrams
        try connectionChannel.pipeline.syncOperations.addHandler(loopBoundManager.value)
        #else
        try connectionChannel.pipeline.syncOperations.addHandler(connectionManager)
        #endif

        return connection
    }

    /// Configures the pipeline for an inbound HTTP/3 stream channel and wraps it in a `NIOAsyncChannel`.
    func setupHTTP3Stream(
        streamChannel: any Channel
    ) throws -> (
        channel: NIOAsyncChannel<HTTPRequestPart, HTTPResponsePart>, clientClosed: AsyncStream<Void>
    ) {
        try streamChannel.pipeline.syncOperations.addReadTimeoutHandlers(
            self.configuration.connectionTimeouts,
            expectMultipleRequests: false
        )

        // Opt into half-closure semantics for STOP_SENDING, so that frame half-closes our write
        // side and arrives as a `QUICStopSendingEvent` instead of tearing the stream down.
        try streamChannel.syncOptions?.setOption(.halfCloseOnStopSending, value: true)

        // Reports this stream going inactive, so an in-flight request handler can be cancelled. The paired
        // stream is returned alongside the channel, for the request handling to race against.
        let (clientClosed, clientClosedContinuation) = AsyncStream<Void>.makeStream()
        try streamChannel.pipeline.syncOperations.addHandler(
            ClientClosedMonitor(clientClosed: clientClosedContinuation)
        )

        return (
            channel: try NIOAsyncChannel<HTTPRequestPart, HTTPResponsePart>(
                wrappingChannelSynchronously: streamChannel,
                configuration: .init(
                    backPressureStrategy: .init(self.configuration.backpressureStrategy),
                    isOutboundHalfClosureEnabled: true
                )
            ),
            clientClosed: clientClosed
        )
    }
}

/// Identifies one of the datagram sockets bound for a bind target, and the group it belongs to.
@available(anyAppleOS 27.0, *)
struct HTTP3ListenerSocket: Sendable {
    /// The index of this socket within its associated group (will be zero if there is no group).
    var index: Int

    /// The associated socket group for this bind target, if any.
    var socketGroup: (any QUICDatagramSocketGroup)?

    /// Whether this socket is is part of a reuseport group with more than one socket.
    ///
    /// Although `QUICDatagramSocketGroup.socketCount` exists, we store the server-derived value here so constructing a
    /// consistent reuseport group is not dependent on a well-behaved protocol conformance.
    var sharesPort: Bool

    init(index: Int, socketGroup: (any QUICDatagramSocketGroup)?, sharesPort: Bool) {
        if sharesPort { precondition(socketGroup != nil) }
        self.index = index
        self.socketGroup = socketGroup
        self.sharesPort = sharesPort
    }
}

/// Hands an HTTP/3 connection to the server once its QUIC connection channel is active.
///
/// QUIC runs the connection initializer as soon as a connection is created, which is before its handshake has
/// completed. NIOHTTP3 only treats the connection as open once the channel becomes active, and until then it ignores a
/// graceful shutdown request (`ChannelShouldQuiesceEvent`). Handing the connection to a connection handler any earlier
/// would let it call ``NIOHTTPServer/Connection/Lifecycle/triggerGracefulShutdown()`` on a connection that silently
/// drops the request. HTTP/1.1 and HTTP/2 connections are handed over only once established, so this brings HTTP/3 in line.
///
/// A connection that never becomes active (for example, because its handshake fails) is never handed over, so the
/// connection handler is not invoked for it.
@available(anyAppleOS 27.0, *)
private final class HTTP3ConnectionActivationHandler: ChannelInboundHandler {
    typealias InboundIn = NIOAny

    private let connection: NIOHTTPServer.HTTP3Connection
    private let connectionsContinuation: AsyncStream<NIOHTTPServer.HTTP3Connection>.Continuation
    private var hasHandedOver = false

    init(
        connection: NIOHTTPServer.HTTP3Connection,
        connectionsContinuation: AsyncStream<NIOHTTPServer.HTTP3Connection>.Continuation
    ) {
        self.connection = connection
        self.connectionsContinuation = connectionsContinuation
    }

    func handlerAdded(context: ChannelHandlerContext) {
        if context.channel.isActive {
            self.handOver(eventLoop: context.eventLoop)
        }
    }

    func channelActive(context: ChannelHandlerContext) {
        self.handOver(eventLoop: context.eventLoop)
        context.fireChannelActive()
    }

    private func handOver(eventLoop: any EventLoop) {
        guard !self.hasHandedOver else { return }
        self.hasHandedOver = true

        let connection = self.connection
        let connectionsContinuation = self.connectionsContinuation

        // Hop to the next event loop task: NIOHTTP3 initializes its connection state while handling this same
        // `channelActive`, and that must have finished before a connection handler can run.
        eventLoop.execute {
            connectionsContinuation.yield(connection)
        }
    }
}

#endif  // HTTP3
