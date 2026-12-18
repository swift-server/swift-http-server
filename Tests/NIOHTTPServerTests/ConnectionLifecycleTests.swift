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
import NIOHTTPTypes
import NIOPosix
import Testing

@testable import NIOHTTPServer

/// State observed by the connection handlers used in this test suite. The state lives
/// in a class so it survives `consuming` calls to `handleConnection` and can be
/// inspected from the test body.
@available(anyAppleOS 27.0, *)
final class ConnectionLifecycleTestState: Sendable {
    let connectionInvocations = NIOLockedValueBox(0)
    let requestInvocations = NIOLockedValueBox(0)
    let observedRemoteAddresses = NIOLockedValueBox<[NIOHTTPServer.SocketAddress?]>([])
    let observedLocalAddresses = NIOLockedValueBox<[NIOHTTPServer.SocketAddress?]>([])
    let observedFinalCounter = NIOLockedValueBox<Int?>(nil)
}

/// A connection handler that counts invocations and runs a single request handler
/// for every request on the connection.
@available(anyAppleOS 27.0, *)
struct CountingConnectionHandler<Handler: HTTPServerRequestHandler>: NIOHTTPServerConnectionHandler
where
    Handler.RequestContext == NIOHTTPServer.RequestContext,
    Handler.Reader == NIOHTTPServer.Reader,
    Handler.ResponseSender == NIOHTTPServer.ResponseSender
{
    let state: ConnectionLifecycleTestState
    let requestHandler: Handler

    func handleConnection(
        connection: consuming sending NIOHTTPServer.Connection,
        context: NIOHTTPServer.ConnectionContext
    ) async throws {
        self.state.connectionInvocations.withLockedValue { $0 += 1 }
        self.state.observedRemoteAddresses.withLockedValue { $0.append(context.remoteAddress) }
        self.state.observedLocalAddresses.withLockedValue { $0.append(context.localAddress) }

        let connectionLocalCounter = NIOLockedValueBox(0)
        let countingHandler = ConnectionScopedRequestHandler(
            wrappedHandler: self.requestHandler,
            globalCounter: self.state.requestInvocations,
            localCounter: connectionLocalCounter
        )
        await connection.handleRequests(handler: countingHandler)

        self.state.observedFinalCounter.withLockedValue { $0 = connectionLocalCounter.withLockedValue { $0 } }
    }
}

/// A request handler that increments two counters before delegating to the wrapped handler.
@available(anyAppleOS 27.0, *)
struct ConnectionScopedRequestHandler<Wrapped: HTTPServerRequestHandler>: HTTPServerRequestHandler
where
    Wrapped.RequestContext == NIOHTTPServer.RequestContext,
    Wrapped.Reader == NIOHTTPServer.Reader,
    Wrapped.ResponseSender == NIOHTTPServer.ResponseSender
{
    typealias RequestContext = NIOHTTPServer.RequestContext
    typealias Reader = NIOHTTPServer.Reader
    typealias ResponseSender = NIOHTTPServer.ResponseSender

    let wrappedHandler: Wrapped
    let globalCounter: NIOLockedValueBox<Int>
    let localCounter: NIOLockedValueBox<Int>

    func handle(
        request: HTTPRequest,
        requestContext: consuming NIOHTTPServer.RequestContext,
        reader: consuming sending NIOHTTPServer.Reader,
        responseSender: consuming sending NIOHTTPServer.ResponseSender
    ) async throws {
        self.globalCounter.withLockedValue { $0 += 1 }
        self.localCounter.withLockedValue { $0 += 1 }
        try await self.wrappedHandler.handle(
            request: request,
            requestContext: requestContext,
            reader: reader,
            responseSender: responseSender
        )
    }
}

@Suite
struct ConnectionLifecycleTests {
    static let serverLogger = Logger(label: "ConnectionLifecycleTests.server")
    static let clientLogger = Logger(label: "ConnectionLifecycleTests.client")

    /// Helper that echoes the request body back as a 200 OK response. Fully
    /// drains the request body, which is required for the per-channel loop
    /// to recover the iterator and keep the HTTP/1.1 connection alive across
    /// requests.
    @available(anyAppleOS 27.0, *)
    static func echoHandler() -> HTTPServerClosureRequestHandler<
        NIOHTTPServer.RequestContext,
        NIOHTTPServer.Reader,
        NIOHTTPServer.ResponseSender
    > {
        HTTPServerClosureRequestHandler { _, _, reader, responseSender in
            try await TestHelpers.echoResponse(readUpTo: 1024, reader: reader, sender: responseSender)
        }
    }

    /// Connecting twice results in two `handleConnection` invocations, each with non-nil `remoteAddress` and
    /// `localAddress`.
    @available(anyAppleOS 27.0, *)
    @Test("Per-connection invocation count", arguments: NIOHTTPServer.HTTPVersion.allCases)
    func testPerConnectionInvocation(httpVersion: NIOHTTPServer.HTTPVersion) async throws {
        let (server, clientConfiguration) = try TestHelpers.makeServerAndClientConfiguration(
            for: httpVersion,
            clientLogger: Self.clientLogger,
            serverLogger: Self.serverLogger
        )
        let state = ConnectionLifecycleTestState()
        let connectionHandler = CountingConnectionHandler(state: state, requestHandler: Self.echoHandler())

        try await TestHelpers.withServer(server: server, connectionHandler: connectionHandler) { serverAddress in
            for _ in 1...2 {
                try await TestClientConnection.withConnectedRequestChannel(
                    configuration: clientConfiguration,
                    serverAddress: serverAddress
                ) { inbound, outbound in
                    try await outbound.write(.testHead(method: .get, for: httpVersion))
                    try await outbound.write(.end(nil))
                    var iterator = inbound.makeAsyncIterator()
                    while let part = try await iterator.next() {
                        if case .end = part { break }
                    }
                }
            }
        }

        #expect(state.connectionInvocations.withLockedValue { $0 } == 2)
        let remotes = state.observedRemoteAddresses.withLockedValue { $0 }
        let locals = state.observedLocalAddresses.withLockedValue { $0 }
        #expect(remotes.count == 2)
        #expect(locals.count == 2)
        for remote in remotes { #expect(remote != nil) }
        for local in locals { #expect(local != nil) }
    }

    /// HTTP/1.1 keep-alive: two requests on the same connection result in a single `handleConnection` invocation that
    /// runs the request handler twice.
    @available(anyAppleOS 27.0, *)
    @Test(
        "HTTP/1.1 keep-alive: single connection-handler invocation, multiple requests",
        arguments: [NIOHTTPServer.HTTPVersion.plaintextHTTP1_1, .http1_1]
    )
    func testKeepAliveSingleInvocationMultipleRequests(httpVersion: NIOHTTPServer.HTTPVersion) async throws {
        let (server, clientConfiguration) = try TestHelpers.makeServerAndClientConfiguration(
            for: httpVersion,
            clientLogger: Self.clientLogger,
            serverLogger: Self.serverLogger
        )

        let state = ConnectionLifecycleTestState()
        let connectionHandler = CountingConnectionHandler(state: state, requestHandler: Self.echoHandler())

        try await TestHelpers.withClientServerRequestChannel(
            clientConfiguration: clientConfiguration,
            server: server,
            connectionHandler: connectionHandler
        ) { _, inbound, outbound in
            // Pipeline both requests up-front, then read both responses.
            for path in ["/a", "/b"] {
                try await outbound.write(.testHead(method: .post, path: path, for: httpVersion))
                try await outbound.write(.body(ByteBuffer(string: "x")))
                try await outbound.write(.end(nil))
            }

            var iterator = inbound.makeAsyncIterator()
            for _ in 0..<2 {
                while let part = try await iterator.next() {
                    if case .end = part { break }
                }
            }
        }

        #expect(state.connectionInvocations.withLockedValue { $0 } == 1)
        #expect(state.requestInvocations.withLockedValue { $0 } == 2)
    }

    /// HTTP/2: three concurrent streams on one connection result in one `handleConnection` call and three
    /// request-handler calls. A user counter held by the connection handler observes three after `handleRequests`
    /// returns.
    @available(anyAppleOS 27.0, *)
    @Test("HTTP/2: single connection-handler invocation, concurrent streams")
    func testHTTP2SingleInvocationConcurrentStreams() async throws {
        let (server, clientConfiguration) = try TestHelpers.makeServerAndClientConfiguration(
            for: .http2,
            clientLogger: Self.clientLogger,
            serverLogger: Self.serverLogger
        )

        let elg: EventLoopGroup = .singletonMultiThreadedEventLoopGroup
        let numStreams = 3
        let allRequestsReceived = elg.any().makePromise(of: Void.self)
        let arrivedCounter = NIOLockedValueBox(0)

        let state = ConnectionLifecycleTestState()

        // Inner request handler that synchronises three concurrent streams via the
        // promise so they all execute before any responds.
        let synchronizingRequestHandler:
            HTTPServerClosureRequestHandler<
                NIOHTTPServer.RequestContext,
                NIOHTTPServer.Reader,
                NIOHTTPServer.ResponseSender
            > = HTTPServerClosureRequestHandler { _, _, _, responseSender in
                let arrived = arrivedCounter.withLockedValue { value -> Int in
                    value += 1
                    return value
                }
                if arrived == numStreams {
                    allRequestsReceived.succeed()
                } else {
                    try await allRequestsReceived.futureResult.get()
                }
                var buffer = UniqueArray<UInt8>(copying: [])
                try await responseSender.sendAndFinish(.init(status: .ok), buffer: &buffer)
            }

        try await TestHelpers.withClientServerConnection(
            clientConfiguration: clientConfiguration,
            server: server,
            connectionHandler: CountingConnectionHandler(state: state, requestHandler: synchronizingRequestHandler)
        ) { serverAddress, clientConnection in
            try await withThrowingTaskGroup { group in
                for _ in 1...numStreams {
                    group.addTask {
                        let stream = try await clientConnection.makeRequestChannel(expectedHTTPVersion: .http2)
                        try await stream.executeThenClose { inbound, outbound in
                            try await outbound.write(.testHead(method: .get, for: .http2))
                            try await outbound.write(.end(nil))
                            var iterator = inbound.makeAsyncIterator()
                            while let part = try await iterator.next() {
                                if case .end = part { break }
                            }
                        }
                    }
                }
                try await group.waitForAll()
            }
        }

        #expect(state.connectionInvocations.withLockedValue { $0 } == 1)
        // handleConnection returns after the multiplexer's inbound iteration ends,
        // which happens after the server task is cancelled at the end of `withServer`.
        for _ in 0..<50 {
            if state.observedFinalCounter.withLockedValue({ $0 }) != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(state.observedFinalCounter.withLockedValue { $0 } == numStreams)
    }

    /// The HTTP versions that multiplex requests over one connection, which the tests that open further streams on a
    /// connection that is shutting down cover.
    @available(anyAppleOS 27.0, *)
    static var multiplexedHTTPVersions: [NIOHTTPServer.HTTPVersion] {
        #if HTTP3
        [.http2, .http3]
        #else
        [.http2]
        #endif
    }

    /// Reads one complete response, up to and including its end.
    @available(anyAppleOS 27.0, *)
    private static func readResponse(
        from iterator: inout NIOAsyncChannelInboundStream<HTTPResponsePart>.AsyncIterator
    ) async throws -> (head: HTTPResponse?, body: [UInt8], sawEnd: Bool) {
        var head: HTTPResponse?
        var body = [UInt8]()
        while let part = try await iterator.next() {
            switch part {
            case .head(let response): head = response
            case .body(let buffer): body.append(contentsOf: buffer.readableBytesView)
            case .end: return (head, body, true)
            }
        }
        return (head, body, false)
    }

    /// A request handler asks its connection to shut down gracefully while requests are in flight. Every in-flight
    /// request completes normally, and the server then closes the connection. On HTTP/1.1 the response also carries
    /// `Connection: close`.
    @available(anyAppleOS 27.0, *)
    @Test(
        "triggerGracefulShutdown() lets in-flight requests complete, then closes the connection",
        .timeLimit(.minutes(1)),
        arguments: NIOHTTPServer.HTTPVersion.allCases
    )
    func testTriggerGracefulShutdown(httpVersion: NIOHTTPServer.HTTPVersion) async throws {
        let (server, clientConfiguration) = try TestHelpers.makeServerAndClientConfiguration(
            for: httpVersion,
            clientLogger: Self.clientLogger,
            serverLogger: Self.serverLogger
        )

        // HTTP/1.1 serves one request at a time. HTTP/2 and HTTP/3 multiplex, so several can be in flight at once.
        let isMultiplexed = Self.multiplexedHTTPVersions.contains(httpVersion)
        let numInflight = isMultiplexed ? 3 : 1
        let elg: EventLoopGroup = .singletonMultiThreadedEventLoopGroup
        let allRequestsReceived = elg.any().makePromise(of: Void.self)
        let arrivedCounter = NIOLockedValueBox(0)
        let (connectionEndedStream, connectionEnded) = AsyncStream<Void>.makeStream()

        let connectionHandler = LifecycleDrivingConnectionHandler(
            onConnectionEnded: { connectionEnded.yield() },
            requestHandler: { send, _, _, _, responseSender in
                let arrived = arrivedCounter.withLockedValue { value -> Int in
                    value += 1
                    return value
                }
                if arrived == numInflight {
                    // The last request to arrive triggers the shutdown while all the others are still in flight.
                    await send(.gracefulShutdown)
                    allRequestsReceived.succeed()
                } else {
                    try await allRequestsReceived.futureResult.get()
                }
                var buffer = UniqueArray<UInt8>(copying: [])
                try await responseSender.sendAndFinish(.init(status: .ok), buffer: &buffer)
            }
        )

        try await TestHelpers.withClientServerConnection(
            clientConfiguration: clientConfiguration,
            server: server,
            connectionHandler: connectionHandler
        ) { _, clientConnection in
            try await withThrowingTaskGroup { group in
                for _ in 1...numInflight {
                    group.addTask {
                        let stream = try await clientConnection.makeRequestChannel(expectedHTTPVersion: httpVersion)
                        try await stream.executeThenClose { inbound, outbound in
                            try await outbound.write(.testHead(method: .get, for: httpVersion))
                            try await outbound.write(.end(nil))

                            var iterator = inbound.makeAsyncIterator()
                            let response = try await Self.readResponse(from: &iterator)
                            #expect(response.head?.status == .ok, "Every in-flight request should complete normally")
                            #expect(response.sawEnd)
                            // Only HTTP/1.1 has a `Connection` header: the multiplexed versions forbid it.
                            #expect(response.head?.headerFields[.connection] == (isMultiplexed ? nil : "close"))
                        }
                    }
                }
                try await group.waitForAll()
            }

            let ended = await Self.waitForSignal(connectionEndedStream, timeout: .seconds(10))
            #expect(ended, "The server should close the connection once the in-flight requests have finished")
        }
    }

    /// Triggering the shutdown repeatedly is harmless: the request still completes (on HTTP/1.1 with a single
    /// `Connection: close` header) and the connection closes once.
    @available(anyAppleOS 27.0, *)
    @Test(
        "triggerGracefulShutdown() can be called repeatedly",
        .timeLimit(.minutes(1)),
        arguments: NIOHTTPServer.HTTPVersion.allCases
    )
    func testTriggerGracefulShutdownIsIdempotent(httpVersion: NIOHTTPServer.HTTPVersion) async throws {
        let (server, clientConfiguration) = try TestHelpers.makeServerAndClientConfiguration(
            for: httpVersion,
            clientLogger: Self.clientLogger,
            serverLogger: Self.serverLogger
        )

        let (connectionEndedStream, connectionEnded) = AsyncStream<Void>.makeStream()

        let connectionHandler = LifecycleDrivingConnectionHandler(
            onConnectionEnded: { connectionEnded.yield() },
            requestHandler: { send, _, _, _, responseSender in
                await send(.gracefulShutdown)
                await send(.gracefulShutdown)
                await send(.gracefulShutdown)
                var buffer = UniqueArray<UInt8>(copying: [])
                try await responseSender.sendAndFinish(.init(status: .ok), buffer: &buffer)
            }
        )

        try await TestHelpers.withClientServerRequestChannel(
            clientConfiguration: clientConfiguration,
            server: server,
            connectionHandler: connectionHandler
        ) { _, inbound, outbound in
            try await outbound.write(.testHead(method: .get, for: httpVersion))
            try await outbound.write(.end(nil))

            var iterator = inbound.makeAsyncIterator()
            let response = try await Self.readResponse(from: &iterator)
            #expect(response.head?.status == .ok)
            #expect(response.sawEnd)
            // Only HTTP/1.1 has a `Connection` header, and it should appear exactly once, with the value "close".
            let isMultiplexed = Self.multiplexedHTTPVersions.contains(httpVersion)
            #expect(response.head?.headerFields[values: .connection] == (isMultiplexed ? [] : ["close"]))

            let ended = await Self.waitForSignal(connectionEndedStream, timeout: .seconds(10))
            #expect(ended, "The server should close the connection once the request has finished")
        }
    }

    /// Triggering the shutdown after the response head is already on the wire does not truncate the response: the body
    /// and end still arrive, and the connection closes afterwards. The head cannot carry `Connection: close`, because
    /// it was written before the shutdown was triggered.
    @available(anyAppleOS 27.0, *)
    @Test(
        "triggerGracefulShutdown() after the response head is on the wire",
        .timeLimit(.minutes(1)),
        arguments: NIOHTTPServer.HTTPVersion.allCases
    )
    func testTriggerGracefulShutdownAfterResponseHead(httpVersion: NIOHTTPServer.HTTPVersion) async throws {
        let (server, clientConfiguration) = try TestHelpers.makeServerAndClientConfiguration(
            for: httpVersion,
            clientLogger: Self.clientLogger,
            serverLogger: Self.serverLogger
        )

        let (headReadStream, headRead) = AsyncStream<Void>.makeStream()
        let (connectionEndedStream, connectionEnded) = AsyncStream<Void>.makeStream()

        let connectionHandler = LifecycleDrivingConnectionHandler(
            onConnectionEnded: { connectionEnded.yield() },
            requestHandler: { send, _, _, _, responseSender in
                let writer = try await responseSender.send(.init(status: .ok))
                // Wait for the client to confirm it has read the head, so the shutdown is deterministically triggered
                // after the head has reached the wire.
                var iterator = headReadStream.makeAsyncIterator()
                _ = await iterator.next()
                await send(.gracefulShutdown)
                var buffer = UniqueArray<UInt8>(copying: [0x21])
                try await writer.finish(buffer: &buffer, finalElement: nil)
            }
        )

        try await TestHelpers.withClientServerRequestChannel(
            clientConfiguration: clientConfiguration,
            server: server,
            connectionHandler: connectionHandler
        ) { _, inbound, outbound in
            try await outbound.write(.testHead(method: .get, for: httpVersion))
            try await outbound.write(.end(nil))

            var iterator = inbound.makeAsyncIterator()
            let head = try await iterator.next()
            guard case .head(let response) = head else {
                Issue.record("Expected response head but got \(String(describing: head))")
                return
            }
            #expect(response.status == .ok)
            #expect(
                response.headerFields[.connection] == nil,
                "The head was already on the wire when the shutdown was triggered, so it can't be amended; got \(response.headerFields)"
            )

            // Unblock the server to trigger the shutdown and finish the response.
            headRead.yield()
            headRead.finish()

            let rest = try await Self.readResponse(from: &iterator)
            #expect(rest.body == [0x21], "The response must not be truncated by the shutdown")
            #expect(rest.sawEnd)

            let ended = await Self.waitForSignal(connectionEndedStream, timeout: .seconds(10))
            #expect(ended, "The server should close the connection once the response has finished")
        }
    }

    /// A connection handler that triggers the shutdown as soon as it runs, before any request has arrived, closes the
    /// idle connection. Server-side timeouts are disabled, so only the shutdown can close it. For HTTP/3 this also
    /// requires that the connection handler is not invoked before the connection is established.
    @available(anyAppleOS 27.0, *)
    @Test(
        "triggerGracefulShutdown() on an idle connection closes it",
        .timeLimit(.minutes(1)),
        arguments: NIOHTTPServer.HTTPVersion.allCases
    )
    func testTriggerGracefulShutdownOnIdleConnection(httpVersion: NIOHTTPServer.HTTPVersion) async throws {
        let (server, clientConfiguration) = try TestHelpers.makeServerAndClientConfiguration(
            for: httpVersion,
            clientLogger: Self.clientLogger,
            serverLogger: Self.serverLogger,
            serverConfigurationOverride: { configuration in
                configuration.connectionTimeouts = .init(idle: nil, readHeader: nil, readBody: nil)
            }
        )

        let (connectionEndedStream, connectionEnded) = AsyncStream<Void>.makeStream()

        try await TestHelpers.withClientServerConnection(
            clientConfiguration: clientConfiguration,
            server: server,
            connectionHandler: ImmediatelyClosingConnectionHandler(onConnectionEnded: { connectionEnded.yield() })
        ) { _, _ in
            // No request is sent: the server must close the idle connection on its own.
            let ended = await Self.waitForSignal(connectionEndedStream, timeout: .seconds(10))
            #expect(ended, "The server should close an idle connection that was asked to shut down")
        }
    }

    /// After a stream triggers a graceful shutdown, the connection drains its existing streams and rejects new ones:
    /// opening a stream on the quiescing connection eventually fails.
    @available(anyAppleOS 27.0, *)
    @Test(
        "A connection rejects new streams after triggerGracefulShutdown()",
        .timeLimit(.minutes(1)),
        arguments: Self.multiplexedHTTPVersions
    )
    func testConnectionRejectsNewStreamsAfterGracefulShutdown(httpVersion: NIOHTTPServer.HTTPVersion) async throws {
        let (server, clientConfiguration) = try TestHelpers.makeServerAndClientConfiguration(
            for: httpVersion,
            clientLogger: Self.clientLogger,
            serverLogger: Self.serverLogger
        )

        let (connectionEndedStream, connectionEnded) = AsyncStream<Void>.makeStream()

        let connectionHandler = LifecycleDrivingConnectionHandler(
            onConnectionEnded: { connectionEnded.yield() },
            requestHandler: { send, _, _, _, responseSender in
                await send(.gracefulShutdown)
                var buffer = UniqueArray<UInt8>(copying: [])
                try await responseSender.sendAndFinish(.init(status: .ok), buffer: &buffer)
            }
        )

        try await TestHelpers.withClientServerConnection(
            clientConfiguration: clientConfiguration,
            server: server,
            connectionHandler: connectionHandler
        ) { _, clientConnection in
            // The first stream completes normally and triggers the shutdown.
            let stream = try await clientConnection.makeRequestChannel(expectedHTTPVersion: httpVersion)
            try await stream.executeThenClose { inbound, outbound in
                try await outbound.write(.testHead(method: .get, for: httpVersion))
                try await outbound.write(.end(nil))
                var iterator = inbound.makeAsyncIterator()
                _ = try await Self.readResponse(from: &iterator)
            }

            // GOAWAY processing is asynchronous to the response we just observed, so poll for a short window.
            var rejected = false
            for _ in 0..<100 {
                do {
                    let extraStream = try await clientConnection.makeRequestChannel(expectedHTTPVersion: httpVersion)
                    // Opened before the GOAWAY arrived. Tear it down properly rather than dropping it.
                    try? await extraStream.executeThenClose { _, _ in }
                } catch {
                    rejected = true
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(rejected, "Expected new-stream creation to fail after GOAWAY.")

            let ended = await Self.waitForSignal(connectionEndedStream, timeout: .seconds(10))
            #expect(ended)
        }
    }

    /// HTTP/1.1: calling `triggerGracefulShutdown()` mid-response — after the
    /// response head has already been streamed to the wire — still closes the
    /// channel once response `.end` is written. Server-side timeouts are
    /// disabled on this server, so the ONLY thing that can close the channel
    /// is the close signal itself. If the signal were ignored once the head is
    /// on the wire, the connection would never close and this test would hit the 1-minute time limit.
    @available(anyAppleOS 27.0, *)
    @Test("triggerGracefulShutdown() mid-response after body drained (HTTP/1.1)", .timeLimit(.minutes(1)))
    func testTriggerGracefulShutdownMidResponseAfterDrain() async throws {
        let (server, clientConfiguration) = try TestHelpers.makeServerAndClientConfiguration(
            for: .plaintextHTTP1_1,
            clientLogger: Self.clientLogger,
            serverLogger: Self.serverLogger,
            serverConfigurationOverride: { configuration in
                configuration.connectionTimeouts = .init(idle: nil, readHeader: nil, readBody: nil)
            }
        )

        let (canSignalStream, canSignal) = AsyncStream<Void>.makeStream()

        let connectionHandler = LifecycleDrivingConnectionHandler(
            requestHandler: { send, _, _, reader, responseSender in
                // Drain the body so `invokeHandler` recovers the iterator and the
                // request loop stays alive — otherwise the loop exits when the
                // handler returns, and the dispatcher closes the channel anyway.
                var body = UniqueArray<UInt8>()
                body.reserveCapacity(1024)
                _ = try await reader.collect(into: &body)

                let writer = try await responseSender.send(.init(status: .ok))

                // Wait for the client to confirm it has read the head.
                var iterator = canSignalStream.makeAsyncIterator()
                _ = await iterator.next()

                // Signal close AFTER the head is on the wire.
                await send(.gracefulShutdown)

                var buffer = UniqueArray<UInt8>(copying: [0x21])
                try await writer.finish(buffer: &buffer, finalElement: nil)
            }
        )

        try await TestHelpers.withClientServerRequestChannel(
            clientConfiguration: clientConfiguration,
            server: server,
            connectionHandler: connectionHandler
        ) { _, inbound, outbound in
            try await outbound.write(.testHead(method: .get, for: .plaintextHTTP1_1))
            try await outbound.write(.end(nil))

            var iterator = inbound.makeAsyncIterator()
            let head = try await iterator.next()
            guard case .head = head else {
                Issue.record("Expected response head")
                return
            }
            canSignal.yield()
            canSignal.finish()

            while let part = try await iterator.next() {
                if case .end = part { break }
            }

            #expect(try await iterator.next() == nil)
        }
    }

    /// Waits up to `timeout` for `signal` to yield, returning whether it did.
    @available(anyAppleOS 27.0, *)
    private static func waitForSignal(_ signal: AsyncStream<Void>, timeout: Duration) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var iterator = signal.makeAsyncIterator()
                return await iterator.next() != nil
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let signalled = await group.next() ?? false
            group.cancelAll()
            return signalled
        }
    }

    /// `close()` ends the connection immediately and cuts an in-flight response short: the client never sees the end
    /// of the response, and the server's request loop for the connection ends.
    @available(anyAppleOS 27.0, *)
    @Test(
        "close() cuts an in-flight response short",
        .timeLimit(.minutes(1)),
        arguments: NIOHTTPServer.HTTPVersion.allCases
    )
    func testCloseCutsResponseShort(httpVersion: NIOHTTPServer.HTTPVersion) async throws {
        let (server, clientConfiguration) = try TestHelpers.makeServerAndClientConfiguration(
            for: httpVersion,
            clientLogger: Self.clientLogger,
            serverLogger: Self.serverLogger
        )

        let (headReadStream, headRead) = AsyncStream<Void>.makeStream()
        let (connectionEndedStream, connectionEnded) = AsyncStream<Void>.makeStream()

        let connectionHandler = LifecycleDrivingConnectionHandler(
            onConnectionEnded: { connectionEnded.yield() },
            requestHandler: { send, _, _, _, responseSender in
                let writer = try await responseSender.send(.init(status: .ok))
                // Wait for the client to confirm it has read the head, so the close is after the head is on the wire.
                var iterator = headReadStream.makeAsyncIterator()
                _ = await iterator.next()

                await send(.close)

                // The connection is gone, so finishing the response fails.
                var buffer = UniqueArray<UInt8>(copying: [0x21])
                try await writer.finish(buffer: &buffer, finalElement: nil)
            }
        )

        try await TestHelpers.withClientServerRequestChannel(
            clientConfiguration: clientConfiguration,
            server: server,
            connectionHandler: connectionHandler
        ) { _, inbound, outbound in
            try await outbound.write(.testHead(method: .get, for: httpVersion))
            try await outbound.write(.end(nil))

            var iterator = inbound.makeAsyncIterator()
            let head = try await iterator.next()
            guard case .head(let response) = head else {
                Issue.record("Expected response head but got \(String(describing: head))")
                return
            }
            #expect(response.status == .ok)

            headRead.yield()

            // The connection is closed under us: depending on the protocol the stream ends or errors, but the
            // response must never complete.
            var sawEnd = false
            do {
                while let part = try await iterator.next() {
                    if case .end = part {
                        sawEnd = true
                        break
                    }
                }
            } catch {}
            #expect(!sawEnd, "close() must not let the response complete")

            let ended = await Self.waitForSignal(connectionEndedStream, timeout: .seconds(10))
            #expect(ended, "The server's request loop for the connection should end after close()")
        }
    }

    /// A graceful shutdown waits for an in-flight request, and `triggerGracefulShutdown(forceCloseAfter:)` closes the
    /// connection once the grace period has passed if that request still has not finished.
    ///
    /// With `alreadyShuttingDown`, a plain graceful shutdown is already under way, with no deadline, when
    /// `triggerGracefulShutdown(forceCloseAfter:)` is called later to escalate it. The force close must still apply,
    /// with the grace period counted from that later call rather than from the start of the shutdown.
    @available(anyAppleOS 27.0, *)
    @Test(
        "triggerGracefulShutdown(forceCloseAfter:) closes a connection whose request does not finish",
        .timeLimit(.minutes(1)),
        arguments: NIOHTTPServer.HTTPVersion.allCases,
        [false, true]
    )
    func testForceCloseAfterGracePeriod(
        httpVersion: NIOHTTPServer.HTTPVersion,
        alreadyShuttingDown: Bool
    ) async throws {
        let (server, clientConfiguration) = try TestHelpers.makeServerAndClientConfiguration(
            for: httpVersion,
            clientLogger: Self.clientLogger,
            serverLogger: Self.serverLogger
        )

        let gracePeriod = Duration.milliseconds(500)
        let (headReadStream, headRead) = AsyncStream<Void>.makeStream()
        let (connectionEndedStream, connectionEnded) = AsyncStream<Void>.makeStream()
        let shutdownTriggeredAt = NIOLockedValueBox<ContinuousClock.Instant?>(nil)
        let connectionEndedAt = NIOLockedValueBox<ContinuousClock.Instant?>(nil)

        let connectionHandler = LifecycleDrivingConnectionHandler(
            onConnectionEnded: {
                connectionEndedAt.withLockedValue { $0 = .now }
                connectionEnded.yield()
            },
            requestHandler: { send, _, _, _, responseSender in
                _ = try await responseSender.send(.init(status: .ok))
                var iterator = headReadStream.makeAsyncIterator()
                _ = await iterator.next()

                if alreadyShuttingDown {
                    // A graceful shutdown with no deadline is under way, and some time passes before it is escalated.
                    await send(.gracefulShutdown)
                    try await Task.sleep(for: .milliseconds(300))
                }

                shutdownTriggeredAt.withLockedValue { $0 = .now }
                await send(.gracefulShutdownThenClose(after: gracePeriod))

                // This request never finishes by itself. It is cancelled when the connection goes away.
                try? await Task.sleep(for: .seconds(20))
            }
        )

        try await TestHelpers.withClientServerRequestChannel(
            clientConfiguration: clientConfiguration,
            server: server,
            connectionHandler: connectionHandler
        ) { _, inbound, outbound in
            try await outbound.write(.testHead(method: .get, for: httpVersion))
            try await outbound.write(.end(nil))

            var iterator = inbound.makeAsyncIterator()
            _ = try await iterator.next()
            headRead.yield()

            let ended = await Self.waitForSignal(connectionEndedStream, timeout: .seconds(10))
            #expect(ended, "The connection should be force closed once the grace period has passed")

            let triggeredAt = shutdownTriggeredAt.withLockedValue { $0 }
            let endedAt = connectionEndedAt.withLockedValue { $0 }
            if let triggeredAt, let endedAt {
                // It must have waited for the grace period, counted from the `forceCloseAfter` call, not closed straight
                // away or earlier than that. Allow some slack for clock granularity between the two measurements.
                #expect(
                    endedAt - triggeredAt >= gracePeriod - .milliseconds(100),
                    "The connection closed after \(endedAt - triggeredAt), before the grace period"
                )
            }
        }
    }

    /// When the in-flight request finishes within the grace period, `triggerGracefulShutdown(forceCloseAfter:)` is just
    /// a graceful shutdown: the response completes and the connection closes without waiting for the grace period.
    @available(anyAppleOS 27.0, *)
    @Test(
        "triggerGracefulShutdown(forceCloseAfter:) lets a request that finishes in time complete",
        .timeLimit(.minutes(1)),
        arguments: NIOHTTPServer.HTTPVersion.allCases
    )
    func testRequestFinishingWithinGracePeriodCompletes(httpVersion: NIOHTTPServer.HTTPVersion) async throws {
        let (server, clientConfiguration) = try TestHelpers.makeServerAndClientConfiguration(
            for: httpVersion,
            clientLogger: Self.clientLogger,
            serverLogger: Self.serverLogger
        )

        let (connectionEndedStream, connectionEnded) = AsyncStream<Void>.makeStream()

        let connectionHandler = LifecycleDrivingConnectionHandler(
            onConnectionEnded: { connectionEnded.yield() },
            requestHandler: { send, _, _, _, responseSender in
                await send(.gracefulShutdownThenClose(after: .seconds(30)))
                var buffer = UniqueArray<UInt8>(copying: [0x21])
                try await responseSender.sendAndFinish(.init(status: .ok), buffer: &buffer)
            }
        )

        try await TestHelpers.withClientServerRequestChannel(
            clientConfiguration: clientConfiguration,
            server: server,
            connectionHandler: connectionHandler
        ) { _, inbound, outbound in
            try await outbound.write(.testHead(method: .get, for: httpVersion))
            try await outbound.write(.end(nil))

            var body = [UInt8]()
            var sawEnd = false
            var iterator = inbound.makeAsyncIterator()
            while let part = try await iterator.next() {
                switch part {
                case .head(let response): #expect(response.status == .ok)
                case .body(let buffer): body.append(contentsOf: buffer.readableBytesView)
                case .end: sawEnd = true
                }
                if sawEnd { break }
            }
            #expect(body == [0x21])
            #expect(sawEnd)

            // The 30 second grace period must not have to elapse: the connection closes as soon as the request is done.
            let ended = await Self.waitForSignal(connectionEndedStream, timeout: .seconds(10))
            #expect(ended, "The connection should close as soon as the in-flight request has finished")
        }
    }

    /// HTTP/1.1: requests pipelined behind the one that triggers a graceful shutdown are not processed. The response
    /// to the current request carries `Connection: close` and the connection then closes, so the client has to retry
    /// the dropped request. RFC 9112 §9.6: a server that sends `Connection: close` must not process further requests
    /// received on that connection.
    @available(anyAppleOS 27.0, *)
    @Test(
        "triggerGracefulShutdown() does not process requests pipelined behind the current one (HTTP/1.1)",
        .timeLimit(.minutes(1)),
        arguments: [NIOHTTPServer.HTTPVersion.plaintextHTTP1_1, .http1_1]
    )
    func testTriggerGracefulShutdownDropsPipelinedRequestsHTTP1_1(httpVersion: NIOHTTPServer.HTTPVersion) async throws {
        let (server, clientConfiguration) = try TestHelpers.makeServerAndClientConfiguration(
            for: httpVersion,
            clientLogger: Self.clientLogger,
            serverLogger: Self.serverLogger
        )

        let handledPaths = NIOLockedValueBox<[String]>([])
        let (connectionEndedStream, connectionEnded) = AsyncStream<Void>.makeStream()

        let connectionHandler = LifecycleDrivingConnectionHandler(
            onConnectionEnded: { connectionEnded.yield() },
            requestHandler: { send, request, _, reader, responseSender in
                handledPaths.withLockedValue { $0.append(request.path ?? "") }

                // Drain the body so the request loop stays alive: otherwise the connection would close anyway because
                // the handler did not consume its request.
                var body = UniqueArray<UInt8>()
                body.reserveCapacity(16)
                _ = try await reader.collect(into: &body)

                if request.path == "/first" {
                    // By now `/second`, written right behind `/first`, has been received and is waiting its turn.
                    try await Task.sleep(for: .milliseconds(500))
                    await send(.gracefulShutdown)
                }

                var buffer = UniqueArray<UInt8>(copying: [])
                try await responseSender.sendAndFinish(.init(status: .ok), buffer: &buffer)
            }
        )

        try await TestHelpers.withClientServerRequestChannel(
            clientConfiguration: clientConfiguration,
            server: server,
            connectionHandler: connectionHandler
        ) { _, inbound, outbound in
            // Pipeline both requests, without waiting for any response.
            for path in ["/first", "/second"] {
                try await outbound.write(.testHead(method: .get, path: path, for: httpVersion))
                try await outbound.write(.end(nil))
            }

            var iterator = inbound.makeAsyncIterator()
            var status: HTTPResponse.Status?
            var connectionHeader: String?
            while let part = try await iterator.next() {
                if case .head(let response) = part {
                    status = response.status
                    connectionHeader = response.headerFields[.connection]
                }
                if case .end = part { break }
            }
            #expect(status == .ok)
            #expect(connectionHeader == "close")

            // There must be no second response: the connection closes (or is reset) instead.
            let next = try? await iterator.next()
            #expect(next == nil, "Expected the connection to close, but got \(String(describing: next))")
        }

        let ended = await Self.waitForSignal(connectionEndedStream, timeout: .seconds(10))
        #expect(ended)
        #expect(handledPaths.withLockedValue { $0 } == ["/first"], "Only the first request should have been processed")
    }

    /// A throwing connection handler is logged at debug level by the server but
    /// doesn't bring it down: a subsequent connection on the same server is
    /// served normally.
    @available(anyAppleOS 27.0, *)
    @Test(
        "Throwing connection handler doesn't bring down the server",
        arguments: [NIOHTTPServer.HTTPVersion.plaintextHTTP1_1, .http1_1, .http2]
    )
    func testThrowingConnectionHandlerDoesNotKillServer(httpVersion: NIOHTTPServer.HTTPVersion) async throws {
        let (server, clientConfiguration) = try TestHelpers.makeServerAndClientConfiguration(
            for: httpVersion,
            clientLogger: Self.clientLogger,
            serverLogger: Self.serverLogger
        )

        let connectionInvocations = NIOLockedValueBox(0)

        let connectionHandler = ThrowingFirstConnectionHandler(
            connectionInvocations: connectionInvocations
        )

        try await TestHelpers.withServer(server: server, connectionHandler: connectionHandler) { serverAddress in
            // First connection: the handler throws after consuming the connection;
            // we expect the channel to close without a response.
            try await TestClientConnection.withConnectedRequestChannel(
                configuration: clientConfiguration,
                serverAddress: serverAddress
            ) { inbound, _ in
                var iterator = inbound.makeAsyncIterator()
                let part = try await iterator.next()
                #expect(part == nil)
            }

            // Second connection: the handler runs the request loop normally.
            try await TestClientConnection.withConnectedRequestChannel(
                configuration: clientConfiguration,
                serverAddress: serverAddress
            ) { inbound, outbound in
                try await outbound.write(.testHead(method: .post, for: httpVersion))
                try await outbound.write(.body(ByteBuffer(string: "x")))
                try await outbound.write(.end(nil))
                var iterator = inbound.makeAsyncIterator()
                var sawOK = false
                while let part = try await iterator.next() {
                    if case .head(let response) = part {
                        #expect(response.status == .ok)
                        sawOK = true
                    }
                    if case .end = part { break }
                }
                #expect(sawOK, "Second connection should have been served normally.")
            }
        }

        #expect(connectionInvocations.withLockedValue { $0 } == 2)
    }

    /// A connection handler that returns without calling `handleRequests` effectively drops the connection: the channel
    /// closes immediately and the client sees EOF without any response.
    @available(anyAppleOS 27.0, *)
    @Test(
        "Connection handler returning without handleRequests drops the connection",
        arguments: [NIOHTTPServer.HTTPVersion.plaintextHTTP1_1, .http1_1, .http2]
    )
    func testConnectionHandlerEarlyReturn(httpVersion: NIOHTTPServer.HTTPVersion) async throws {
        let (server, clientConfiguration) = try TestHelpers.makeServerAndClientConfiguration(
            for: httpVersion,
            clientLogger: Self.clientLogger,
            serverLogger: Self.serverLogger
        )
        let connectionInvocations = NIOLockedValueBox(0)

        let connectionHandler = NoOpConnectionHandler(connectionInvocations: connectionInvocations)

        try await TestHelpers.withClientServerRequestChannel(
            clientConfiguration: clientConfiguration,
            server: server,
            connectionHandler: connectionHandler
        ) { _, inbound, outbound in
            // The server side dropped the connection immediately; trying to read either returns nil (clean EOF) or
            // throws (peer reset). Either is valid evidence that the connection was dropped.
            try? await outbound.write(.testHead(method: .get, for: httpVersion))
            try? await outbound.write(.end(nil))
            var iterator = inbound.makeAsyncIterator()
            var receivedAnyResponsePart = false
            do {
                while let part = try await iterator.next() {
                    if case .head = part { receivedAnyResponsePart = true }
                }
            } catch {
                // Connection-reset / read errors are also valid evidence that
                // the connection was dropped.
            }
            #expect(!receivedAnyResponsePart, "Expected no response head from a dropped connection.")
        }

        #expect(connectionInvocations.withLockedValue { $0 } == 1)
    }

    /// `ConnectionContext.httpVersion` reflects the protocol negotiated for the connection.
    @available(anyAppleOS 27.0, *)
    @Test("ConnectionContext.httpVersion is correct", arguments: NIOHTTPServer.HTTPVersion.allCases)
    func testHTTPVersion(httpVersion: NIOHTTPServer.HTTPVersion) async throws {
        let (server, clientConfiguration) = try TestHelpers.makeServerAndClientConfiguration(
            for: httpVersion,
            clientLogger: Self.clientLogger,
            serverLogger: Self.serverLogger
        )

        let observed = NIOLockedValueBox<NIOHTTPServer.HTTPVersion?>(nil)

        let connectionHandler = HTTPVersionRecordingConnectionHandler(
            observed: observed,
            wrappedHandler: Self.echoHandler()
        )

        try await TestHelpers.withClientServerRequestChannel(
            clientConfiguration: clientConfiguration,
            server: server,
            connectionHandler: connectionHandler
        ) { _, inbound, outbound in
            try await outbound.write(.testHead(method: .post, for: httpVersion))
            try await outbound.write(.body(ByteBuffer(string: "x")))
            try await outbound.write(.end(nil))
            var iterator = inbound.makeAsyncIterator()
            while let part = try await iterator.next() {
                if case .end = part { break }
            }
        }

        #expect(observed.withLockedValue { $0 } == httpVersion)
    }

    /// Multiple HTTP/1.1 keep-alive connections in parallel each receive their own `handleConnection` invocation and
    /// connection-scoped state isn't shared between them. Each connection's per-request counter only reflects its own
    /// requests.
    @available(anyAppleOS 27.0, *)
    @Test(
        "State isolation across keep-alive HTTP/1.1 connections",
        arguments: [NIOHTTPServer.HTTPVersion.plaintextHTTP1_1, .http1_1]
    )
    func testKeepAliveStateIsolationAcrossConnections(http1Variant: NIOHTTPServer.HTTPVersion) async throws {
        let (server, clientConfiguration) = try TestHelpers.makeServerAndClientConfiguration(
            for: http1Variant,
            clientLogger: Self.clientLogger,
            serverLogger: Self.serverLogger
        )

        let perConnectionCounters = NIOLockedValueBox<[Int]>([])

        let connectionHandler = PerConnectionCounterHandler(
            perConnectionCounters: perConnectionCounters,
            wrappedHandler: Self.echoHandler()
        )

        try await TestHelpers.withServer(server: server, connectionHandler: connectionHandler) { serverAddress in
            await withThrowingTaskGroup(of: Void.self) { group in
                // Connection A makes 3 requests; connection B makes 1.
                for requestCount in [3, 1] {
                    group.addTask {
                        try await TestClientConnection.withConnectedRequestChannel(
                            configuration: clientConfiguration,
                            serverAddress: serverAddress
                        ) { inbound, outbound in
                            for i in 0..<requestCount {
                                try await outbound.write(.testHead(method: .post, path: "/\(i)", for: http1Variant))
                                try await outbound.write(.body(ByteBuffer(string: "x")))
                                try await outbound.write(.end(nil))
                            }
                            var iterator = inbound.makeAsyncIterator()
                            for _ in 0..<requestCount {
                                while let part = try await iterator.next() {
                                    if case .end = part { break }
                                }
                            }
                        }
                    }
                }
                try? await group.waitForAll()
            }
        }

        let counters = perConnectionCounters.withLockedValue { $0 }.sorted()
        #expect(counters == [1, 3], "Each connection should see only its own request count.")
    }

    /// Smoke test for the closure-overload of
    /// ``NIOHTTPServer/Connection/handleRequests(handler:)-((@Sendable)``: a single request is served end-to-end
    /// without constructing an explicit ``HTTPServerClosureRequestHandler``.
    @available(anyAppleOS 27.0, *)
    @Test("connection.handleRequests closure overload", .timeLimit(.minutes(1)))
    func testHandleRequestsClosureOverload() async throws {
        let (server, clientConfiguration) = try TestHelpers.makeServerAndClientConfiguration(
            for: .plaintextHTTP1_1,
            clientLogger: Self.clientLogger,
            serverLogger: Self.serverLogger
        )

        try await TestHelpers.withClientServerRequestChannel(
            clientConfiguration: clientConfiguration,
            server: server,
            connectionHandler: ClosureRequestHandlerConnectionHandler()
        ) { _, inbound, outbound in
            try await outbound.write(.testHead(method: .post, for: .plaintextHTTP1_1))
            try await outbound.write(.body(ByteBuffer(string: "x")))
            try await outbound.write(.end(nil))
            var iterator = inbound.makeAsyncIterator()
            var sawOK = false
            while let part = try await iterator.next() {
                if case .head(let response) = part {
                    #expect(response.status == .ok)
                    sawOK = true
                }
                if case .end = part { break }
            }
            #expect(sawOK, "Closure-overloaded handleRequests should serve the request.")
        }
    }
}

/// Connection handler that throws on the first invocation and runs normally thereafter, so the test can verify a thrown
/// error doesn't bring down the server.
@available(anyAppleOS 27.0, *)
struct ThrowingFirstConnectionHandler: NIOHTTPServerConnectionHandler {
    let connectionInvocations: NIOLockedValueBox<Int>

    func handleConnection(
        connection: consuming sending NIOHTTPServer.Connection,
        context: NIOHTTPServer.ConnectionContext
    ) async throws {
        let invocation = self.connectionInvocations.withLockedValue { value -> Int in
            value += 1
            return value
        }
        if invocation == 1 {
            throw TestError.intentional
        }
        await connection.handleRequests { request, _, reader, sender in
            try await TestHelpers.echoResponse(readUpTo: 1024, reader: reader, sender: sender)
        }
    }
}

/// Connection handler that records the invocation count and returns without
/// calling `handleRequests`, dropping the connection.
@available(anyAppleOS 27.0, *)
struct NoOpConnectionHandler: NIOHTTPServerConnectionHandler {
    let connectionInvocations: NIOLockedValueBox<Int>

    func handleConnection(
        connection: consuming sending NIOHTTPServer.Connection,
        context: NIOHTTPServer.ConnectionContext
    ) async throws {
        self.connectionInvocations.withLockedValue { $0 += 1 }
        // Intentionally do not call `handleRequests` — the connection is
        // dropped and the channel is closed on scope exit.
    }
}

/// Connection handler that records the negotiated HTTP version on its first
/// invocation and forwards every request to a wrapped handler.
@available(anyAppleOS 27.0, *)
struct HTTPVersionRecordingConnectionHandler<Wrapped: HTTPServerRequestHandler>:
    NIOHTTPServerConnectionHandler
where
    Wrapped.RequestContext == NIOHTTPServer.RequestContext,
    Wrapped.Reader == NIOHTTPServer.Reader,
    Wrapped.ResponseSender == NIOHTTPServer.ResponseSender
{
    let observed: NIOLockedValueBox<NIOHTTPServer.HTTPVersion?>
    let wrappedHandler: Wrapped

    func handleConnection(
        connection: consuming sending NIOHTTPServer.Connection,
        context: NIOHTTPServer.ConnectionContext
    ) async throws {
        self.observed.withLockedValue { value in
            if value == nil { value = context.httpVersion }
        }
        await connection.handleRequests(handler: self.wrappedHandler)
    }
}

/// Connection handler that counts requests on its own connection and appends
/// the final count to a shared array when the connection ends.
@available(anyAppleOS 27.0, *)
struct PerConnectionCounterHandler<Wrapped: HTTPServerRequestHandler>: NIOHTTPServerConnectionHandler
where
    Wrapped.RequestContext == NIOHTTPServer.RequestContext,
    Wrapped.Reader == NIOHTTPServer.Reader,
    Wrapped.ResponseSender == NIOHTTPServer.ResponseSender
{
    let perConnectionCounters: NIOLockedValueBox<[Int]>
    let wrappedHandler: Wrapped

    func handleConnection(
        connection: consuming sending NIOHTTPServer.Connection,
        context: NIOHTTPServer.ConnectionContext
    ) async throws {
        let counter = NIOLockedValueBox(0)
        let countingHandler = ConnectionScopedRequestHandler(
            wrappedHandler: self.wrappedHandler,
            globalCounter: NIOLockedValueBox(0),
            localCounter: counter
        )
        await connection.handleRequests(handler: countingHandler)
        let finalCount = counter.withLockedValue { $0 }
        self.perConnectionCounters.withLockedValue { $0.append(finalCount) }
    }
}

/// Connection handler that uses the closure-overload of
/// ``NIOHTTPServer/Connection/handleRequests(handler:)-((@Sendable)``.
@available(anyAppleOS 27.0, *)
struct ClosureRequestHandlerConnectionHandler: NIOHTTPServerConnectionHandler {
    func handleConnection(
        connection: consuming sending NIOHTTPServer.Connection,
        context: NIOHTTPServer.ConnectionContext
    ) async throws {
        await connection.handleRequests { request, _, reader, sender in
            try await TestHelpers.echoResponse(readUpTo: 1024, reader: reader, sender: sender)
        }
    }
}

/// A connection handler that signals close before serving any request.
@available(anyAppleOS 27.0, *)
private struct ImmediatelyClosingConnectionHandler: NIOHTTPServerConnectionHandler {
    var onConnectionEnded: @Sendable () -> Void = {}

    func handleConnection(
        connection: consuming sending NIOHTTPServer.Connection,
        context: NIOHTTPServer.ConnectionContext
    ) async throws {
        connection.lifecycle.triggerGracefulShutdown()
        await connection.handleRequests(
            handler: HTTPServerClosureRequestHandler { _, _, _, responseSender in
                var buffer = UniqueArray<UInt8>(copying: [])
                try await responseSender.sendAndFinish(.init(status: .ok), buffer: &buffer)
            }
        )
        self.onConnectionEnded()
    }
}

/// A command that a request handler asks its connection to carry out.
@available(anyAppleOS 27.0, *)
enum LifecycleCommand: Sendable {
    case gracefulShutdown
    case gracefulShutdownThenClose(after: Duration)
    case close
}

/// A connection handler wired the way an adopter would wire one.
///
/// ``NIOHTTPServer/Connection`` is consumed by `handleRequests`, so request handlers cannot call it. Instead they send
/// commands over an `AsyncStream` (a multi-producer, single-consumer channel), and a task running alongside the request
/// loop applies them using the connection's `lifecycle`.
@available(anyAppleOS 27.0, *)
struct LifecycleDrivingConnectionHandler: NIOHTTPServerConnectionHandler {
    /// Sends a command to the connection, returning once the connection has applied it.
    typealias Send = @Sendable (LifecycleCommand) async -> Void

    typealias RequestHandler =
        @Sendable (
            _ send: Send,
            _ request: HTTPRequest,
            _ requestContext: consuming NIOHTTPServer.RequestContext,
            _ reader: consuming sending NIOHTTPServer.Reader,
            _ responseSender: consuming sending NIOHTTPServer.ResponseSender
        ) async throws -> Void

    private struct PendingCommand: Sendable {
        var command: LifecycleCommand
        var applied: CheckedContinuation<Void, Never>
    }

    var onConnectionEnded: @Sendable () -> Void = {}
    let requestHandler: RequestHandler

    func handleConnection(
        connection: consuming sending NIOHTTPServer.Connection,
        context: NIOHTTPServer.ConnectionContext
    ) async throws {
        let lifecycle = connection.lifecycle
        let (commands, continuation) = AsyncStream.makeStream(of: PendingCommand.self)

        let send: Send = { command in
            await withCheckedContinuation { applied in
                // If the connection has already ended there is nobody left to apply the command.
                if case .terminated = continuation.yield(PendingCommand(command: command, applied: applied)) {
                    applied.resume()
                }
            }
        }

        async let driver: Void = {
            for await pending in commands {
                switch pending.command {
                case .gracefulShutdown:
                    lifecycle.triggerGracefulShutdown()
                case .gracefulShutdownThenClose(let gracePeriod):
                    lifecycle.triggerGracefulShutdown(forceCloseAfter: gracePeriod)
                case .close:
                    lifecycle.close()
                }
                pending.applied.resume()
            }
        }()

        let requestHandler = self.requestHandler
        await connection.handleRequests { request, requestContext, reader, responseSender in
            try await requestHandler(send, request, requestContext, reader, responseSender)
        }

        continuation.finish()
        await driver
        self.onConnectionEnded()
    }
}
