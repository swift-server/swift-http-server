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

import Logging
import NIOConcurrencyHelpers
import NIOCore
import NIOExtras
import NIOHTTP1
import NIOHTTPTypes
import NIOHTTPTypesHTTP1
import NIOPosix
import NIOSSL
import X509

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer {
    /// An HTTP/1.1 connection vended by the accept loop: the async channel, the signal that its client has stopped
    /// waiting for a response, and the close flag the channel's ``HTTPKeepAliveHandler`` shares with the connection
    /// context.
    struct HTTP1ChildConnection: Sendable {
        let asyncChannel: NIOAsyncChannel<HTTPRequestPart, HTTPResponsePart>
        let clientClosed: AsyncStream<Void>
        let closeFlag: NIOLockedValueBox<Bool>
    }

    /// Serves incoming plaintext HTTP/1.1 connections.
    ///
    /// Each connection is handled concurrently in its own child task. Individual connection errors are handled within
    /// the child tasks and do not affect other connections.
    ///
    /// - Parameters:
    ///   - connectionStream: The stream of incoming HTTP/1.1 connections.
    ///   - connectionHandler: The connection handler invoked for each accepted connection.
    ///
    /// - Throws: If an error occurs while iterating the incoming connection stream.
    func serveInsecureHTTP1_1<Handler: NIOHTTPServerConnectionHandler>(
        connectionStream: NIOAsyncChannelInboundStream<HTTP1ChildConnection>,
        connectionHandler: Handler
    ) async throws {
        // We don't use a `withThrowingDiscardingTaskGroup` here because an error thrown from the body or a child
        // task would immediately propagate upwards, cancelling all child tasks and bringing down the entire server.
        // We instead use a non-throwing discarding task group so that errors in the body (e.g. from iterating
        // `inbound`) must be caught and handled directly.
        let inboundConnectionIterationError = await withDiscardingTaskGroup { group -> (any Error)? in
            do {
                for try await child in connectionStream {
                    let executor = child.asyncChannel.channel.eventLoop as? any TaskExecutor
                    group.addTask(executorPreference: executor) {
                        await self.dispatchPlaintextHTTP1_1Connection(
                            child: child,
                            connectionHandler: connectionHandler
                        )
                    }
                }

                return nil
            } catch {
                return error
            }
        }

        if let inboundConnectionIterationError {
            // The error occurred while iterating the inbound connection stream
            throw inboundConnectionIterationError
        }
    }

    /// Builds the per-connection ``Connection`` and ``ConnectionContext`` for a
    /// plaintext HTTP/1.1 child channel and dispatches to the connection
    /// handler. Errors from the connection handler are logged.
    ///
    /// The dispatcher owns the channel's `executeThenClose` so the
    /// `NIOAsyncWriter` is finished cleanly whether or not the connection
    /// handler called ``Connection/handleRequests(handler:)``.
    private func dispatchPlaintextHTTP1_1Connection<Handler: NIOHTTPServerConnectionHandler>(
        child: sending HTTP1ChildConnection,
        connectionHandler: Handler
    ) async {
        do {
            try await child.asyncChannel.executeThenClose { inbound, outbound in
                let context = NIOHTTPServer.makeHTTP1ConnectionContext(
                    httpVersion: .plaintextHTTP1_1,
                    requestChannel: child.asyncChannel,
                    closeFlag: child.closeFlag,
                    validatedPeerCertificateChain: nil
                )
                let connection = Connection(
                    server: self,
                    context: context,
                    httpProtocol: .http1_1(
                        channel: child.asyncChannel.channel,
                        inbound: inbound,
                        outbound: outbound,
                        clientClosed: child.clientClosed
                    )
                )
                do {
                    try await connectionHandler.handleConnection(connection: connection, context: context)
                } catch {
                    self.logger.debug(
                        "Error thrown by connection handler",
                        error: error
                    )
                }
            }
        } catch {
            self.logger.debug(
                "Error tearing down HTTP/1.1 channel",
                error: error
            )
        }
    }

    /// Adds a child task to `group` that binds a plaintext HTTP/1.1 listener at `address` and serves connections on it
    /// until the task is cancelled or the server shuts down gracefully.
    ///
    /// - Note: The bind address is yielded to the provided `addressContinuation` immediately after the TCP socket has
    ///   been bound.
    func addPlaintextHTTP1_1Listener<Handler: NIOHTTPServerConnectionHandler>(
        to group: inout ThrowingDiscardingTaskGroup<any Error>,
        address: NIOCore.SocketAddress,
        addressContinuation: AsyncThrowingStream<NIOCore.SocketAddress, any Error>.Continuation,
        connectionHandler: Handler
    ) {
        let listeningSocketEventLoop = self.eventLoopGroup.any()
        let listeningSocketExecutor = listeningSocketEventLoop as? any TaskExecutor

        group.addTask(name: "Plaintext HTTP/1.1 over \(address)", executorPreference: listeningSocketExecutor) {
            try await self.withTCPChannel(
                address: address,
                addressContinuation: addressContinuation,
                listeningSocketGroup: listeningSocketEventLoop,
                acceptedConnectionsGroup: self.eventLoopGroup,
                childChannelInitializer: { channel in
                    self.setupHTTP1_1Connection(channel: channel, isSecure: false)
                }
            ) { inbound in
                try await self.serveInsecureHTTP1_1(connectionStream: inbound, connectionHandler: connectionHandler)
            }
        }
    }

    /// Configures the HTTP/1.1 server pipeline and the keep-alive handler, sharing a fresh close flag between the
    /// keep-alive handler (which observes it when writing the next response head) and the eventually-vended
    /// ``HTTP1ChildConnection``.
    func setupHTTP1_1Connection(
        channel: any Channel,
        isSecure: Bool
    ) -> EventLoopFuture<HTTP1ChildConnection> {
        channel.pipeline.configureHTTPServerPipeline().flatMapThrowing {
            let closeFlag = NIOLockedValueBox<Bool>(false)
            try channel.pipeline.syncOperations.addHandler(HTTP1ToHTTPServerCodec(secure: isSecure))
            try channel.pipeline.syncOperations.addHandler(HTTPKeepAliveHandler(closeFlag: closeFlag))
            try channel.pipeline.syncOperations.addTimeoutHandlers(
                self.configuration.connectionTimeouts,
                expectMultipleRequests: true
            )

            // Reports this connection going inactive, so an in-flight request handler can be cancelled. The
            // paired stream is returned alongside the channel, for the request loop to race against. Covers the
            // TLS path too: that reaches here on the same channel after ALPN negotiation.
            let (clientClosed, clientClosedContinuation) = AsyncStream<Void>.makeStream()
            try channel.pipeline.syncOperations.addHandler(
                ClientClosedMonitor(clientClosed: clientClosedContinuation)
            )

            return HTTP1ChildConnection(
                asyncChannel: try NIOAsyncChannel<HTTPRequestPart, HTTPResponsePart>(
                    wrappingChannelSynchronously: channel,
                    configuration: .init(
                        backPressureStrategy: .init(self.configuration.backpressureStrategy),
                        isOutboundHalfClosureEnabled: true
                    )
                ),
                clientClosed: clientClosed,
                closeFlag: closeFlag
            )
        }
    }

    /// Builds a ``ConnectionContext`` for an HTTP/1.1 request channel.
    static func makeHTTP1ConnectionContext(
        httpVersion: HTTPVersion,
        requestChannel: NIOAsyncChannel<HTTPRequestPart, HTTPResponsePart>,
        closeFlag: NIOLockedValueBox<Bool>,
        validatedPeerCertificateChain: X509.ValidatedCertificateChain?
    ) -> ConnectionContext {
        ConnectionContext(
            httpVersion: httpVersion,
            remoteAddress: try? NIOHTTPServer.SocketAddress(requestChannel.channel.remoteAddress),
            localAddress: try? NIOHTTPServer.SocketAddress(requestChannel.channel.localAddress),
            validatedPeerCertificateChain: validatedPeerCertificateChain,
            closeBacking: .http1_1(closeFlag: closeFlag)
        )
    }

    /// Drives the request loop on an HTTP/1.1 connection that may carry
    /// multiple serial requests (keep-alive). Invoked from
    /// ``NIOHTTPServer/Connection/handleRequests(handler:)`` for the
    /// HTTP/1.1 case.
    ///
    /// The caller (the dispatcher) owns the channel's `executeThenClose`,
    /// so this method only iterates inbound requests and writes responses;
    /// it never closes the channel itself. The loop terminates when the
    /// peer closes the connection, the task is cancelled, the handler
    /// signals close (which causes the ``HTTPKeepAliveHandler`` to close
    /// the channel after the response — the next iterator read then returns
    /// `nil`), or an error occurs.
    func handleHTTP1RequestLoop<Handler: HTTPServerRequestHandler>(
        channel: any Channel,
        inbound: NIOAsyncChannelInboundStream<HTTPRequestPart>,
        outbound: NIOAsyncChannelOutboundWriter<HTTPResponsePart>,
        handler: Handler,
        context: ConnectionContext,
        signalledBy clientClosed: AsyncStream<Void>
    ) async
    where
        Handler.RequestContext == RequestContext,
        Handler.Reader == Reader,
        Handler.ResponseSender == ResponseSender
    {
        @Sendable func runLoop() async throws {
            var reuseCoordinator = HTTP1ConnectionReuseCoordinator(
                requestIterator: inbound.makeAsyncIterator(),
                responseWriter: outbound
            )

            requestLoop: while !Task.isCancelled {
                guard let httpRequest = try await reuseCoordinator.nextRequestHead(logger: self.logger) else {
                    break requestLoop
                }

                let requestContext = RequestContext(connectionContext: context, channel: channel)

                guard
                    await self.invokeHTTP1Handler(
                        request: httpRequest,
                        requestContext: requestContext,
                        reuseCoordinator: &reuseCoordinator,
                        handler: handler
                    )
                else {
                    // Handler did not fully consume the request; cannot continue on this
                    // connection.
                    break requestLoop
                }
            }
        }

        do {
            try await withCancellationWhenClientCloses(signalledBy: clientClosed, operation: runLoop)
        } catch {
            self.logger.debug(
                "Error thrown while handling HTTP/1.1 connection",
                error: error
            )
        }
    }
}
