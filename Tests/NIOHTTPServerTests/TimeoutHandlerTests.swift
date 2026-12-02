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
import HTTPTypes
import Logging
import NIOCore
import NIOEmbedded
import NIOHTTP1
import NIOHTTPTypes
import NIOHTTPTypesHTTP1
import Testing

@testable import NIOHTTPServer

@Suite("ConnectionIdleTimeoutHandler")
struct ConnectionIdleTimeoutHandlerTests {

    @Test("Connection closed after idle timeout with no request")
    func closedAfterIdleTimeout() throws {
        let channel = EmbeddedChannel()
        let handler = ConnectionIdleTimeoutHandler(timeout: .seconds(5))
        try channel.pipeline.syncOperations.addHandler(handler)

        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()

        // Advance past the timeout with no request in flight
        channel.embeddedEventLoop.advanceTime(by: .seconds(6))

        #expect(!channel.isActive)
    }

    @Test("Idle timer is cancelled while a request is in flight")
    func idleCancelledWhileRequestInFlight() throws {
        let channel = EmbeddedChannel()
        let handler = ConnectionIdleTimeoutHandler(timeout: .seconds(5))
        try channel.pipeline.syncOperations.addHandler(handler)

        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()

        // Send a request head before the idle timeout would fire.
        let head = HTTPRequest(method: .post, scheme: "http", authority: "", path: "/")
        try channel.writeInbound(HTTPRequestPart.head(head))

        // Advance well past the original idle window. Idle should not fire because a request is
        // in flight (response not yet written).
        channel.embeddedEventLoop.advanceTime(by: .seconds(60))

        #expect(channel.isActive)
    }

    @Test("Body parts do not reset idle (because idle is paused)")
    func bodyPartsDoNotMatter() throws {
        let channel = EmbeddedChannel()
        let handler = ConnectionIdleTimeoutHandler(timeout: .seconds(5))
        try channel.pipeline.syncOperations.addHandler(handler)

        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()

        let head = HTTPRequest(method: .post, scheme: "http", authority: "", path: "/")
        try channel.writeInbound(HTTPRequestPart.head(head))
        try channel.writeInbound(HTTPRequestPart.body(ByteBuffer(bytes: [1, 2, 3])))

        // Idle is paused while a request is in flight; it doesn't matter that we got body bytes.
        channel.embeddedEventLoop.advanceTime(by: .seconds(10))
        #expect(channel.isActive)
    }

    @Test("Idle timer is rearmed after response end (between requests)")
    func idleRearmedAfterResponseEnd() throws {
        let channel = EmbeddedChannel()
        let handler = ConnectionIdleTimeoutHandler(timeout: .seconds(5))
        try channel.pipeline.syncOperations.addHandler(handler)

        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()

        // Process a request fully.
        let head = HTTPRequest(method: .get, scheme: "http", authority: "", path: "/")
        try channel.writeInbound(HTTPRequestPart.head(head))
        try channel.writeInbound(HTTPRequestPart.end(nil))
        try channel.writeOutbound(HTTPResponsePart.head(HTTPResponse(status: .ok)))
        try channel.writeOutbound(HTTPResponsePart.end(nil))

        // No new request — advance past the idle window. Connection should close.
        channel.embeddedEventLoop.advanceTime(by: .seconds(6))
        #expect(!channel.isActive)
    }

    @Test("Idle timer is cancelled when next request begins on a keep-alive connection")
    func idleCancelledOnNextRequest() throws {
        let channel = EmbeddedChannel()
        let handler = ConnectionIdleTimeoutHandler(timeout: .seconds(5))
        try channel.pipeline.syncOperations.addHandler(handler)

        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()

        // First request/response cycle.
        let head = HTTPRequest(method: .get, scheme: "http", authority: "", path: "/")
        try channel.writeInbound(HTTPRequestPart.head(head))
        try channel.writeInbound(HTTPRequestPart.end(nil))
        try channel.writeOutbound(HTTPResponsePart.head(HTTPResponse(status: .ok)))
        try channel.writeOutbound(HTTPResponsePart.end(nil))

        // Wait partway, then start a second request before idle fires.
        channel.embeddedEventLoop.advanceTime(by: .seconds(4))
        try channel.writeInbound(HTTPRequestPart.head(head))

        // Advance well past — idle should be paused again.
        channel.embeddedEventLoop.advanceTime(by: .seconds(60))
        #expect(channel.isActive)
    }

    @available(anyAppleOS 27.0, *)
    @Test("Idle timer is not armed for a pipelined request released by the previous response's end")
    func idleNotArmedForPipelinedRequest() throws {
        let channel = try EmbeddedChannel.makeHTTP1ServerChannel(
            timeouts: .init(idle: .seconds(5), readHeader: nil, readBody: nil)
        )

        try channel.answerFirstOfTwoPipelinedRequests()
        #expect(try channel.readInboundRequestPart() == "end")

        // The second request is in flight, so idle must stay paused for as long as its response takes.
        try channel.writeOutbound(HTTPResponsePart.head(HTTPResponse(status: .ok)))
        for _ in 0..<10 {
            channel.embeddedEventLoop.advanceTime(by: .seconds(4))
            try #require(channel.isActive, "The idle timeout closed the connection while a response was being written")
            try channel.writeOutbound(HTTPResponsePart.body(ByteBuffer(string: "data: tick\n\n")))
        }

        // Once that response ends, the connection is between requests again.
        try channel.writeOutbound(HTTPResponsePart.end(nil))
        channel.embeddedEventLoop.advanceTime(by: .seconds(6))
        #expect(!channel.isActive)
    }

    @Test("Cleanup on handler removal")
    func cleanupOnHandlerRemoval() throws {
        let channel = EmbeddedChannel()
        let handler = ConnectionIdleTimeoutHandler(timeout: .seconds(5))
        try channel.pipeline.syncOperations.addHandler(handler)

        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()

        _ = channel.pipeline.syncOperations.removeHandler(handler)

        channel.embeddedEventLoop.advanceTime(by: .seconds(10))

        #expect(channel.isActive)
    }

    @Test("Idle timer starts when handler is added to an already-active channel")
    func idleTimerStartsWhenAddedToActiveChannel() throws {
        let channel = EmbeddedChannel()

        // Activate the channel *before* adding the handler. This mirrors the secure HTTP/1.1 path,
        // where the timeout handlers are installed after ALPN negotiation completes — by which point
        // the channel is already active and `channelActive` will never fire for them again.
        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()
        #expect(channel.isActive)

        let handler = ConnectionIdleTimeoutHandler(timeout: .seconds(5))
        try channel.pipeline.syncOperations.addHandler(handler)

        // The idle timer must have been armed in `handlerAdded`, so the connection closes once the
        // timeout elapses with no request in flight.
        channel.embeddedEventLoop.advanceTime(by: .seconds(6))

        #expect(!channel.isActive)
    }
}

@Suite("RequestTimeoutHandler")
struct RequestTimeoutHandlerTests {

    // MARK: - Header timeout tests

    @Test("Headers received within timeout — connection stays open")
    func headersReceivedWithinTimeout() throws {
        let channel = EmbeddedChannel()
        let handler = RequestTimeoutHandler(
            readHeaderTimeout: .seconds(5),
            readBodyTimeout: nil,
            expectMultipleRequests: true
        )
        try channel.pipeline.syncOperations.addHandler(handler)

        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()

        let head = HTTPRequest(method: .get, scheme: "http", authority: "", path: "/")
        try channel.writeInbound(HTTPRequestPart.head(head))

        channel.embeddedEventLoop.advanceTime(by: .seconds(10))

        #expect(channel.isActive)
    }

    @Test("Headers not received within timeout — connection closed")
    func headersNotReceivedWithinTimeout() throws {
        let channel = EmbeddedChannel()
        let handler = RequestTimeoutHandler(
            readHeaderTimeout: .seconds(5),
            readBodyTimeout: nil,
            expectMultipleRequests: true
        )
        try channel.pipeline.syncOperations.addHandler(handler)

        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()

        channel.embeddedEventLoop.advanceTime(by: .seconds(6))

        #expect(!channel.isActive)
    }

    // MARK: - Body timeout tests

    @Test("Body completed within timeout — connection stays open")
    func bodyCompletedWithinTimeout() throws {
        let channel = EmbeddedChannel()
        let handler = RequestTimeoutHandler(
            readHeaderTimeout: nil,
            readBodyTimeout: .seconds(5),
            expectMultipleRequests: true
        )
        try channel.pipeline.syncOperations.addHandler(handler)

        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()

        let head = HTTPRequest(method: .post, scheme: "http", authority: "", path: "/")
        try channel.writeInbound(HTTPRequestPart.head(head))

        try channel.writeInbound(HTTPRequestPart.end(nil))

        channel.embeddedEventLoop.advanceTime(by: .seconds(10))

        #expect(channel.isActive)
    }

    @Test("Body not completed within timeout — connection closed")
    func bodyNotCompletedWithinTimeout() throws {
        let channel = EmbeddedChannel()
        let handler = RequestTimeoutHandler(
            readHeaderTimeout: nil,
            readBodyTimeout: .seconds(5),
            expectMultipleRequests: true
        )
        try channel.pipeline.syncOperations.addHandler(handler)

        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()

        let head = HTTPRequest(method: .post, scheme: "http", authority: "", path: "/")
        try channel.writeInbound(HTTPRequestPart.head(head))

        channel.embeddedEventLoop.advanceTime(by: .seconds(6))

        #expect(!channel.isActive)
    }

    @Test("Body parts do not reset timeout")
    func bodyPartsDoNotResetTimeout() throws {
        let channel = EmbeddedChannel()
        let handler = RequestTimeoutHandler(
            readHeaderTimeout: nil,
            readBodyTimeout: .seconds(5),
            expectMultipleRequests: true
        )
        try channel.pipeline.syncOperations.addHandler(handler)

        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()

        let head = HTTPRequest(method: .post, scheme: "http", authority: "", path: "/")
        try channel.writeInbound(HTTPRequestPart.head(head))

        channel.embeddedEventLoop.advanceTime(by: .seconds(2))
        try channel.writeInbound(HTTPRequestPart.body(ByteBuffer(bytes: [1, 2, 3])))

        channel.embeddedEventLoop.advanceTime(by: .seconds(2))
        try channel.writeInbound(HTTPRequestPart.body(ByteBuffer(bytes: [4, 5, 6])))

        // Total 6s since head — past the 5s timeout
        channel.embeddedEventLoop.advanceTime(by: .seconds(2))

        #expect(!channel.isActive)
    }

    // MARK: - Combined timeout tests

    @Test("Both timeouts configured — header then body")
    func bothTimeoutsHeaderThenBody() throws {
        let channel = EmbeddedChannel()
        let handler = RequestTimeoutHandler(
            readHeaderTimeout: .seconds(5),
            readBodyTimeout: .seconds(10),
            expectMultipleRequests: true
        )
        try channel.pipeline.syncOperations.addHandler(handler)

        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()

        // Send head within header timeout
        channel.embeddedEventLoop.advanceTime(by: .seconds(3))
        let head = HTTPRequest(method: .post, scheme: "http", authority: "", path: "/")
        try channel.writeInbound(HTTPRequestPart.head(head))

        // Send end within body timeout
        channel.embeddedEventLoop.advanceTime(by: .seconds(8))
        try channel.writeInbound(HTTPRequestPart.end(nil))
        try channel.writeOutbound(HTTPResponsePart.head(HTTPResponse(status: .ok)))
        try channel.writeOutbound(HTTPResponsePart.end(nil))

        // Right after the response `.end`, the header timeout is re-armed for the next request.
        // Send a fresh head before that timer fires so the connection stays open.
        channel.embeddedEventLoop.advanceTime(by: .seconds(3))
        try channel.writeInbound(HTTPRequestPart.head(head))

        // Body timer is now ticking on the second request — finish within the body timeout.
        channel.embeddedEventLoop.advanceTime(by: .seconds(5))
        try channel.writeInbound(HTTPRequestPart.end(nil))

        #expect(channel.isActive)
    }

    @Test("Both timeouts configured — header timeout fires")
    func bothTimeoutsHeaderFires() throws {
        let channel = EmbeddedChannel()
        let handler = RequestTimeoutHandler(
            readHeaderTimeout: .seconds(5),
            readBodyTimeout: .seconds(10),
            expectMultipleRequests: true
        )
        try channel.pipeline.syncOperations.addHandler(handler)

        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()

        channel.embeddedEventLoop.advanceTime(by: .seconds(6))

        #expect(!channel.isActive)
    }

    @Test("Both timeouts configured — body timeout fires")
    func bothTimeoutsBodyFires() throws {
        let channel = EmbeddedChannel()
        let handler = RequestTimeoutHandler(
            readHeaderTimeout: .seconds(5),
            readBodyTimeout: .seconds(10),
            expectMultipleRequests: true
        )
        try channel.pipeline.syncOperations.addHandler(handler)

        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()

        let head = HTTPRequest(method: .post, scheme: "http", authority: "", path: "/")
        try channel.writeInbound(HTTPRequestPart.head(head))

        channel.embeddedEventLoop.advanceTime(by: .seconds(11))

        #expect(!channel.isActive)
    }

    @Test("Header timeout is re-armed after end so subsequent requests are protected")
    func headerTimeoutRearmedAfterEnd() throws {
        let channel = EmbeddedChannel()
        let handler = RequestTimeoutHandler(
            readHeaderTimeout: .seconds(5),
            readBodyTimeout: nil,
            expectMultipleRequests: true
        )
        try channel.pipeline.syncOperations.addHandler(handler)

        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()

        // First request/response cycle completes successfully within the header timeout window.
        let head = HTTPRequest(method: .get, scheme: "http", authority: "", path: "/")
        try channel.writeInbound(HTTPRequestPart.head(head))
        try channel.writeInbound(HTTPRequestPart.end(nil))
        try channel.writeOutbound(HTTPResponsePart.head(HTTPResponse(status: .ok)))
        try channel.writeOutbound(HTTPResponsePart.end(nil))

        // Now no second request arrives within the header timeout — connection should be closed.
        channel.embeddedEventLoop.advanceTime(by: .seconds(6))

        #expect(!channel.isActive)
    }

    @Test("Header timeout is not re-armed while the response is still being written")
    func headerTimeoutNotRearmedWhileResponseInFlight() throws {
        let channel = EmbeddedChannel()
        let handler = RequestTimeoutHandler(
            readHeaderTimeout: .seconds(5),
            readBodyTimeout: .seconds(5),
            expectMultipleRequests: true
        )
        try channel.pipeline.syncOperations.addHandler(handler)

        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()

        // A GET request is complete right after its head, but the response is long-running, e.g.
        // Server-Sent Events.
        let head = HTTPRequest(method: .get, scheme: "http", authority: "", path: "/events")
        try channel.writeInbound(HTTPRequestPart.head(head))
        try channel.writeInbound(HTTPRequestPart.end(nil))
        try channel.writeOutbound(HTTPResponsePart.head(HTTPResponse(status: .ok)))

        // Keep streaming body parts well past the header and body timeouts.
        for _ in 0..<10 {
            channel.embeddedEventLoop.advanceTime(by: .seconds(4))
            try channel.writeOutbound(HTTPResponsePart.body(ByteBuffer(string: "data: tick\n\n")))
        }
        #expect(channel.isActive)

        // Once the response ends, the header timeout protects the connection again.
        try channel.writeOutbound(HTTPResponsePart.end(nil))
        channel.embeddedEventLoop.advanceTime(by: .seconds(6))

        #expect(!channel.isActive)
    }

    @Test("Header timeout is re-armed after request end when the response ended first")
    func headerTimeoutRearmedAfterRequestEndWhenResponseEndedFirst() throws {
        let channel = EmbeddedChannel()
        let handler = RequestTimeoutHandler(
            readHeaderTimeout: .seconds(5),
            readBodyTimeout: .seconds(10),
            expectMultipleRequests: true
        )
        try channel.pipeline.syncOperations.addHandler(handler)

        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()

        // The server responds before the request body is complete.
        let head = HTTPRequest(method: .post, scheme: "http", authority: "", path: "/")
        try channel.writeInbound(HTTPRequestPart.head(head))
        try channel.writeOutbound(HTTPResponsePart.head(HTTPResponse(status: .ok)))
        try channel.writeOutbound(HTTPResponsePart.end(nil))

        // The body timeout still applies to the remaining request body.
        channel.embeddedEventLoop.advanceTime(by: .seconds(8))
        #expect(channel.isActive)
        try channel.writeInbound(HTTPRequestPart.end(nil))

        // The body timeout must not fire anymore, but the header timeout must.
        channel.embeddedEventLoop.advanceTime(by: .seconds(4))
        #expect(channel.isActive)
        channel.embeddedEventLoop.advanceTime(by: .seconds(2))

        #expect(!channel.isActive)
    }

    @available(anyAppleOS 27.0, *)
    @Test("Header timeout is not re-armed for a pipelined request released by the previous response's end")
    func headerTimeoutNotRearmedForPipelinedRequest() throws {
        let channel = try EmbeddedChannel.makeHTTP1ServerChannel(
            timeouts: .init(idle: nil, readHeader: .seconds(5), readBody: .seconds(5))
        )

        try channel.answerFirstOfTwoPipelinedRequests()
        #expect(try channel.readInboundRequestPart() == "end")

        // The second request is complete, but its response is long-running, e.g. Server-Sent Events. Neither the
        // header nor the body timeout may fire while it is being written.
        try channel.writeOutbound(HTTPResponsePart.head(HTTPResponse(status: .ok)))
        for _ in 0..<10 {
            channel.embeddedEventLoop.advanceTime(by: .seconds(4))
            try #require(channel.isActive, "A request timeout closed the connection while a response was being written")
            try channel.writeOutbound(HTTPResponsePart.body(ByteBuffer(string: "data: tick\n\n")))
        }

        // Once that response ends, the header timeout protects the connection again.
        try channel.writeOutbound(HTTPResponsePart.end(nil))
        channel.embeddedEventLoop.advanceTime(by: .seconds(6))
        #expect(!channel.isActive)
    }

    @available(anyAppleOS 27.0, *)
    @Test("Body timeout applies to a pipelined request released by the previous response's end")
    func bodyTimeoutAppliesToPipelinedRequest() throws {
        let channel = try EmbeddedChannel.makeHTTP1ServerChannel(
            timeouts: .init(idle: nil, readHeader: .seconds(10), readBody: .seconds(5))
        )

        // The second request declares a body that never arrives.
        try channel.answerFirstOfTwoPipelinedRequests(
            then: "POST /second HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\n"
        )
        #expect(try channel.readInboundRequestPart() == nil)

        // Re-arming the header timeout for the end of the first exchange must not have displaced the second
        // request's body timeout, which is the shorter of the two.
        channel.embeddedEventLoop.advanceTime(by: .seconds(4))
        #expect(channel.isActive)
        channel.embeddedEventLoop.advanceTime(by: .seconds(2))
        #expect(!channel.isActive)
    }

    @Test("Header timeout is not re-scheduled after request end when expectMultipleRequests=false")
    func headerTimeoutNotRescheduledAfterEndWhenSingleRequestExpected() throws {
        let channel = EmbeddedChannel()
        let handler = RequestTimeoutHandler(
            readHeaderTimeout: .seconds(5),
            readBodyTimeout: nil,
            expectMultipleRequests: false
        )
        try channel.pipeline.syncOperations.addHandler(handler)

        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()

        // Write a single request on this channel within the timeout window.
        let head = HTTPRequest(method: .get, scheme: "http", authority: "", path: "/")
        try channel.writeInbound(HTTPRequestPart.head(head))
        try channel.writeInbound(HTTPRequestPart.end(nil))

        // Advance time forward beyond the configured timeout.
        channel.embeddedEventLoop.advanceTime(by: .seconds(6))

        // The handler shouldn't close the channel if the timeout wasn't rescheduled.
        #expect(channel.isActive)
    }

    // MARK: - Cleanup

    @Test("Cleanup on handler removal during header phase")
    func cleanupOnHandlerRemovalDuringHeaderPhase() throws {
        let channel = EmbeddedChannel()
        let handler = RequestTimeoutHandler(
            readHeaderTimeout: .seconds(5),
            readBodyTimeout: .seconds(5),
            expectMultipleRequests: true
        )
        try channel.pipeline.syncOperations.addHandler(handler)

        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()

        _ = channel.pipeline.syncOperations.removeHandler(handler)

        channel.embeddedEventLoop.advanceTime(by: .seconds(10))

        #expect(channel.isActive)
    }

    @Test("Cleanup on handler removal during body phase")
    func cleanupOnHandlerRemovalDuringBodyPhase() throws {
        let channel = EmbeddedChannel()
        let handler = RequestTimeoutHandler(
            readHeaderTimeout: .seconds(5),
            readBodyTimeout: .seconds(5),
            expectMultipleRequests: true
        )
        try channel.pipeline.syncOperations.addHandler(handler)

        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()

        let head = HTTPRequest(method: .post, scheme: "http", authority: "", path: "/")
        try channel.writeInbound(HTTPRequestPart.head(head))

        _ = channel.pipeline.syncOperations.removeHandler(handler)

        channel.embeddedEventLoop.advanceTime(by: .seconds(10))

        #expect(channel.isActive)
    }

    // MARK: - Added to an already-active channel

    @Test("Header timeout starts when handler is added to an already-active channel")
    func headerTimeoutStartsWhenAddedToActiveChannel() throws {
        let channel = EmbeddedChannel()

        // Activate the channel *before* adding the handler. This mirrors the secure HTTP/1.1 path,
        // where the timeout handlers are installed after ALPN negotiation completes — by which point
        // the channel is already active and `channelActive` will never fire for them again.
        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()
        #expect(channel.isActive)

        let handler = RequestTimeoutHandler(
            readHeaderTimeout: .seconds(5),
            readBodyTimeout: nil,
            expectMultipleRequests: true
        )
        try channel.pipeline.syncOperations.addHandler(handler)

        // The header timer must have been armed in `handlerAdded`, so the connection closes once the
        // timeout elapses with no request headers received.
        channel.embeddedEventLoop.advanceTime(by: .seconds(6))

        #expect(!channel.isActive)
    }
}

@Suite("Timeouts with pipelined HTTP/1.1 requests")
struct PipelinedRequestTimeoutTests {
    static let logger = Logger(label: "PipelinedRequestTimeoutTests")

    /// A pipelined request is released to the server from inside the write of the previous response's `.end`. The
    /// timeouts that guard the connection between requests must not be left running for the whole of its response.
    @available(anyAppleOS 27.0, *)
    @Test(
        "A long response to a pipelined request outlives the connection timeouts",
        arguments: [NIOHTTPServer.HTTPVersion.plaintextHTTP1_1, .http1_1]
    )
    func longResponseToPipelinedRequest(http1Variant: NIOHTTPServer.HTTPVersion) async throws {
        let (server, clientConfiguration) = try TestHelpers.makeServerAndClientConfiguration(
            for: http1Variant,
            clientLogger: Self.logger,
            serverLogger: Self.logger,
            serverConfigurationOverride: { configuration in
                configuration.connectionTimeouts = .init(
                    idle: .seconds(1),
                    readHeader: .seconds(1),
                    readBody: .seconds(1)
                )
            }
        )

        // The second response is written over three times as long as any of the timeouts.
        let chunk = "data: tick\n\n"
        let chunkCount = 6
        let chunkInterval = Duration.milliseconds(500)

        try await TestHelpers.withClientServerRequestChannel(
            clientConfiguration: clientConfiguration,
            server: server,
            serverHandler: HTTPServerClosureRequestHandler { request, _, reader, sender in
                var requestBody = UniqueArray<UInt8>()
                requestBody.reserveCapacity(16)
                _ = try await reader.collect(into: &requestBody)

                if request.path == "/first" {
                    var body = UniqueArray(copying: "first".utf8)
                    try await sender.sendAndFinish(
                        .init(status: .ok, headerFields: [.contentLength: "5"]),
                        buffer: &body
                    )
                } else {
                    var writer = try await sender.send(.init(status: .ok))
                    for _ in 0..<chunkCount {
                        try await Task.sleep(for: chunkInterval)
                        var buffer = UniqueArray(copying: chunk.utf8)
                        try await writer.write(buffer: &buffer)
                    }
                    var empty = UniqueArray<UInt8>()
                    try await writer.finish(buffer: &empty, finalElement: nil)
                }
            }
        ) { _, inbound, outbound in
            // Both requests go out in a single flush, so the server reads the second before it has answered the
            // first. `HTTPServerPipelineHandler` stops reading from the socket once a request is complete, so a second
            // request arriving in a later read would only be read after the first response, which hides the problem.
            try await outbound.write(
                contentsOf: [
                    .testHead(method: .get, path: "/first", for: http1Variant),
                    .end(nil),
                    .testHead(method: .get, path: "/second", for: http1Variant),
                    .end(nil),
                ]
            )

            var responses = inbound.makeAsyncIterator()
            let first = await Self.readResponse(from: &responses)
            #expect(first.ended)
            #expect(first.body == "first")

            let second = await Self.readResponse(from: &responses)
            #expect(second.ended, "The second response was cut off after \(second.body.utf8.count) bytes")
            #expect(second.body == String(repeating: chunk, count: chunkCount))

            // Once that response has ended, the connection is between requests and the timeouts apply again.
            let next = try await responses.next()
            #expect(next == nil, "Expected the idle connection to be closed; got \(String(describing: next))")
        }
    }

    /// Reads one response and returns its body, and whether its `.end` arrived before the connection closed.
    static func readResponse(
        from responses: inout NIOAsyncChannelInboundStream<HTTPResponsePart>.AsyncIterator
    ) async -> (body: String, ended: Bool) {
        var body = ""
        do {
            guard case .head(let head) = try await responses.next() else {
                return (body, false)
            }
            #expect(head.status == .ok)

            while true {
                switch try await responses.next() {
                case .body(let buffer):
                    body += String(buffer: buffer)
                case .end:
                    return (body, true)
                case .head(let unexpected):
                    Issue.record("Unexpected second head: \(unexpected)")
                    return (body, false)
                case nil:
                    return (body, false)
                }
            }
        } catch {
            // A connection closed mid-response surfaces as an error rather than the end of the stream.
            return (body, false)
        }
    }
}

@available(anyAppleOS 27.0, *)
extension EmbeddedChannel {
    /// Makes an active channel with the HTTP/1.1 pipeline that `NIOHTTPServer` installs, as far as the timeout
    /// handlers, with only the given timeouts enabled.
    fileprivate static func makeHTTP1ServerChannel(
        timeouts: NIOHTTPServerConfiguration.ConnectionTimeouts
    ) throws -> EmbeddedChannel {
        let channel = EmbeddedChannel()
        try channel.pipeline.syncOperations.configureHTTPServerPipeline()
        try channel.pipeline.syncOperations.addHandler(HTTP1ToHTTPServerCodec(secure: false))
        try channel.pipeline.syncOperations.addHandler(HTTPKeepAliveHandler())
        try channel.pipeline.syncOperations.addTimeoutHandlers(timeouts, expectMultipleRequests: true)
        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8080)).wait()
        return channel
    }

    /// Receives two pipelined requests in a single read and answers the first.
    ///
    /// `HTTPServerPipelineHandler` holds the second request back until the first has been answered, then delivers it
    /// from inside the write of the first response's `.end`. On return the second request's head has been read.
    fileprivate func answerFirstOfTwoPipelinedRequests(
        then secondRequest: String = "GET /second HTTP/1.1\r\nHost: localhost\r\n\r\n"
    ) throws {
        try self.writeInbound(ByteBuffer(string: "GET /first HTTP/1.1\r\nHost: localhost\r\n\r\n" + secondRequest))
        try #require(try self.readInboundRequestPart() == "head /first")
        try #require(try self.readInboundRequestPart() == "end")
        try #require(
            try self.readInboundRequestPart() == nil,
            "The second request should be held back until the first has been answered"
        )

        try self.writeOutbound(HTTPResponsePart.head(HTTPResponse(status: .ok)))
        try self.writeOutbound(HTTPResponsePart.end(nil))
        try #require(try self.readInboundRequestPart() == "head /second")
    }

    /// Describes the next request part the pipeline delivered, or returns `nil` if there is none.
    fileprivate func readInboundRequestPart() throws -> String? {
        switch try self.readInbound(as: HTTPRequestPart.self) {
        case .head(let head): "head \(head.path ?? "")"
        case .body: "body"
        case .end: "end"
        case nil: nil
        }
    }
}
