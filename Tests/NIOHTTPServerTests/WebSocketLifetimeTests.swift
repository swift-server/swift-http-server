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
import NIOConcurrencyHelpers
import NIOCore
import NIOHPACK
import NIOHTTP2
import NIOHTTPTypes
import Testing

@testable import NIOHTTPServer

/// What a WebSocket does when its peer, or the route using it, stops cooperating.
///
/// Every test speaks raw HTTP/2 frames, so that it can tell a stream that ended from one that was reset.
@Suite
struct WebSocketLifetimeTests {
    @available(anyAppleOS 27.0, *)
    @Test("AsyncStreaming forwards whole messages and a final batch before Close", .timeLimit(.minutes(1)))
    func finalBatch() async throws {
        try await Self.withWebSocket(configuration: .init()) { _, input, output in
            guard let received = try await input.receive() else {
                Issue.record("Missing first message")
                return
            }
            var writer = output
            var batch = UniqueArray<NIOHTTPServer.WebSocketMessage>()
            batch.append(received.message)
            try await writer.write(buffer: &batch)
            let drained = batch.isEmpty
            #expect(drained)
            let reader = received.remaining()
            batch.append(.text("two"))
            batch.append(.binary([]))
            try await writer.finish(buffer: &batch, finalElement: ())
            let isEmpty = batch.isEmpty
            #expect(isEmpty)
            let close = try await reader.forEachMessage { _ in Issue.record("Unexpected message") }
            #expect(close.code == 1000)
        } onExit: { error in
            #expect(error == nil)
        } body: { _, inbound, outbound in
            try await outbound.write(Self.clientFrame(opcode: 0x1, Array("one".utf8)))
            let frames = try await Self.answerClose(inbound, outbound)
            #expect(
                frames == [
                    .init(opcode: 1, payload: Array("one".utf8)),
                    .init(opcode: 1, payload: Array("two".utf8)),
                    .init(opcode: 2, payload: []),
                    .init(opcode: 8, payload: [3, 232]),
                ]
            )
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("A terminal pull returns neither a message nor a reader", .timeLimit(.minutes(1)))
    func terminalPull() async throws {
        try await Self.withWebSocket(configuration: .init()) { _, input, output in
            try await output.close()
            if let _ = try await input.receive() {
                Issue.record("Close produced another reader")
            }
        } onExit: { error in
            #expect(error == nil)
        } body: { _, inbound, outbound in
            let frames = try await Self.answerClose(inbound, outbound)
            #expect(frames == [.init(opcode: 8, payload: [3, 232])])
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("UTF-8 bytes use the text opcode and reject invalid scalars without writing")
    func textBytes() async throws {
        try await Self.withWebSocket(configuration: .init()) { _, _, output in
            await #expect(throws: NIOHTTPServer.WebSocketError.invalidPayloadData) {
                try await output.send(text: [0xC0, 0xAF])
            }
            try await output.send(text: [0, 0xE2, 0x82, 0xAC].dropFirst())
            try await output.send(text: [])
        } onExit: { error in
            #expect(error == nil)
        } body: { _, inbound, outbound in
            let frames = try await Self.answerClose(inbound, outbound)
            #expect(
                frames == [
                    .init(opcode: 1, payload: [0xE2, 0x82, 0xAC]),
                    .init(opcode: 1, payload: []),
                    .init(opcode: 8, payload: [3, 232]),
                ]
            )
        }
    }

    @available(anyAppleOS 27.0, *)
    private static func answerClose(
        _ inbound: NIOAsyncChannelInboundStream<HTTP2Frame.FramePayload>,
        _ outbound: Frames
    ) async throws -> [ServerFrames.Frame] {
        var frames = ServerFrames()
        var answered = false
        for try await payload in inbound {
            if case .rstStream = payload { Issue.record("Unexpected reset") }
            guard case .data(let data) = payload else { continue }
            frames.append(data)
            if !answered, frames.all().last?.opcode == 0x8 {
                answered = true
                try await outbound.write(Self.clientFrame(opcode: 0x8, [3, 232]))
                try await outbound.write(.data(.init(data: .byteBuffer(ByteBuffer()), endStream: true)))
            }
            if data.endStream { break }
        }
        return frames.all()
    }

    @available(anyAppleOS 27.0, *)
    @Test("Two channel sources feed a single WebSocket writer", .timeLimit(.minutes(1)))
    func channelProducers() async throws {
        typealias Messages = MultiProducerSingleConsumerAsyncChannel<NIOHTTPServer.WebSocketMessage, Void, Never>
        try await Self.withWebSocket(configuration: .init()) { _, _, output in
            var socket = output
            try await Messages.withChannel(backpressureStrategy: .watermark(low: 1, high: 2)) { channel, source in
                var channel = channel
                var source = source
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for name in ["left", "right"] {
                        var writer = source.clone()
                        group.addTask {
                            var batch = UniqueArray<NIOHTTPServer.WebSocketMessage>()
                            for index in 0..<3 { batch.append(.text("\(name)\(index)")) }
                            try await writer.write(buffer: &batch)
                        }
                    }
                    // The channel admits a whole batch even if it exceeds the high watermark.
                    // The socket still enforces its message limit and acknowledges each write.
                    var forwarded = 0
                    while forwarded < 6 {
                        try await channel.read { buffer, _ in
                            forwarded += buffer.count
                            try await socket.write(buffer: &buffer)
                        }
                    }
                    try await group.waitForAll()
                }
                source.finish()
            }
        } onExit: { error in
            #expect(error == nil)
        } body: { _, inbound, outbound in
            let frames = try await Self.answerClose(inbound, outbound)
            let texts = frames.filter { $0.opcode == 1 }.map { String(decoding: $0.payload, as: UTF8.self) }
            #expect(texts.filter { $0.hasPrefix("left") } == ["left0", "left1", "left2"])
            #expect(texts.filter { $0.hasPrefix("right") } == ["right0", "right1", "right2"])
            #expect(frames.count == 7)
            #expect(frames.last == .init(opcode: 8, payload: [3, 232]))
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("A producer racing a peer Close ends normally", .timeLimit(.minutes(1)))
    func producerAfterPeerClose() async throws {
        let (hold, release) = AsyncStream<Void>.makeStream()
        let (publish, trigger) = AsyncStream<Void>.makeStream()
        let (finished, finish) = AsyncStream<Void>.makeStream()
        try await Self.withWebSocket(configuration: .init()) { _, input, output in
            try await input.run(
                with: output,
                receiving: { messages, _ in
                    try await messages.forEachMessage { _ in
                        // Keep the receiver busy until the producer ends the session.
                        for await _ in hold {}
                    }
                },
                sending: [
                    { sender in
                        for await _ in publish {}
                        try await sender.send("update")
                    }
                ]
            )
        } onExit: { error in
            #expect(error == nil)
            finish.finish()
        } body: { _, inbound, outbound in
            defer {
                trigger.finish()
                release.finish()
            }
            try await outbound.write(Self.clientFrame(opcode: 1, [65]))
            try await outbound.write(Self.clientFrame(opcode: 8, [3, 232]))
            var frames = ServerFrames()
            for try await payload in inbound {
                if case .rstStream = payload { Issue.record("Unexpected reset") }
                guard case .data(let data) = payload else { continue }
                frames.append(data)
                if data.endStream { break }
            }
            try #require(frames.all() == [.init(opcode: 8, payload: [3, 232])])
            // The peer has seen a normal Close. A concurrent broadcast can still try to send.
            trigger.finish()
            try await outbound.write(.data(.init(data: .byteBuffer(ByteBuffer()), endStream: true)))
            for await _ in finished {}
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("A producer throwing closed before a peer Close still fails the route", .timeLimit(.minutes(1)))
    func producerErrorBeforeClose() async throws {
        try await Self.withWebSocket(configuration: .init()) { _, input, output in
            try await input.run(
                with: output,
                receiving: { messages, _ in
                    try await messages.forEachMessage { _ in }
                },
                sending: [{ _ in throw NIOHTTPServer.WebSocketError.closed }]
            )
        } onExit: { error in
            #expect(error as? NIOHTTPServer.WebSocketError == .closed)
        } body: { _, inbound, outbound in
            let frames = try await Self.answerClose(inbound, outbound)
            #expect(frames == [.init(opcode: 8, payload: [3, 243])])  // Close 1011
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("A stalled consumer applies count and byte backpressure", .timeLimit(.minutes(1)), arguments: [false, true])
    func stalledConsumer(largeMessages: Bool) async throws {
        let messageCount = largeMessages ? 8 : 256
        let messageSize = largeMessages ? 1 << 20 : 32 << 10
        let (hold, release) = AsyncStream.makeStream(of: Void.self)
        let (counts, received) = AsyncStream.makeStream(of: Int.self)

        let configuration = NIOHTTPServer.WebSocketConfiguration()
        try await Self.withWebSocket(configuration: configuration) { _, inbound, _ in
            // The route is busy with something else while the peer sends far more than the WebSocket buffers.
            for await _ in hold { break }
            var count = 0
            try await inbound.forEachMessage { message in
                guard case .binary(let bytes) = message, bytes.count == messageSize,
                    Int(bytes[0]) << 8 | Int(bytes[1]) == count
                else {
                    Issue.record("Message \(count) arrived out of order or damaged")
                    return
                }
                count += 1
            }
            received.yield(count)
        } onExit: { _ in
            received.finish()
        } body: { channel, inbound, outbound in
            let written = NIOLockedValueBox(0)
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    for index in 0..<messageCount {
                        var payload = [UInt8](repeating: 42, count: messageSize)
                        payload[0] = UInt8(index >> 8)
                        payload[1] = UInt8(index & 0xFF)
                        try await outbound.write(Self.clientFrame(opcode: 0x2, payload))
                        written.withLockedValue { $0 += 1 }
                        try await channel.eventLoop.submit {}.get()
                    }
                    try await outbound.write(Self.clientFrame(opcode: 0x8, [3, 232]))
                }

                // The peer's writes stop completing once every buffer between it and the route is full.
                let stalledAt = try await TestHelpers.waitUntilHeldBack(channel) { written.withLockedValue { $0 } }
                // With 1 MiB payloads the default 4 MiB limit must stall the sender before the eighth.
                // Small messages hit the count limit first, with some extra in transport buffers.
                #expect(
                    stalledAt < (largeMessages ? 8 : 64),
                    "Nothing held the peer back: it got \(stalledAt) messages through"
                )

                release.yield()
                var frames = ServerFrames()
                var reset: NIOHTTP2.HTTP2ErrorCode?
                read: for try await payload in inbound {
                    switch payload {
                    case .data(let data):
                        frames.append(data)
                        if data.endStream {
                            try await outbound.write(.data(.init(data: .byteBuffer(ByteBuffer()), endStream: true)))
                            break read
                        }
                    case .rstStream(let code):
                        reset = code
                        break read
                    default:
                        break
                    }
                }
                #expect(reset == nil)
                #expect(frames.all() == [.init(opcode: 0x8, payload: [3, 232])])
                try await group.waitForAll()
            }
            let count = await counts.first(where: { _ in true })
            #expect(count == messageCount)
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test(
        "Closing releases a reader waiting for inbox space",
        .timeLimit(.minutes(1)),
        arguments: [false, true]
    )
    func closeWithBacklog(byteBound: Bool) async throws {
        let messageCount = 256
        let (hold, release) = AsyncStream.makeStream(of: Void.self)
        let (finished, finish) = AsyncStream.makeStream(of: Void.self)
        var configuration = NIOHTTPServer.WebSocketConfiguration(closeTimeout: .seconds(10))
        if byteBound { configuration.maxInboundBufferSize = configuration.maxMessageSize }
        try await Self.withWebSocket(configuration: configuration) { _, _, outbound in
            // The route never reads. It closes once the peer's backlog has stopped the reader.
            for await _ in hold { break }
            try await outbound.close()
        } onExit: { error in
            if let error { Issue.record("The WebSocket did not close cleanly: \(error)") }
            finish.finish()
        } body: { channel, inbound, outbound in
            let written = NIOLockedValueBox(0)
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    for _ in 0..<messageCount {
                        try await outbound.write(Self.clientFrame(opcode: 0x2, [UInt8](repeating: 42, count: 32 << 10)))
                        written.withLockedValue { $0 += 1 }
                        try await channel.eventLoop.submit {}.get()
                    }
                    // The peer's own Close is behind everything else it sent, so the server has to read through
                    // the backlog, keeping none of it, to find it.
                    try await outbound.write(Self.clientFrame(opcode: 0x8, [3, 232]))
                }
                let stalledAt = try await TestHelpers.waitUntilHeldBack(channel) { written.withLockedValue { $0 } }
                #expect(stalledAt < 64, "Nothing held the peer back: it got \(stalledAt) messages through")
                release.yield()

                let start = ContinuousClock.now
                var frames = ServerFrames()
                var reset: NIOHTTP2.HTTP2ErrorCode?
                read: for try await payload in inbound {
                    switch payload {
                    case .data(let data):
                        frames.append(data)
                        if data.endStream {
                            try await outbound.write(.data(.init(data: .byteBuffer(ByteBuffer()), endStream: true)))
                            break read
                        }
                    case .rstStream(let code):
                        reset = code
                        break read
                    default:
                        break
                    }
                }
                #expect(reset == nil)
                #expect(frames.all() == [.init(opcode: 0x8, payload: [3, 232])])
                #expect(start.duration(to: .now) < .seconds(5), "The closing handshake waited for the timeout")
                try await group.waitForAll()
            }
            // Keep the client connection alive until the server has observed our END_STREAM.
            for await _ in finished {}
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("A send-only route answers Ping and Close with unread data", .timeLimit(.minutes(1)))
    func unreadBeforeClose() async throws {
        let (hold, release) = AsyncStream<Void>.makeStream()
        let (finished, finish) = AsyncStream.makeStream(of: Void.self)
        try await Self.withWebSocket(configuration: .init()) { _, _, _ in
            for await _ in hold {}
        } onExit: { error in
            #expect(error == nil)
            finish.finish()
        } body: { _, inbound, outbound in
            defer { release.finish() }
            try await outbound.write(Self.clientFrame(opcode: 1, [65]))
            try await outbound.write(Self.clientFrame(opcode: 9, [42]))
            try await outbound.write(Self.clientFrame(opcode: 8, [3, 232]))
            var frames = ServerFrames()
            for try await payload in inbound {
                guard case .data(let data) = payload else { continue }
                frames.append(data)
                if data.endStream { break }
            }
            #expect(frames.all() == [.init(opcode: 10, payload: [42]), .init(opcode: 8, payload: [3, 232])])
            try await outbound.write(.data(.init(data: .byteBuffer(ByteBuffer()), endStream: true)))
            // Keep the connection open until the handler has observed END_STREAM and returned.
            release.finish()
            for await _ in finished {}
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("A successful Close ends the stream before the route returns", .timeLimit(.minutes(1)))
    func busyRouteAfterClose() async throws {
        let (hold, release) = AsyncStream.makeStream(of: Void.self)
        let (outcomes, outcome) = AsyncStream.makeStream(of: Bool.self)
        try await Self.withWebSocket(configuration: .init(closeTimeout: .milliseconds(300))) { _, _, outbound in
            try await outbound.close()
            for await _ in hold {}
            try Task.checkCancellation()
        } onExit: { error in
            outcome.yield(error == nil)
        } body: { _, inbound, outbound in
            defer { release.finish() }
            var frames = ServerFrames()
            var answered = false
            var sawEnd = false
            read: for try await payload in inbound {
                switch payload {
                case .data(let data):
                    frames.append(data)
                    if !answered, !frames.all().isEmpty {
                        answered = true
                        try await outbound.write(Self.clientFrame(opcode: 0x8, [3, 232]))
                    }
                    if data.endStream {
                        sawEnd = true
                        try await outbound.write(.data(.init(data: .byteBuffer(ByteBuffer()), endStream: true)))
                        break read
                    }
                case .rstStream(let code):
                    Issue.record("Both Close frames were exchanged, but the stream was reset: \(code)")
                    break read
                default: break
                }
            }
            try #require(sawEnd)
            #expect(frames.all() == [.init(opcode: 0x8, payload: [3, 232])])
            // The route outlives both budgets. Neither should still be running after both FINs.
            try await Task.sleep(for: .milliseconds(700))
            release.finish()
            let success = await outcomes.first(where: { _ in true })
            #expect(success == true)
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("Transport EOF without a Close fails even when the route never reads", .timeLimit(.minutes(1)))
    func sendOnlyRouteMissingClose() async throws {
        let (outcomes, outcome) = AsyncStream.makeStream(of: Bool.self)
        try await Self.withWebSocket(configuration: .init()) { _, _, _ in
        } onExit: { error in
            outcome.yield((error as? NIOHTTPServer.WebSocketError) == .abnormalClosure)
        } body: { _, inbound, outbound in
            var frames = ServerFrames()
            for try await payload in inbound {
                guard case .data(let data) = payload else { continue }
                frames.append(data)
                if !frames.all().isEmpty { break }
            }
            try #require(frames.all() == [.init(opcode: 0x8, payload: [3, 232])])
            try await outbound.write(.data(.init(data: .byteBuffer(ByteBuffer()), endStream: true)))
            let abnormal = await outcomes.first(where: { _ in true })
            #expect(abnormal == true)
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("An unanswered Close resets the stream once the close timeout passes", .timeLimit(.minutes(1)))
    func unansweredClose() async throws {
        let (outcomes, outcome) = AsyncStream.makeStream(of: Bool.self)
        try await Self.withWebSocket(configuration: .init(closeTimeout: .milliseconds(200))) { _, _, _ in
        } onExit: { error in
            outcome.yield(error == nil)
        } body: { _, inbound, _ in
            let start = ContinuousClock.now
            let (frames, sawEnd, reset) = try await Self.readToEnd(inbound)
            let elapsed = start.duration(to: .now)
            #expect(frames == [.init(opcode: 0x8, payload: [3, 232])])
            #expect(!sawEnd)
            #expect(reset == .cancel)
            #expect(elapsed >= .milliseconds(200))
            #expect(elapsed < .seconds(2))
            let returned = await outcomes.first(where: { _ in true })
            #expect(returned == false, "The handler should learn that the WebSocket did not close cleanly")
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test(
        "CONNECT trailers are a stream error even after the WebSocket reader exits",
        .timeLimit(.minutes(1)),
        arguments: [true, false]
    )
    func connectTrailers(afterClose: Bool) async throws {
        let (outcomes, outcome) = AsyncStream.makeStream(of: Bool.self)
        try await Self.withWebSocket(configuration: .init()) { _, inbound, _ in
            if !afterClose {
                _ = try await inbound.forEachMessage { _ in }
            }
        } onExit: { error in
            outcome.yield(error == nil)
        } body: { _, inbound, outbound in
            var answered = false
            var reset: NIOHTTP2.HTTP2ErrorCode?
            var sentTrailers = false
            read: for try await payload in inbound {
                switch payload {
                case .headers where !afterClose:
                    try await outbound.write(.headers(.init(headers: ["x-test": "end"], endStream: true)))
                    sentTrailers = true
                case .data(let data) where afterClose:
                    if !answered {
                        try await outbound.write(Self.clientFrame(opcode: 8, [3, 232]))
                        answered = true
                    }
                    if data.endStream {
                        try await outbound.write(.headers(.init(headers: ["x-test": "end"], endStream: true)))
                        sentTrailers = true
                    }
                case .rstStream(let code):
                    reset = code
                    break read
                default: break
                }
            }
            #expect(sentTrailers)
            // Once both ends have closed, the client can no longer observe a reset on that stream.
            if !afterClose { #expect(reset == .protocolError) }
            let success = await outcomes.first(where: { _ in true })
            #expect(success == false)
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("A peer that answers Close but never ends its stream is reset", .timeLimit(.minutes(1)))
    func answeredCloseWithoutEndOfStream() async throws {
        try await Self.withWebSocket(configuration: .init(closeTimeout: .seconds(1))) { _, _, _ in
        } onExit: { _ in
        } body: { _, inbound, outbound in
            let start = ContinuousClock.now
            var frames = ServerFrames()
            var sawEnd = false
            var reset: NIOHTTP2.HTTP2ErrorCode?
            var answered = false
            read: for try await payload in inbound {
                switch payload {
                case .data(let data):
                    frames.append(data)
                    sawEnd = sawEnd || data.endStream
                    if !answered, !frames.all().isEmpty {
                        // Spend part of the handshake budget, then leave the stream open.
                        answered = true
                        try await Task.sleep(for: .milliseconds(200))
                        try await outbound.write(Self.clientFrame(opcode: 0x8, [3, 232]))
                    }
                case .rstStream(let code):
                    reset = code
                    break read
                default:
                    break
                }
            }
            let elapsed = start.duration(to: .now)
            #expect(frames.all() == [.init(opcode: 0x8, payload: [3, 232])])
            #expect(sawEnd, "The closing handshake finished, so the server should end its side in order first")
            #expect(reset == .cancel)
            // The peer took 200 ms to answer. The transport then gets a full second of its own.
            #expect(elapsed >= .milliseconds(1200))
            #expect(elapsed < .seconds(4))
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("The close timeout releases the stream while the route is still running", .timeLimit(.minutes(1)))
    func routeIgnoresClosedWebSocket() async throws {
        try await Self.withWebSocket(configuration: .init(closeTimeout: .milliseconds(200))) { _, _, outbound in
            try await outbound.close()
            // The route does not look at its WebSocket again for a while.
            try await Task.sleep(for: .seconds(2))
        } onExit: { _ in
        } body: { _, inbound, _ in
            let start = ContinuousClock.now
            let (frames, _, reset) = try await Self.readToEnd(inbound)
            let elapsed = start.duration(to: .now)
            #expect(frames == [.init(opcode: 0x8, payload: [3, 232])])
            #expect(reset == .cancel)
            #expect(elapsed >= .milliseconds(200))
            #expect(elapsed < .seconds(1), "The stream stayed open for \(elapsed), until the route returned")
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("Idle timeout releases a stalled route with eight maximum-size messages", .timeLimit(.minutes(1)))
    func idleWithFullInbox() async throws {
        let (hold, release) = AsyncStream.makeStream(of: Void.self)
        let (outcomes, result) = AsyncStream.makeStream(of: Bool.self)
        var configuration = NIOHTTPServer.WebSocketConfiguration()
        configuration.maxInboundBufferSize = 8 * configuration.maxMessageSize
        configuration.readIdleTimeout = .milliseconds(600)
        let size = configuration.maxMessageSize
        try await Self.withWebSocket(configuration: configuration) { _, messages, _ in
            for await _ in hold {}
            // Retaining the reader after timeout must not retain the backlog.
            do {
                if let _ = try await messages.receive() {
                    Issue.record("A queued message survived the timeout")
                }
            } catch {
                #expect(error as? NIOHTTPServer.WebSocketError == .abnormalClosure)
            }
        } onExit: { error in
            result.yield(error != nil)
        } body: { _, inbound, outbound in
            defer { release.finish() }
            let message = [UInt8](repeating: 42, count: size)
            for _ in 0..<8 {
                try await outbound.write(Self.clientFrame(opcode: 2, message))
            }
            let (frames, _, reset) = try await Self.readToEnd(inbound)
            #expect(frames.isEmpty)
            #expect(reset == .cancel)
            release.finish()
            let failed = await outcomes.first(where: { _ in true })
            #expect(failed == true)
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("Completed sends never renew the read idle timer", .timeLimit(.minutes(1)))
    func oneWayIdle() async throws {
        var configuration = NIOHTTPServer.WebSocketConfiguration()
        configuration.readIdleTimeout = .milliseconds(500)
        try await Self.withWebSocket(configuration: configuration) { _, _, writer in
            for _ in 0..<80 {
                try await writer.send("tick")
                try await Task.sleep(for: .milliseconds(50))
            }
        } onExit: { error in
            #expect(error != nil)
        } body: { _, inbound, _ in
            let (frames, _, reset) = try await Self.readToEnd(inbound)
            #expect(frames.count > 1 && frames.count < 80)
            #expect(reset == .cancel)
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("Write deadline interrupts a blocked send without queuing Close", .timeLimit(.minutes(1)))
    func activeWriteTimeout() async throws {
        let (results, result) = AsyncStream.makeStream(of: (Int, Duration).self)
        var configuration = NIOHTTPServer.WebSocketConfiguration()
        configuration.writeTimeout = .milliseconds(300)
        try await Self.withWebSocket(configuration: configuration) { channel, _, outbound in
            let block = [UInt8](repeating: 42, count: 32 << 10)
            var sent = 0
            while sent < 512 {
                let start = ContinuousClock.now
                do {
                    try await outbound.send(block)
                } catch {
                    result.yield((sent, start.duration(to: .now)))
                    throw error
                }
                sent += 1
                try await channel.eventLoop.submit {}.get()
            }
        } onExit: { error in
            #expect(error != nil)
            result.finish()
        } body: { _, _, _ in
            let outcome = await results.first(where: { _ in true })
            let (sent, elapsed) = try #require(outcome)
            #expect(sent > 0 && sent < 512)
            #expect(elapsed >= .milliseconds(300))
            #expect(elapsed < .seconds(2))
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("The close timeout wakes a send that flow control is holding", .timeLimit(.minutes(1)))
    func closeTimeoutWakesBlockedSend() async throws {
        let (results, result) = AsyncStream.makeStream(of: (sent: Int, waited: Duration).self)
        try await Self.withWebSocket(configuration: .init(maxOutboundBufferSize: 127, closeTimeout: .milliseconds(200)))
        {
            channel,
            input,
            outbound in
            let sent = NIOLockedValueBox(0)
            let closeTime = NIOLockedValueBox<ContinuousClock.Instant?>(nil)
            defer {
                let closedAt = closeTime.withLockedValue { $0 }
                result.yield((sent.withLockedValue { $0 }, closedAt.map { $0.duration(to: .now) } ?? .zero))
            }
            try await input.run(
                with: outbound,
                receiving: { _, sender in
                    _ = try await TestHelpers.waitUntilHeldBack(channel) { sent.withLockedValue { $0 } }
                    // The writer is occupied, so the 130-byte frame now has to fit in the queue.
                    await #expect(throws: NIOHTTPServer.WebSocketError.bufferFull) {
                        try await sender.send([UInt8](repeating: 42, count: 126))
                    }
                    closeTime.withLockedValue { $0 = .now }
                    // Returning starts Close even with a blocked send in the other child.
                },
                sending: [
                    { output in
                        let block = [UInt8](repeating: 42, count: 32 << 10)
                        for _ in 0..<512 {
                            try await output.send(block)
                            sent.withLockedValue { $0 += 1 }
                            try await channel.eventLoop.submit {}.get()
                        }
                    }
                ]
            )
        } onExit: { _ in
            result.finish()
        } body: { _, _, _ in
            // Reading nothing is what holds the server's sends back.
            let outcome = await results.first(where: { _ in true })
            let (sent, waited) = try #require(outcome)
            #expect(sent > 0 && sent < 512)
            #expect(waited >= .milliseconds(200))
            #expect(waited < .seconds(2))
        }
    }
}

// MARK: - Helpers

@available(anyAppleOS 27.0, *)
extension WebSocketLifetimeTests {
    typealias Frames = NIOAsyncChannelOutboundWriter<HTTP2Frame.FramePayload>

    /// Opens a WebSocket over an HTTP/2 Extended CONNECT stream, and runs `body` with the stream's raw frames.
    ///
    /// - Parameters:
    ///   - route: What the server does with the WebSocket. It is also given the server's channel for the stream.
    ///   - onExit: Called on the server with the error accepting the WebSocket threw, or `nil` if it returned.
    ///   - body: What the client does, given its channel for the stream and the frames in each direction.
    static func withWebSocket(
        configuration: NIOHTTPServer.WebSocketConfiguration,
        route:
            @escaping @Sendable (
                any Channel, consuming NIOHTTPServer.WebSocketInbound, consuming NIOHTTPServer.WebSocketOutbound
            ) async throws -> Void,
        onExit: @escaping @Sendable ((any Error)?) -> Void,
        body: (any Channel, NIOAsyncChannelInboundStream<HTTP2Frame.FramePayload>, Frames) async throws -> Void
    ) async throws {
        var (server, client) = try TestHelpers.makeServerAndClientConfiguration(
            for: .http2,
            clientLogger: Logger(label: "WebSocketLifetimeTests.client"),
            serverLogger: Logger(label: "WebSocketLifetimeTests.server")
        ) { configuration in
            configuration.supportedHTTPVersions = [.http2(config: .init(enableConnectProtocol: true))]
        }
        let negotiation = client.observeExtendedConnect()
        try await TestHelpers.withClientServerConnection(
            clientConfiguration: client,
            server: server,
            serverHandler: HTTPServerClosureRequestHandler { request, context, reader, sender in
                let handshake = try #require(
                    NIOHTTPServer.WebSocketUpgradeRequest(request, httpVersion: context.httpVersion)
                )
                let channel = context.channel
                do {
                    try await sender.acceptWebSocketUpgrade(
                        handshake,
                        reader: reader,
                        configuration: configuration
                    ) { inbound, outbound in
                        try await route(channel, inbound, outbound)
                    }
                    onExit(nil)
                } catch {
                    onExit(error)
                    throw error
                }
            }
        ) { _, connection in
            let stream = try await connection.makeRawHTTP2RequestStream()
            try await stream.executeThenClose { inbound, outbound in
                let headers: HPACKHeaders = [
                    ":method": "CONNECT",
                    ":scheme": "https",
                    ":authority": "localhost",
                    ":path": "/",
                    ":protocol": "websocket",
                    "sec-websocket-version": "13",
                ]
                let advertised = await negotiation.first(where: { _ in true })
                try #require(advertised == true)
                try await outbound.write(.headers(.init(headers: headers, endStream: false)))
                try await body(stream.channel, inbound, outbound)
            }
        }
    }

    /// A frame as a client sends it: masked, here with a key of zero so that the payload is readable in a trace.
    static func clientFrame(opcode: UInt8, _ payload: [UInt8]) -> HTTP2Frame.FramePayload {
        var buffer = ByteBuffer()
        buffer.writeInteger(0x80 | opcode)
        if payload.count <= 125 {
            buffer.writeInteger(0x80 | UInt8(payload.count))
        } else if payload.count <= 0xFFFF {
            buffer.writeInteger(UInt8(0x80 | 126))
            buffer.writeInteger(UInt16(payload.count))
        } else {
            buffer.writeInteger(UInt8(0x80 | 127))
            buffer.writeInteger(UInt64(payload.count))
        }
        buffer.writeInteger(UInt32(0))
        buffer.writeBytes(payload)
        return .data(.init(data: .byteBuffer(buffer), endStream: false))
    }

    /// Reads until the server ends or resets the stream, without answering anything it sends.
    static func readToEnd(
        _ inbound: NIOAsyncChannelInboundStream<HTTP2Frame.FramePayload>
    ) async throws -> (frames: [ServerFrames.Frame], sawEnd: Bool, reset: NIOHTTP2.HTTP2ErrorCode?) {
        var frames = ServerFrames()
        var sawEnd = false
        for try await payload in inbound {
            switch payload {
            case .data(let data):
                frames.append(data)
                sawEnd = sawEnd || data.endStream
            case .rstStream(let code):
                return (frames.all(), sawEnd, code)
            default:
                break
            }
        }
        return (frames.all(), sawEnd, nil)
    }
}

/// The WebSocket frames in the DATA frames a server sent. A server does not mask what it sends.
struct ServerFrames {
    struct Frame: Hashable {
        var opcode: UInt8
        var payload: [UInt8]
    }

    private var bytes: [UInt8] = []

    mutating func append(_ data: HTTP2Frame.FramePayload.Data) {
        if case .byteBuffer(let buffer) = data.data {
            self.bytes.append(contentsOf: buffer.readableBytesView)
        }
    }

    func all() -> [Frame] {
        var frames: [Frame] = []
        var rest = self.bytes[...]
        while rest.count >= 2 {
            let opcode = rest[rest.startIndex] & 0x0F
            var length = Int(rest[rest.startIndex + 1] & 0x7F)
            var header = 2
            if length == 126, rest.count >= 4 {
                length = Int(rest[rest.startIndex + 2]) << 8 | Int(rest[rest.startIndex + 3])
                header = 4
            } else if length == 127, rest.count >= 10 {
                length = rest[(rest.startIndex + 2)..<(rest.startIndex + 10)].reduce(0) { $0 << 8 | Int($1) }
                header = 10
            }
            guard rest.count >= header + length else { break }
            frames.append(Frame(opcode: opcode, payload: Array(rest.dropFirst(header).prefix(length))))
            rest = rest.dropFirst(header + length)
        }
        return frames
    }
}
