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

    /// The path the client connected on, before any migration.
    @available(anyAppleOS 27.0, *)
    static var originalPath: NIOHTTPServer.RemotePath {
        .init(address: .ipv4(host: "203.0.113.7", port: 50000), validation: .validated)
    }

    @available(anyAppleOS 27.0, *)
    static var migratedPath: NIOHTTPServer.RemotePath {
        .init(address: .ipv4(host: "192.0.2.1", port: 4433), validation: .validated)
    }

    @available(anyAppleOS 27.0, *)
    static var secondMigratedPath: NIOHTTPServer.RemotePath {
        .init(address: .ipv4(host: "192.0.2.2", port: 4434), validation: .validated)
    }

    /// How long to wait for something that should happen promptly before concluding it never will.
    static let deliveryWindow = Duration.seconds(5)

    // MARK: - The context

    @available(anyAppleOS 27.0, *)
    @Test("An event received by the context updates its remote path")
    func eventUpdatesRemotePath() {
        let context = NIOHTTPServer.ConnectionContext(httpVersion: .http2, remotePath: Self.originalPath)

        context.connectionEventReceived(.networkPathChange(Self.migratedPath))

        #expect(context.remotePath == Self.migratedPath)
    }

    @available(anyAppleOS 27.0, *)
    @Test("A handler receives the events that happen while its operation runs")
    func handlerReceivesEventsDuringOperation() async throws {
        let context = NIOHTTPServer.ConnectionContext(httpVersion: .http2, remotePath: Self.originalPath)
        let received = NIOLockedValueBox<[NIOHTTPServer.ConnectionEvent]>([])

        await context.withConnectionEventHandler {
            context.connectionEventReceived(.networkPathChange(Self.migratedPath))
            context.connectionEventReceived(.networkPathChange(Self.secondMigratedPath))
        } onEvent: { event in
            received.withLockedValue { $0.append(event) }
        }

        #expect(
            received.withLockedValue { $0 } == [
                .networkPathChange(Self.originalPath),
                .networkPathChange(Self.migratedPath),
                .networkPathChange(Self.secondMigratedPath),
            ]
        )
    }

    @available(anyAppleOS 27.0, *)
    @Test("A handler is first called with the current path, before its operation starts")
    func handlerIsFirstCalledWithCurrentPathBeforeOperation() async throws {
        let context = NIOHTTPServer.ConnectionContext(httpVersion: .http2, remotePath: Self.originalPath)
        let received = NIOLockedValueBox<[NIOHTTPServer.ConnectionEvent]>([])

        let receivedWhenOperationStarted = await context.withConnectionEventHandler {
            received.withLockedValue { $0 }
        } onEvent: { event in
            received.withLockedValue { $0.append(event) }
        }

        #expect(receivedWhenOperationStarted == [.networkPathChange(Self.originalPath)])
    }

    @available(anyAppleOS 27.0, *)
    @Test("The first call reflects the path as of registration, not the path the connection started on")
    func firstCallReflectsPathAtRegistration() async throws {
        let context = NIOHTTPServer.ConnectionContext(httpVersion: .http2, remotePath: Self.originalPath)
        let received = NIOLockedValueBox<[NIOHTTPServer.ConnectionEvent]>([])

        context.connectionEventReceived(.networkPathChange(Self.migratedPath))
        await context.withConnectionEventHandler {
        } onEvent: { event in
            received.withLockedValue { $0.append(event) }
        }

        #expect(received.withLockedValue { $0 } == [.networkPathChange(Self.migratedPath)])
    }

    @available(anyAppleOS 27.0, *)
    @Test("A handler isn't called when the path is unknown")
    func handlerIsNotCalledWhenPathIsUnknown() async throws {
        let context = NIOHTTPServer.ConnectionContext(httpVersion: .http2, remotePath: nil)
        let received = NIOLockedValueBox<[NIOHTTPServer.ConnectionEvent]>([])

        await context.withConnectionEventHandler {
        } onEvent: { event in
            received.withLockedValue { $0.append(event) }
        }

        #expect(received.withLockedValue { $0 }.isEmpty)
    }

    @available(anyAppleOS 27.0, *)
    @Test("A path being validated is delivered and updates the path's validation; the first call reports its status")
    func validationIsDeliveredAndReportedInTheFirstCall() async throws {
        let context = NIOHTTPServer.ConnectionContext(httpVersion: .http2, remotePath: Self.originalPath)
        let received = NIOLockedValueBox<[NIOHTTPServer.ConnectionEvent]>([])
        let unvalidatedMigratedPath = NIOHTTPServer.RemotePath(
            address: Self.migratedPath.address,
            validation: .unvalidated
        )

        // The client migrates, and the new path isn't validated yet when the handler is registered.
        context.connectionEventReceived(.networkPathChange(unvalidatedMigratedPath))
        #expect(context.remotePath == unvalidatedMigratedPath)

        await context.withConnectionEventHandler {
            context.connectionEventReceived(.networkPathChange(Self.migratedPath))
        } onEvent: { event in
            received.withLockedValue { $0.append(event) }
        }

        // The first call reports the path as not validated, and the update that follows reports it validated.
        #expect(
            received.withLockedValue { $0 } == [
                .networkPathChange(unvalidatedMigratedPath), .networkPathChange(Self.migratedPath),
            ]
        )
        #expect(context.remotePath == Self.migratedPath)
    }

    @available(anyAppleOS 27.0, *)
    @Test("A handler registered while events are arriving sees every change exactly once, in order")
    func registrationIsAtomicWithEventDelivery() async throws {
        let eventCount = 3000
        let context = NIOHTTPServer.ConnectionContext(
            httpVersion: .http2,
            remotePath: .init(address: .ipv4(host: "192.0.2.1", port: 0), validation: .validated)
        )
        let producerIsDone = NIOLockedValueBox(false)
        let sequences = NIOLockedValueBox<[[Int]]>([])

        await withTaskGroup(of: Void.self) { group in
            // Stands in for the QUIC stack, delivering one numbered event after another from another thread.
            group.addTask {
                for port in 1...eventCount {
                    context.connectionEventReceived(
                        .networkPathChange(
                            .init(address: .ipv4(host: "192.0.2.1", port: port), validation: .validated)
                        )
                    )
                    await Task.yield()
                }
                producerIsDone.withLockedValue { $0 = true }
            }

            while !producerIsDone.withLockedValue({ $0 }) {
                let ports = NIOLockedValueBox<[Int]>([])
                await context.withConnectionEventHandler {
                    await Task.yield()
                } onEvent: { event in
                    guard case .networkPathChange(let path) = event, let port = path.address.port else { return }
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
        let context = NIOHTTPServer.ConnectionContext(httpVersion: .http2, remotePath: Self.originalPath)
        let receivedByOuter = NIOLockedValueBox<[NIOHTTPServer.ConnectionEvent]>([])
        let receivedByInner = NIOLockedValueBox<[NIOHTTPServer.ConnectionEvent]>([])

        await context.withConnectionEventHandler {
            await context.withConnectionEventHandler {
                context.connectionEventReceived(.networkPathChange(Self.migratedPath))
            } onEvent: { event in
                receivedByInner.withLockedValue { $0.append(event) }
            }
        } onEvent: { event in
            receivedByOuter.withLockedValue { $0.append(event) }
        }

        #expect(
            receivedByOuter.withLockedValue { $0 } == [
                .networkPathChange(Self.originalPath), .networkPathChange(Self.migratedPath),
            ]
        )
        #expect(
            receivedByInner.withLockedValue { $0 } == [
                .networkPathChange(Self.originalPath), .networkPathChange(Self.migratedPath),
            ]
        )
    }

    @available(anyAppleOS 27.0, *)
    @Test("A handler is only told about the path as of registration and the changes during its operation")
    func handlerIgnoresEventsOutsideItsOperation() async throws {
        let context = NIOHTTPServer.ConnectionContext(httpVersion: .http2, remotePath: Self.originalPath)
        let received = NIOLockedValueBox<[NIOHTTPServer.ConnectionEvent]>([])

        context.connectionEventReceived(.networkPathChange(Self.migratedPath))
        await context.withConnectionEventHandler {
            context.connectionEventReceived(.networkPathChange(Self.secondMigratedPath))
        } onEvent: { event in
            received.withLockedValue { $0.append(event) }
        }
        context.connectionEventReceived(.networkPathChange(Self.originalPath))

        // The change from before the operation isn't replayed as an event, and the one after it isn't delivered.
        #expect(
            received.withLockedValue { $0 } == [
                .networkPathChange(Self.migratedPath), .networkPathChange(Self.secondMigratedPath),
            ]
        )
    }

    @available(anyAppleOS 27.0, *)
    @Test("A handler is removed, and the error propagates, when its operation throws")
    func handlerIsRemovedWhenOperationThrows() async throws {
        let context = NIOHTTPServer.ConnectionContext(httpVersion: .http2, remotePath: Self.originalPath)
        let received = NIOLockedValueBox<[NIOHTTPServer.ConnectionEvent]>([])

        await #expect(throws: TestError.intentional) {
            try await context.withConnectionEventHandler {
                throw TestError.intentional
            } onEvent: { event in
                received.withLockedValue { $0.append(event) }
            }
        }
        context.connectionEventReceived(.networkPathChange(Self.migratedPath))

        // Only the call made when it was registered: the change received once the operation had thrown isn't delivered.
        #expect(received.withLockedValue { $0 } == [.networkPathChange(Self.originalPath)])
    }

    @available(anyAppleOS 27.0, *)
    @Test("The operation's result is returned")
    func operationResultIsReturned() async throws {
        let context = NIOHTTPServer.ConnectionContext(httpVersion: .http2, remotePath: Self.originalPath)

        let result = await context.withConnectionEventHandler {
            "result"
        } onEvent: { _ in
        }

        #expect(result == "result")
    }

    @available(anyAppleOS 27.0, *)
    @Test("An actor-isolated caller can use its isolated state in the operation, which runs on that actor")
    func operationCanUseActorIsolatedState() async throws {
        let context = NIOHTTPServer.ConnectionContext(httpVersion: .http2, remotePath: Self.originalPath)
        let caller = IsolatedCaller()

        let count = await caller.runOperation(on: context)

        #expect(count == 1)
    }

    @available(anyAppleOS 27.0, *)
    @Test("The remote path is already updated when a handler is called, and can be read from it")
    func remotePathIsUpdatedBeforeHandlersAreCalled() async throws {
        let context = NIOHTTPServer.ConnectionContext(httpVersion: .http2, remotePath: Self.originalPath)
        let pathsSeenByHandler = NIOLockedValueBox<[NIOHTTPServer.RemotePath?]>([])

        await context.withConnectionEventHandler {
            context.connectionEventReceived(.networkPathChange(Self.migratedPath))
        } onEvent: { _ in
            // Reading the path from inside a handler mustn't wait for the lock the handler is running under.
            pathsSeenByHandler.withLockedValue { $0.append(context.remotePath) }
        }

        // Once for the call made on registration, and once for the change.
        #expect(pathsSeenByHandler.withLockedValue { $0 } == [Self.originalPath, Self.migratedPath])
    }

    // MARK: - The connection channel's handler

    @available(anyAppleOS 27.0, *)
    @Test("An event the handler doesn't recognise changes nothing, reaches no handlers, and is passed on")
    func unrecognisedEventIsOnlyForwarded() async throws {
        let context = NIOHTTPServer.ConnectionContext(httpVersion: .http2, remotePath: Self.originalPath)
        let channel = try Self.makeConnectionChannel(keepingCurrent: context)
        let recorder = UserEventRecorder()
        try channel.pipeline.syncOperations.addHandler(recorder)
        let received = NIOLockedValueBox<[NIOHTTPServer.ConnectionEvent]>([])

        await context.withConnectionEventHandler {
            channel.pipeline.fireUserInboundEventTriggered(ChannelEvent.inputClosed)
            channel.pipeline.fireUserInboundEventTriggered(UnrelatedEvent())
        } onEvent: { event in
            received.withLockedValue { $0.append(event) }
        }

        // Only the call made on registration: neither event was reported, and the path is as it was.
        #expect(received.withLockedValue { $0 } == [.networkPathChange(Self.originalPath)])
        #expect(context.remotePath == Self.originalPath)

        // Both were still passed on.
        #expect(recorder.events.count == 2)
        #expect(recorder.events.first as? ChannelEvent == .inputClosed)
        #expect(recorder.events.last as? UnrelatedEvent == UnrelatedEvent())
    }

    #if HTTP3
    @available(anyAppleOS 27.0, *)
    @Test("A path update from the QUIC stack is reported as a network path change, with its validation status")
    func quicPathUpdateIsReportedAsNetworkPathChange() async throws {
        let context = NIOHTTPServer.ConnectionContext(httpVersion: .http3, remotePath: Self.originalPath)
        let channel = try Self.makeConnectionChannel(keepingCurrent: context)
        let received = NIOLockedValueBox<[NIOHTTPServer.ConnectionEvent]>([])
        let unvalidatedUpdate = Self.quicPathUpdate("192.0.2.1", port: 4433, isValidated: false)
        let validatedUpdate = Self.quicPathUpdate("192.0.2.1", port: 4433, isValidated: true)

        await context.withConnectionEventHandler {
            // The client migrates, and then the new path is validated.
            channel.pipeline.fireUserInboundEventTriggered(unvalidatedUpdate)
            #expect(context.remotePath == Self.remotePath(of: unvalidatedUpdate))
            #expect(context.remotePath?.validation == .unvalidated)

            channel.pipeline.fireUserInboundEventTriggered(validatedUpdate)
            #expect(context.remotePath == Self.remotePath(of: validatedUpdate))
            #expect(context.remotePath?.validation == .validated)
        } onEvent: { event in
            received.withLockedValue { $0.append(event) }
        }

        #expect(
            received.withLockedValue { $0 } == [
                .networkPathChange(Self.originalPath),
                .networkPathChange(Self.remotePath(of: unvalidatedUpdate)),
                .networkPathChange(Self.remotePath(of: validatedUpdate)),
            ]
        )
    }

    @available(anyAppleOS 27.0, *)
    @Test("A path update from the QUIC stack carries on down the pipeline")
    func quicPathUpdateIsForwarded() throws {
        let context = NIOHTTPServer.ConnectionContext(httpVersion: .http3, remotePath: Self.originalPath)
        let channel = try Self.makeConnectionChannel(keepingCurrent: context)
        let recorder = UserEventRecorder()
        try channel.pipeline.syncOperations.addHandler(recorder)
        let update = Self.quicPathUpdate("192.0.2.1", port: 4433, isValidated: true)

        channel.pipeline.fireUserInboundEventTriggered(update)

        #expect(recorder.events.count == 1)
        #expect(recorder.events.first as? QUICPathUpdateEvent == update)
    }
    #endif

    // MARK: - End to end

    #if HTTP3
    /// Only HTTP/3 connections can migrate to a new network path, so only their pipelines see the QUIC stack's path
    /// updates.
    @available(anyAppleOS 27.0, *)
    @Test("A request handler observes its connection's remote path changing")
    func requestHandlerObservesRemotePathChange() async throws {
        let (server, clientConfiguration) = try TestHelpers.makeServerAndClientConfiguration(
            for: .http3,
            clientLogger: Self.logger,
            serverLogger: Self.logger
        )

        let observed = NIOLockedValueBox<
            (
                firstCall: [NIOHTTPServer.ConnectionEvent], initialPath: NIOHTTPServer.RemotePath?,
                event: NIOHTTPServer.ConnectionEvent?, pathAfterEvent: NIOHTTPServer.RemotePath?
            )
        >(([], nil, nil, nil))
        let received = NIOLockedValueBox<[NIOHTTPServer.ConnectionEvent]>([])
        let migration = Self.quicPathUpdate("192.0.2.1", port: 4433, isValidated: true)

        try await TestHelpers.withClientServerConnection(
            clientConfiguration: clientConfiguration,
            server: server,
            serverHandler: HTTPServerClosureRequestHandler { _, requestContext, reader, responseSender in
                var reader = reader

                // The request's stream channel is a child of the connection's channel.
                let connectionChannel = requestContext.channel.parent!
                let (events, eventsContinuation) = AsyncStream.makeStream(of: NIOHTTPServer.ConnectionEvent.self)

                // Only the long-running part of the handler goes inside the operation: it is a closure, so it can use
                // the noncopyable `reader` but cannot consume the `responseSender` that it captures.
                try await requestContext.withConnectionEventHandler {
                    // What `onEvent` was called with before the operation started: the path the client connected on.
                    let firstCall = received.withLockedValue { $0 }
                    let initialPath = requestContext.connectionContext.remotePath

                    // Stands in for the QUIC stack reporting a migration on the connection carrying this request.
                    connectionChannel.pipeline.fireUserInboundEventTriggered(migration)
                    let event = await Self.firstEvent(
                        of: events,
                        equalTo: .networkPathChange(Self.remotePath(of: migration))
                    )
                    let pathAfterEvent = requestContext.connectionContext.remotePath
                    observed.withLockedValue { $0 = (firstCall, initialPath, event, pathAfterEvent) }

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

            let (firstCall, initialPath, event, pathAfterEvent) = observed.withLockedValue { $0 }
            // The QUIC stack sends no event for the path the connection starts on, so the server reports it itself.
            #expect(firstCall.count == 1)
            guard case .networkPathChange(let firstPath) = firstCall.first else {
                Issue.record("Expected a network path change, got \(String(describing: firstCall.first))")
                return
            }
            #expect(firstPath.address.port == clientPort)
            #expect(firstPath.validation == .validated)
            #expect(initialPath == firstPath)
            #expect(event == .networkPathChange(Self.remotePath(of: migration)))
            #expect(pathAfterEvent == Self.remotePath(of: migration))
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
            (
                localAddress: NIOHTTPServer.SocketAddress?, remoteAddress: NIOHTTPServer.SocketAddress?,
                validation: NIOHTTPServer.RemotePath.Validation?
            )
        >((nil, nil, nil))

        try await TestHelpers.withClientServerConnection(
            clientConfiguration: clientConfiguration,
            server: server,
            serverHandler: HTTPServerClosureRequestHandler { _, requestContext, _, responseSender in
                observed.withLockedValue {
                    $0 = (
                        requestContext.localAddress, requestContext.remoteAddress,
                        requestContext.connectionContext.remotePath?.validation
                    )
                }

                var body = UniqueArray<UInt8>(copying: [])
                try await responseSender.sendAndFinish(.init(status: .ok), buffer: &body)
            }
        ) { serverAddress, connection in
            // Read before the request: over HTTP/1.1 the request channel is the connection, which the request closes.
            let clientPort = try #require(connection.localPort)
            try await Self.sendRequestAndAwaitResponse(on: connection, httpVersion: httpVersion)

            let (localAddress, remoteAddress, validation) = observed.withLockedValue { $0 }
            #expect(localAddress?.port == serverAddress.port)
            #expect(remoteAddress?.port == clientPort)

            // Only QUIC validates paths.
            #if HTTP3
            #expect(validation == (httpVersion == .http3 ? .validated : .notApplicable))
            #else
            #expect(validation == .notApplicable)
            #endif
        }
    }

    // MARK: - Helpers

    /// An `EmbeddedChannel` standing in for a connection channel, whose pipeline keeps `context` current.
    @available(anyAppleOS 27.0, *)
    private static func makeConnectionChannel(
        keepingCurrent context: NIOHTTPServer.ConnectionContext
    ) throws -> EmbeddedChannel {
        let channel = EmbeddedChannel()
        try channel.pipeline.syncOperations.addHandler(ConnectionEventsHandler(connectionContext: context))
        return channel
    }

    #if HTTP3
    /// A path update from the QUIC stack reporting `ipAddress` and `port` as the active path.
    @available(anyAppleOS 27.0, *)
    private static func quicPathUpdate(_ ipAddress: String, port: Int, isValidated: Bool) -> QUICPathUpdateEvent {
        QUICPathUpdateEvent(
            remoteAddress: try! NIOCore.SocketAddress(ipAddress: ipAddress, port: port),
            isValidated: isValidated
        )
    }

    /// The path to the peer that `update` should be reported as, converted the way the server converts it.
    @available(anyAppleOS 27.0, *)
    private static func remotePath(of update: QUICPathUpdateEvent) -> NIOHTTPServer.RemotePath {
        NIOHTTPServer.RemotePath(
            address: try! .init(update.remoteAddress),
            validation: update.isValidated ? .validated : .unvalidated
        )
    }

    /// Returns `expected` once `events` yields it, or `nil` if it doesn't arrive within ``deliveryWindow``.
    @available(anyAppleOS 27.0, *)
    private static func firstEvent(
        of events: AsyncStream<NIOHTTPServer.ConnectionEvent>,
        equalTo expected: NIOHTTPServer.ConnectionEvent
    ) async -> NIOHTTPServer.ConnectionEvent? {
        await withTaskGroup(of: NIOHTTPServer.ConnectionEvent?.self) { group in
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

/// An event that has nothing to do with connections.
private struct UnrelatedEvent: Equatable {}

/// Records the user inbound events that reach it.
private final class UserEventRecorder: ChannelInboundHandler {
    typealias InboundIn = NIOAny

    private(set) var events: [Any] = []

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        self.events.append(event)
    }
}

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
