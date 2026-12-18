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
import HTTPAPIs
import HTTPServerWebSockets
import HTTPTypes
import Logging
import NIOCore
import NIOHTTPServer
import NIOPosix
import Testing

/// HTTP/1.1 wire tests. A conforming client would mask every frame, answer control frames
/// and hide the precise boundary between the upgrade and the first WebSocket frame.
@Suite(.timeLimit(.minutes(1)))
struct WebSocketProtocolTests {
    private static let clientClose: [UInt8] = [0x88, 0x82, 0, 0, 0, 0, 3, 232]
    private static let serverClose: [UInt8] = [0x88, 2, 3, 232]
    private static let textA: [UInt8] = [0x81, 0x81, 0, 0, 0, 0, 65]
    private static let textB: [UInt8] = [0x81, 0x81, 0, 0, 0, 0, 66]

    private struct Peer {
        var inbound: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator
        let outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>
        var buffer = ByteBuffer()

        func send(_ bytes: [UInt8]) async throws {
            try await self.outbound.write(ByteBuffer(bytes: bytes))
        }

        mutating func read(_ count: Int) async throws -> [UInt8] {
            while self.buffer.readableBytes < count {
                let next = try await self.inbound.next(isolation: #isolation)
                var bytes = try #require(next)
                self.buffer.writeBuffer(&bytes)
            }
            let bytes = self.buffer.readBytes(length: count)
            return try #require(bytes)
        }

        mutating func expect(_ bytes: [UInt8], sourceLocation: SourceLocation = #_sourceLocation) async throws {
            let received = try await self.read(bytes.count)
            try #require(received == bytes, sourceLocation: sourceLocation)
        }

        mutating func readHead() async throws -> String {
            var head: [UInt8] = []
            while !head.suffix(4).elementsEqual([13, 10, 13, 10]) {
                head += try await self.read(1)
            }
            return String(decoding: head, as: UTF8.self)
        }

        mutating func expectEOF() async throws {
            #expect(self.buffer.readableBytes == 0)
            let next = try await self.inbound.next(isolation: #isolation)
            #expect(next == nil)
        }
    }

    @available(anyAppleOS 27.0, *)
    private static func withWebSocket(
        configuration: NIOHTTPServer.WebSocketConfiguration = .init(),
        early: [UInt8] = [],
        reuse: Bool = false,
        route:
            @escaping @Sendable (
                consuming NIOHTTPServer.WebSocketInbound, consuming NIOHTTPServer.WebSocketOutbound
            ) async throws -> Void = { input, output in
                try await input.forEachMessage { try await output.send($0) }
            },
        body: (inout Peer) async throws -> Void
    ) async throws {
        let (server, _) = try TestHelpers.makeServerAndClientConfiguration(
            for: .plaintextHTTP1_1,
            clientLogger: Logger(label: "WebSocketProtocolTests.client"),
            serverLogger: Logger(label: "WebSocketProtocolTests.server")
        )
        try await TestHelpers.withServer(
            server: server,
            serverHandler: HTTPServerClosureRequestHandler { request, context, reader, sender in
                if request.path == "/hello" {
                    var reader = reader
                    var ended = false
                    while !ended {
                        try await reader.read { _, end in ended = end != nil }
                    }
                    var bytes = UniqueArray<UInt8>(copying: Array("world".utf8))
                    return try await sender.sendAndFinish(
                        .init(status: .ok, headerFields: [.contentLength: "5"]),
                        buffer: &bytes
                    )
                }
                let offer = try #require(
                    NIOHTTPServer.WebSocketUpgradeRequest(request, httpVersion: context.httpVersion)
                )
                try await sender.acceptWebSocketUpgrade(offer, reader: reader, configuration: configuration) {
                    input,
                    output in
                    try await route(input, output)
                }
            }
        ) { (address: NIOHTTPServer.SocketAddress) in
            let port = try #require(address.port)
            let client = try await ClientBootstrap(group: .singletonMultiThreadedEventLoopGroup)
                .connect(host: "127.0.0.1", port: port) { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                    }
                }
            try await client.executeThenClose { inbound, outbound in
                var peer = Peer(inbound: inbound.makeAsyncIterator(), outbound: outbound)
                if reuse {
                    try await peer.send(Array("GET /hello HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8))
                    let first = try await peer.readHead()
                    try #require(first.hasPrefix("HTTP/1.1 200 "))
                    try await peer.expect(Array("world".utf8))
                }
                let upgrade = [
                    "GET /ws HTTP/1.1", "Host: localhost", "Upgrade: websocket", "Connection: Upgrade",
                    "Sec-WebSocket-Version: 13", "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", "", "",
                ].joined(separator: "\r\n")
                try await peer.send(Array(upgrade.utf8) + early)
                let head = try await peer.readHead()
                try #require(head.hasPrefix("HTTP/1.1 101 "))
                #expect(head.contains("s3pPLMBiTxaQ9kYGzzhZRbK+xOo="))
                try await body(&peer)
            }
        }
    }

    @Test("Upgrade fields match whole tokens regardless of case and surrounding whitespace")
    func upgradeTokens() {
        let field: String? = "keep-alive,\tUpGrAdE \t"
        #expect(field.containsToken("Upgrade"))
        #expect(field.containsToken("KEEP-ALIVE"))
        #expect(!field.containsToken("grade"))
        let absent: String? = nil
        #expect(!absent.containsToken("upgrade"))
    }

    @available(anyAppleOS 27.0, *)
    @Test("The first frame coalesced with the request survives the upgrade exactly once")
    func coalescedBytes() async throws {
        try await Self.withWebSocket(early: Self.textA) { peer in
            try await peer.send(Self.textB)
            try await peer.expect([0x81, 1, 65, 0x81, 1, 66])
            try await peer.send(Self.clientClose)
            try await peer.expect(Self.serverClose)
            try await peer.expectEOF()
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("A persistent HTTP connection can upgrade after an ordinary response")
    func upgradeAfterRequest() async throws {
        try await Self.withWebSocket(reuse: true) { _, output in
            try await output.send("after")
        } body: { peer in
            try await peer.expect([0x81, 5] + Array("after".utf8) + Self.serverClose)
            try await peer.send(Self.clientClose)
            try await peer.expectEOF()
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("Binary echoes use the shortest length encoding at both boundaries")
    func lengthEncodings() async throws {
        // The extended lengths below are in network byte order. All client masks are zero.
        let lengths: [(Int, [UInt8])] = [
            (0, [0]), (1, [1]), (125, [125]), (126, [126, 0, 126]), (65_535, [126, 255, 255]),
            (65_536, [127, 0, 0, 0, 0, 0, 1, 0, 0]), (200_000, [127, 0, 0, 0, 0, 0, 3, 13, 64]),
        ]
        try await Self.withWebSocket { peer in
            for (size, length) in lengths {
                let payload = (0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) }
                var header = [0x82] + length
                let expected = header + payload
                header[1] |= 0x80
                try await peer.send(header + [0, 0, 0, 0] + payload)
                try await peer.expect(expected)
            }
            try await peer.send(Self.clientClose)
            try await peer.expect(Self.serverClose)
            try await peer.expectEOF()
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("Ping interrupts a text message with one Unicode scalar split across three fragments")
    func fragmentedText() async throws {
        try await Self.withWebSocket { peer in
            try await peer.send([0x01, 0x88, 0, 0, 0, 0] + Array("Hello, ".utf8) + [0xf0])
            try await peer.send([0, 0x82, 0, 0, 0, 0, 0x9f, 0x8c])
            try await peer.send([0x89, 0x83, 0, 0, 0, 0, 1, 2, 3])
            try await peer.expect([0x8a, 3, 1, 2, 3])
            try await peer.send([0x80, 0x82, 0, 0, 0, 0, 0x8d, 0x21])
            try await peer.expect([0x81, 12] + Array("Hello, 🌍!".utf8))
            try await peer.send(Self.clientClose)
            try await peer.expect(Self.serverClose)
            try await peer.expectEOF()
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("Reject unmasked input and invalid UTF-8 as soon as the error is known")
    func invalidFrames() async throws {
        let cases: [([UInt8], UInt8)] = [
            ([0x81, 1, 65], 234),  // unmasked, 1002
            ([0x81, 0x82, 0, 0, 0, 0, 0xc3, 0x28], 239),  // invalid UTF-8, 1007
            ([0x81, 0x84, 0, 0, 0, 0, 0xf4, 0x90], 239),  // impossible prefix, two bytes still missing
        ]
        for (frame, lowByte) in cases {
            try await Self.withWebSocket { peer in
                try await peer.send(frame)
                try await peer.expect([0x88, 2, 3, lowByte])
                try await peer.expectEOF()
            }
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("Invalid text in a non-final fragment fails before the next Ping")
    func invalidFragmentedText() async throws {
        let cases: [[UInt8]] = [
            [0x01, 0x82, 0, 0, 0, 0, 0xc3, 0x28],
            [0x01, 0x83, 0, 0, 0, 0, 0xe2, 0x82, 0x41],
            // Split a scalar across frames after an already validated ASCII prefix.
            [0x01, 0x82, 0, 0, 0, 0, 65, 0xc3, 0x00, 0x81, 0, 0, 0, 0, 0x28],
        ]
        let ping: [UInt8] = [0x89, 0x82, 0, 0, 0, 0, 1, 2]
        for fragments in cases {
            try await Self.withWebSocket { peer in
                try await peer.send(fragments + ping)
                try await peer.expect([0x88, 2, 3, 239])  // Close 1007, without waiting for FIN.
                try await peer.expectEOF()
            }
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("Default reads preserve replies before a Close or protocol error")
    func orderedEcho() async throws {
        let endings: [([UInt8], UInt16)] = [
            (Self.clientClose + [0x89, 0x80, 0, 0, 0, 0], 1000),  // Normal Close followed by Ping.
            ([0x83, 0x80, 0, 0, 0, 0], 1002),  // Reserved opcode.
            ([0x88, 0x82, 0, 0, 0, 0, 0x13, 0x88], 1002),  // Close(5000).
            ([0x88, 0x82, 0, 0, 0, 0, 0xff, 0xff], 1002),  // Close(65535).
        ]
        for (ending, code) in endings {
            try await Self.withWebSocket { peer in
                try await peer.send(Self.textA + Self.textB + ending)
                try await peer.expect([
                    0x81, 1, 65, 0x81, 1, 66, 0x88, 2, UInt8(code >> 8), UInt8(truncatingIfNeeded: code),
                ])
                try await peer.expectEOF()
            }
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("Invalid local Close frames fail without writing")
    func localValidation() async throws {
        let frames: [(NIOHTTPServer.WebSocketCloseCode, String)] = [
            (1005, ""), (1006, ""), (1010, ""), (1000, String(repeating: "x", count: 124)),
        ]
        for (code, reason) in frames {
            try await Self.withWebSocket { _, output in
                do {
                    try await output.close(code: code, reason: reason)
                    Issue.record("Accepted an invalid server Close frame")
                } catch let error as NIOHTTPServer.WebSocketError {
                    #expect(error == .invalidControlFrame)
                }
            } body: { peer in
                // Even a failed close consumes the writer. Returning sends the default Close.
                try await peer.expect(Self.serverClose)
                try await peer.send(Self.clientClose)
                try await peer.expectEOF()
            }
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("Only the Pong matching the current automatic Ping renews the heartbeat")
    func heartbeat() async throws {
        var configuration = NIOHTTPServer.WebSocketConfiguration()
        configuration.pingInterval = .milliseconds(150)
        configuration.pongTimeout = .seconds(1)
        try await Self.withWebSocket(configuration: configuration) { input, _ in
            try await input.forEachMessage { _ in }
        } body: { peer in
            func readPing(_ peer: inout Peer) async throws -> [UInt8] {
                try await peer.expect([0x89])
                let length = try await peer.read(1)[0]
                try #require(length <= 125)
                return try await peer.read(Int(length))
            }

            let first = try await readPing(&peer)
            let pong: [UInt8] = [0x8a, UInt8(first.count) | 0x80, 0, 0, 0, 0] + first
            try await peer.send(pong)
            let second = try await readPing(&peer)
            #expect(first != second)
            try await peer.send(pong + Self.textA)
            try await peer.expectEOF()
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("Inbound traffic renews the read deadline and completed writes clear their deadlines")
    func activeDeadlines() async throws {
        var configuration = NIOHTTPServer.WebSocketConfiguration()
        configuration.readIdleTimeout = .seconds(2)
        configuration.writeTimeout = .milliseconds(300)
        try await Self.withWebSocket(configuration: configuration) { peer in
            // Each pause exceeds the write deadline. Six echoes span more than one read budget.
            for byte in UInt8(48)..<54 {
                try await peer.send([0x81, 0x81, 0, 0, 0, 0, byte])
                try await peer.expect([0x81, 1, byte])
                try await Task.sleep(for: .milliseconds(500))
            }
            try await peer.expectEOF()
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test(
        "The Close deadline disconnects an unresponsive peer even before the route returns",
        arguments: [false, true]
    )
    func unansweredClose(explicit: Bool) async throws {
        let timeout = Duration.seconds(1)
        try await Self.withWebSocket(configuration: .init(closeTimeout: timeout)) { input, output in
            guard let first = try await input.receive() else { return }
            if explicit {
                try await output.close()
                _ = try await first.remaining().forEachMessage { _ in }
            } else {
                try await output.send("only message")
            }
        } body: { peer in
            let start = ContinuousClock.now
            try await peer.send(Self.textA)
            if !explicit { try await peer.expect([0x81, 12] + Array("only message".utf8)) }
            try await peer.expect(Self.serverClose)
            try await peer.expectEOF()
            let elapsed = start.duration(to: .now)
            #expect(elapsed >= timeout)
            #expect(elapsed < .seconds(5))
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("Ping still gets a Pong after the server sends Close")
    func pingWhileClosing() async throws {
        try await Self.withWebSocket { input, output in
            try await output.close()
            _ = try await input.forEachMessage { _ in }
        } body: { peer in
            try await peer.expect(Self.serverClose)
            try await peer.send([0x89, 0x81, 0, 0, 0, 0, 42])
            try await peer.expect([0x8a, 1, 42])
            try await peer.send(Self.clientClose)
            try await peer.expectEOF()
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("An idle send-only route handles Ping and peer Close without reading")
    func idleControlFrame() async throws {
        let (hold, release) = AsyncStream<Void>.makeStream()
        try await Self.withWebSocket(configuration: .init(maxMessageSize: 1)) { _, _ in
            for await _ in hold {}
        } body: { peer in
            defer { release.finish() }
            try await peer.send([0x89, 0x82, 0, 0, 0, 0, 1, 2])
            try await peer.expect([0x8a, 2, 1, 2])
            try await peer.send(Self.clientClose)
            try await peer.expect(Self.serverClose)
            try await peer.expectEOF()
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("An answered Close ends TCP before a busy route returns without cancelling the route")
    func busyRouteAfterClose() async throws {
        let timeout = Duration.seconds(2)
        let (hold, release) = AsyncStream<Void>.makeStream()
        let (finished, result) = AsyncStream<Bool>.makeStream()
        try await Self.withWebSocket(configuration: .init(closeTimeout: timeout)) { input, output in
            defer { result.finish() }
            guard try await input.receive() != nil else { return }
            try await output.close()
            for await _ in hold {}
            result.yield(!Task.isCancelled)
        } body: { peer in
            defer { release.finish() }
            try await peer.send(Self.textA)
            try await peer.expect(Self.serverClose)
            try await peer.send(Self.clientClose)
            try await peer.expectEOF()
            // Keep the route busy past the original closing deadline, even after TCP has closed.
            try await Task.sleep(for: timeout + .milliseconds(150))
            release.finish()
            let completed = await finished.first { _ in true }
            #expect(completed == true)
        }
    }
}
