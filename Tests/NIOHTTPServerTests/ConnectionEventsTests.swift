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

import BasicContainers
import Logging
import NIOConcurrencyHelpers
import NIOCore
import NIOEmbedded
import Testing

@testable import NIOHTTPServer

#if HTTP3
import NIOQUICHelpers
#endif

@Suite("Connection events", .timeLimit(.minutes(1)))
struct ConnectionEventsTests {
    static let logger = Logger(label: "ConnectionEventsTests")

    #if HTTP3
    // The remote addresses are what the paths below report, converted the way the server converts them.

    /// The address the client connected from, before any migration.
    @available(anyAppleOS 27.0, *)
    static var originalAddress: NIOHTTPServer.SocketAddress { try! .init(originalPath.remoteAddress) }

    @available(anyAppleOS 27.0, *)
    static var migratedAddress: NIOHTTPServer.SocketAddress { try! .init(migratedPath.remoteAddress) }

    /// A path update reporting `ipAddress` and `port` as the active path.
    @available(anyAppleOS 27.0, *)
    static func path(_ ipAddress: String, port: Int, isValidated: Bool = true) -> QUICPathUpdateEvent {
        // Not `makeAddressResolvingHost`: the system resolver can answer an IPv4 literal with a synthesized IPv6 address
        // (NAT64), which depends on the process and network the tests run in.
        QUICPathUpdateEvent(
            remoteAddress: try! NIOCore.SocketAddress(ipAddress: ipAddress, port: port),
            isValidated: isValidated
        )
    }

    @available(anyAppleOS 27.0, *)
    static var originalPath: QUICPathUpdateEvent { path("203.0.113.7", port: 50000) }

    @available(anyAppleOS 27.0, *)
    static var migratedPath: QUICPathUpdateEvent { path("192.0.2.1", port: 4433) }

    @available(anyAppleOS 27.0, *)
    static var secondMigratedPath: QUICPathUpdateEvent { path("192.0.2.2", port: 4434) }

    /// How long to wait for something that should happen promptly before concluding it never will.
    static let deliveryWindow = Duration.seconds(5)

    // MARK: - The connection channel's handler

    @available(anyAppleOS 27.0, *)
    @Test("An event fired into the connection's pipeline updates its remote address")
    func eventUpdatesRemoteAddress() throws {
        let context = Self.makeContext(path: Self.originalPath)
        let channel = try Self.makeConnectionChannel(keepingCurrent: context)

        channel.pipeline.fireUserInboundEventTriggered(
            Self.migratedPath
        )

        #expect(context.remoteAddress == Self.migratedAddress)
    }

    @available(anyAppleOS 27.0, *)
    @Test("A handler receives the events that happen while its operation runs")
    func handlerReceivesEventsDuringOperation() async throws {
        let context = Self.makeContext(path: Self.originalPath)
        let channel = try Self.makeConnectionChannel(keepingCurrent: context)
        let received = NIOLockedValueBox<[QUICPathUpdateEvent]>([])

        await context.withConnectionEventHandler {
            channel.pipeline.fireUserInboundEventTriggered(
                Self.migratedPath
            )
            channel.pipeline.fireUserInboundEventTriggered(
                Self.secondMigratedPath
            )
        } onEvent: { event in
            received.withLockedValue { $0.append(event) }
        }

        #expect(
            received.withLockedValue { $0 } == [
                Self.originalPath,
                Self.migratedPath,
                Self.secondMigratedPath,
            ]
        )
    }

    @available(anyAppleOS 27.0, *)
    @Test("A handler is first called with the current address, before its operation starts")
    func handlerIsFirstCalledWithCurrentAddressBeforeOperation() async throws {
        let context = Self.makeContext(path: Self.originalPath)
        let received = NIOLockedValueBox<[QUICPathUpdateEvent]>([])

        let receivedWhenOperationStarted = await context.withConnectionEventHandler {
            received.withLockedValue { $0 }
        } onEvent: { event in
            received.withLockedValue { $0.append(event) }
        }

        #expect(receivedWhenOperationStarted == [Self.originalPath])
    }

    @available(anyAppleOS 27.0, *)
    @Test("The first call reflects the address as of registration, not the address the connection started with")
    func firstCallReflectsAddressAtRegistration() async throws {
        let context = Self.makeContext(path: Self.originalPath)
        let channel = try Self.makeConnectionChannel(keepingCurrent: context)
        let received = NIOLockedValueBox<[QUICPathUpdateEvent]>([])

        channel.pipeline.fireUserInboundEventTriggered(
            Self.migratedPath
        )
        await context.withConnectionEventHandler {
        } onEvent: { event in
            received.withLockedValue { $0.append(event) }
        }

        #expect(received.withLockedValue { $0 } == [Self.migratedPath])
    }

    @available(anyAppleOS 27.0, *)
    @Test("A handler isn't called when the address is unknown")
    func handlerIsNotCalledWhenAddressIsUnknown() async throws {
        let context = Self.makeContext(path: nil)
        let received = NIOLockedValueBox<[QUICPathUpdateEvent]>([])

        await context.withConnectionEventHandler {
        } onEvent: { event in
            received.withLockedValue { $0.append(event) }
        }

        #expect(received.withLockedValue { $0 }.isEmpty)
    }

    @available(anyAppleOS 27.0, *)
    @Test("A path being validated is delivered without changing the address, and the first call reports its status")
    func validationIsDeliveredAndReportedInTheFirstCall() async throws {
        let context = Self.makeContext(path: Self.originalPath)
        let channel = try Self.makeConnectionChannel(keepingCurrent: context)
        let received = NIOLockedValueBox<[QUICPathUpdateEvent]>([])
        let unvalidatedMigratedPath = Self.path("192.0.2.1", port: 4433, isValidated: false)

        // The client migrates, and the new path isn't validated yet when the handler is registered.
        channel.pipeline.fireUserInboundEventTriggered(unvalidatedMigratedPath)
        await context.withConnectionEventHandler {
            channel.pipeline.fireUserInboundEventTriggered(Self.migratedPath)
        } onEvent: { event in
            received.withLockedValue { $0.append(event) }
        }

        // The first call reports the path as not validated, and the update that follows reports it validated.
        #expect(received.withLockedValue { $0 } == [unvalidatedMigratedPath, Self.migratedPath])
        #expect(context.remoteAddress == Self.migratedAddress)
    }

    @available(anyAppleOS 27.0, *)
    @Test("A handler registered while events are arriving sees every change exactly once, in order")
    func registrationIsAtomicWithEventDelivery() async throws {
        let eventCount = 3000
        let context = Self.makeContext(path: Self.path("192.0.2.1", port: 0))
        let producerIsDone = NIOLockedValueBox(false)
        let sequences = NIOLockedValueBox<[[Int]]>([])

        await withTaskGroup(of: Void.self) { group in
            // Stands in for the QUIC stack, delivering one numbered event after another from another thread.
            group.addTask {
                for port in 1...eventCount {
                    context.connectionEventReceived(Self.path("192.0.2.1", port: port))
                    await Task.yield()
                }
                producerIsDone.withLockedValue { $0 = true }
            }

            while !producerIsDone.withLockedValue({ $0 }) {
                let ports = NIOLockedValueBox<[Int]>([])
                await context.withConnectionEventHandler {
                    await Task.yield()
                } onEvent: { event in
                    guard let port = event.remoteAddress.port else { return }
                    ports.withLockedValue { $0.append(port) }
                }
                sequences.withLockedValue { $0.append(ports.withLockedValue { $0 }) }
            }
        }

        let allSequences = sequences.withLockedValue { $0 }
        // The events are numbered consecutively, so a handler that missed one, or heard one twice, between its first
        // call and the end of its operation shows up as a step other than +1.
        let brokenSequences = allSequences.filter { ports in
            ports.isEmpty || !zip(ports, ports.dropFirst()).allSatisfy { $1 == $0 + 1 }
        }
        #expect(allSequences.count > 1)
        #expect(brokenSequences.isEmpty, "Saw \(brokenSequences.count) of \(allSequences.count) broken sequences.")
    }

    @available(anyAppleOS 27.0, *)
    @Test("Every registered handler receives each event")
    func everyRegisteredHandlerReceivesEachEvent() async throws {
        let context = Self.makeContext(path: Self.originalPath)
        let channel = try Self.makeConnectionChannel(keepingCurrent: context)
        let receivedByOuter = NIOLockedValueBox<[QUICPathUpdateEvent]>([])
        let receivedByInner = NIOLockedValueBox<[QUICPathUpdateEvent]>([])

        await context.withConnectionEventHandler {
            await context.withConnectionEventHandler {
                channel.pipeline.fireUserInboundEventTriggered(
                    Self.migratedPath
                )
            } onEvent: { event in
                receivedByInner.withLockedValue { $0.append(event) }
            }
        } onEvent: { event in
            receivedByOuter.withLockedValue { $0.append(event) }
        }

        #expect(
            receivedByOuter.withLockedValue { $0 } == [
                Self.originalPath, Self.migratedPath,
            ]
        )
        #expect(
            receivedByInner.withLockedValue { $0 } == [
                Self.originalPath, Self.migratedPath,
            ]
        )
    }

    @available(anyAppleOS 27.0, *)
    @Test("A handler is only told about the address as of registration and the changes during its operation")
    func handlerIgnoresEventsOutsideItsOperation() async throws {
        let context = Self.makeContext(path: Self.originalPath)
        let channel = try Self.makeConnectionChannel(keepingCurrent: context)
        let received = NIOLockedValueBox<[QUICPathUpdateEvent]>([])

        channel.pipeline.fireUserInboundEventTriggered(
            Self.migratedPath
        )
        await context.withConnectionEventHandler {
            channel.pipeline.fireUserInboundEventTriggered(
                Self.secondMigratedPath
            )
        } onEvent: { event in
            received.withLockedValue { $0.append(event) }
        }
        channel.pipeline.fireUserInboundEventTriggered(
            Self.originalPath
        )

        // The change from before the operation isn't replayed as an event, and the one after it isn't delivered.
        #expect(
            received.withLockedValue { $0 } == [
                Self.migratedPath, Self.secondMigratedPath,
            ]
        )
    }

    @available(anyAppleOS 27.0, *)
    @Test("A handler is removed, and the error propagates, when its operation throws")
    func handlerIsRemovedWhenOperationThrows() async throws {
        let context = Self.makeContext(path: Self.originalPath)
        let channel = try Self.makeConnectionChannel(keepingCurrent: context)
        let received = NIOLockedValueBox<[QUICPathUpdateEvent]>([])

        await #expect(throws: TestError.intentional) {
            try await context.withConnectionEventHandler {
                throw TestError.intentional
            } onEvent: { event in
                received.withLockedValue { $0.append(event) }
            }
        }
        channel.pipeline.fireUserInboundEventTriggered(
            Self.migratedPath
        )

        // Only the call made when it was registered: the change fired once the operation had thrown isn't delivered.
        #expect(received.withLockedValue { $0 } == [Self.originalPath])
    }

    @available(anyAppleOS 27.0, *)
    @Test("The operation's result is returned")
    func operationResultIsReturned() async throws {
        let context = Self.makeContext(path: Self.originalPath)

        let result = await context.withConnectionEventHandler {
            "result"
        } onEvent: { _ in
        }

        #expect(result == "result")
    }

    @available(anyAppleOS 27.0, *)
    @Test("An actor-isolated caller can use its isolated state in the operation, which runs on that actor")
    func operationCanUseActorIsolatedState() async throws {
        let context = Self.makeContext(path: Self.originalPath)
        let caller = IsolatedCaller()

        let count = await caller.runOperation(on: context)

        #expect(count == 1)
    }

    @available(anyAppleOS 27.0, *)
    @Test("The remote address is already updated when a handler is called, and can be read from it")
    func remoteAddressIsUpdatedBeforeHandlersAreCalled() async throws {
        let context = Self.makeContext(path: Self.originalPath)
        let channel = try Self.makeConnectionChannel(keepingCurrent: context)
        let addressesSeenByHandler = NIOLockedValueBox<[NIOHTTPServer.SocketAddress?]>([])

        await context.withConnectionEventHandler {
            channel.pipeline.fireUserInboundEventTriggered(
                Self.migratedPath
            )
        } onEvent: { _ in
            // Reading the address from inside a handler mustn't wait for the lock the handler is running under.
            addressesSeenByHandler.withLockedValue { $0.append(context.remoteAddress) }
        }

        // Once for the call made on registration, and once for the change.
        #expect(addressesSeenByHandler.withLockedValue { $0 } == [Self.originalAddress, Self.migratedAddress])
    }

    @available(anyAppleOS 27.0, *)
    @Test("Events carry on down the pipeline")
    func eventsAreForwarded() throws {
        let context = Self.makeContext(path: Self.originalPath)
        let channel = try Self.makeConnectionChannel(keepingCurrent: context)
        let recorder = UserEventRecorder()
        try channel.pipeline.syncOperations.addHandler(recorder)

        channel.pipeline.fireUserInboundEventTriggered(
            Self.migratedPath
        )
        channel.pipeline.fireUserInboundEventTriggered(ChannelEvent.inputClosed)

        #expect(recorder.events.count == 2)
        #expect(recorder.events.first as? QUICPathUpdateEvent == Self.migratedPath)
        #expect(recorder.events.last as? ChannelEvent == .inputClosed)
    }

    // MARK: - End to end

    /// Only HTTP/3 connections can migrate to a new network path, so only their pipelines report connection events.
    @available(anyAppleOS 27.0, *)
    @Test("A request handler observes its connection's remote address changing")
    func requestHandlerObservesRemoteAddressChange() async throws {
        let (server, clientConfiguration) = try TestHelpers.makeServerAndClientConfiguration(
            for: .http3,
            clientLogger: Self.logger,
            serverLogger: Self.logger
        )

        let observed = NIOLockedValueBox<
            (
                firstCall: [QUICPathUpdateEvent], event: QUICPathUpdateEvent?,
                remoteAddress: NIOHTTPServer.SocketAddress?
            )
        >(([], nil, nil))
        let received = NIOLockedValueBox<[QUICPathUpdateEvent]>([])

        try await TestHelpers.withClientServerConnection(
            clientConfiguration: clientConfiguration,
            server: server,
            serverHandler: HTTPServerClosureRequestHandler { _, requestContext, reader, responseSender in
                var reader = reader

                // Stands in for the QUIC stack reporting a migration on the connection carrying this request. The
                // request's stream channel is a child of that connection's channel.
                let connectionChannel = requestContext.channel.parent!
                let (events, eventsContinuation) = AsyncStream.makeStream(of: QUICPathUpdateEvent.self)

                // Only the long-running part of the handler goes inside the operation: it is a closure, so it can use
                // the noncopyable `reader` but cannot consume the `responseSender` that it captures.
                try await requestContext.withConnectionEventHandler {
                    // What `onEvent` was called with before the operation started: the path the client connected on.
                    let firstCall = received.withLockedValue { $0 }

                    connectionChannel.pipeline.fireUserInboundEventTriggered(
                        Self.migratedPath
                    )
                    let event = await Self.firstEvent(of: events, equalTo: Self.migratedPath)
                    observed.withLockedValue { $0 = (firstCall, event, requestContext.remoteAddress) }

                    try await reader.read { _, _ in }
                } onEvent: { event in
                    received.withLockedValue { $0.append(event) }
                    eventsContinuation.yield(event)
                }

                var body = UniqueArray<UInt8>(copying: [])
                try await responseSender.sendAndFinish(.init(status: .ok), buffer: &body)
            }
        ) { _, connection in
            // Read before the request, as in `requestContextReportsAddresses`.
            let clientPort = try #require(connection.localPort)
            try await Self.sendRequestAndAwaitResponse(on: connection, httpVersion: .http3)

            let (firstCall, event, remoteAddress) = observed.withLockedValue { $0 }
            // The QUIC stack sends no event for the path the connection starts on, so the server reports it itself.
            #expect(firstCall.count == 1)
            #expect(firstCall.first?.remoteAddress.port == clientPort)
            #expect(firstCall.first?.isValidated == true)
            #expect(event == Self.migratedPath)
            #expect(remoteAddress == Self.migratedAddress)
        }
    }
    #endif

    @available(anyAppleOS 27.0, *)
    @Test(
        "The request context reports the connection's local and remote addresses",
        arguments: NIOHTTPServer.HTTPVersion.allCases
    )
    func requestContextReportsAddresses(httpVersion: NIOHTTPServer.HTTPVersion) async throws {
        let (server, clientConfiguration) = try TestHelpers.makeServerAndClientConfiguration(
            for: httpVersion,
            clientLogger: Self.logger,
            serverLogger: Self.logger
        )

        let observed = NIOLockedValueBox<
            (localAddress: NIOHTTPServer.SocketAddress?, remoteAddress: NIOHTTPServer.SocketAddress?)
        >((nil, nil))

        try await TestHelpers.withClientServerConnection(
            clientConfiguration: clientConfiguration,
            server: server,
            serverHandler: HTTPServerClosureRequestHandler { _, requestContext, _, responseSender in
                observed.withLockedValue { $0 = (requestContext.localAddress, requestContext.remoteAddress) }

                var body = UniqueArray<UInt8>(copying: [])
                try await responseSender.sendAndFinish(.init(status: .ok), buffer: &body)
            }
        ) { serverAddress, connection in
            // Read before the request: over HTTP/1.1 the request channel is the connection, which the request closes.
            let clientPort = try #require(connection.localPort)
            try await Self.sendRequestAndAwaitResponse(on: connection, httpVersion: httpVersion)

            let (localAddress, remoteAddress) = observed.withLockedValue { $0 }
            #expect(localAddress?.port == serverAddress.port)
            #expect(remoteAddress?.port == clientPort)
        }
    }

    // MARK: - Helpers

    #if HTTP3
    /// A context for an HTTP/3 connection that starts out on `path`. The QUIC stack sends no event for the initial path.
    @available(anyAppleOS 27.0, *)
    private static func makeContext(path: QUICPathUpdateEvent?) -> NIOHTTPServer.ConnectionContext {
        let context = NIOHTTPServer.ConnectionContext(httpVersion: .http3)
        if let path {
            context.connectionEventReceived(path)
        }
        return context
    }

    /// An `EmbeddedChannel` standing in for a connection channel, whose pipeline keeps `context` current.
    @available(anyAppleOS 27.0, *)
    private static func makeConnectionChannel(
        keepingCurrent context: NIOHTTPServer.ConnectionContext
    ) throws -> EmbeddedChannel {
        let channel = EmbeddedChannel()
        try channel.pipeline.syncOperations.addHandler(ConnectionEventsHandler(connectionContext: context))
        return channel
    }

    /// Returns `expected` once `events` yields it, or `nil` if it doesn't arrive within ``deliveryWindow``.
    @available(anyAppleOS 27.0, *)
    private static func firstEvent(
        of events: AsyncStream<QUICPathUpdateEvent>,
        equalTo expected: QUICPathUpdateEvent
    ) async -> QUICPathUpdateEvent? {
        await withTaskGroup(of: QUICPathUpdateEvent?.self) { group in
            group.addTask {
                for await event in events where event == expected {
                    return event
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: Self.deliveryWindow)
                return nil
            }

            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
    #endif

    /// Sends a bodiless `GET` on a new request channel and reads the response through to its end.
    @available(anyAppleOS 27.0, *)
    private static func sendRequestAndAwaitResponse(
        on connection: TestClientConnection,
        httpVersion: NIOHTTPServer.HTTPVersion
    ) async throws {
        let requestChannel = try await connection.makeRequestChannel(expectedHTTPVersion: httpVersion)
        try await requestChannel.executeThenClose { inbound, outbound in
            try await outbound.write(.testHead(method: .get, for: httpVersion))
            try await outbound.write(.end(nil))

            for try await part in inbound {
                if case .end = part { break }
            }
        }
    }
}

#if HTTP3
/// An actor whose isolated state is used by an operation run through `withConnectionEventHandler`.
@available(anyAppleOS 27.0, *)
private actor IsolatedCaller {
    private var count = 0

    func runOperation(on context: NIOHTTPServer.ConnectionContext) async -> Int {
        await context.withConnectionEventHandler {
            // Traps if this isn't running on this actor.
            self.preconditionIsolated()
            self.count += 1
        } onEvent: { _ in
        }

        return self.count
    }
}

/// Records the user inbound events that reach it.
private final class UserEventRecorder: ChannelInboundHandler {
    typealias InboundIn = NIOAny

    private(set) var events: [Any] = []

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        self.events.append(event)
    }
}
#endif

@available(anyAppleOS 27.0, *)
extension TestClientConnection {
    /// The port this client connection is bound to locally.
    var localPort: Int? {
        switch self.connectionProtocol {
        case .http1(let connectionChannel):
            connectionChannel.channel.localAddress?.port
        case .http2(let connectionChannel, _):
            connectionChannel.localAddress?.port
        #if HTTP3
        case .http3(_, let connectionChannel, _):
            connectionChannel.localAddress?.port
        #endif
        }
    }
}
