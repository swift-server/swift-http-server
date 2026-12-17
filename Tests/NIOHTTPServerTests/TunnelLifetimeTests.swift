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
import HTTPTypes
import Logging
import NIOConcurrencyHelpers
import NIOCore
import NIOHPACK
import NIOHTTP2
import NIOHTTPTypes
import NIOPosix
import ServiceLifecycleTestKit
import Testing

@testable import NIOHTTPServer

#if HTTP3
import NIOQUICHelpers
#endif

@Suite
struct TunnelLifetimeTests {
    enum WriteMode: CaseIterable, Sendable {
        case sequential, concurrent, generic, delegated
    }

    @available(anyAppleOS 27.0, *)
    private static func sendFinalByte<W: CallerAsyncWriter & ~Copyable & ~Escapable>(
        _ writer: consuming W
    ) async throws where W.WriteElement == UInt8, W.FinalElement == Void {
        var bytes = UniqueArray<UInt8>()
        bytes.append(42)
        try await writer.finish(buffer: &bytes, finalElement: ())
    }

    @available(anyAppleOS 27.0, *)
    #if HTTP3
    @Test(
        "Sequential, concurrent and delegated writers half-close independently of input",
        .timeLimit(.minutes(1)),
        arguments: [NIOHTTPServer.HTTPVersion.http2, .http3],
        WriteMode.allCases
    )
    #else
    @Test(
        "Sequential, concurrent and delegated writers half-close independently of input",
        .timeLimit(.minutes(1)),
        arguments: [NIOHTTPServer.HTTPVersion.http2],
        WriteMode.allCases
    )
    #endif
    func independentDirections(_ version: NIOHTTPServer.HTTPVersion, mode: WriteMode) async throws {
        let (server, client) = try TestHelpers.makeServerAndClientConfiguration(
            for: version,
            clientLogger: Logger(label: "client"),
            serverLogger: Logger(label: "server")
        )
        let (values, sent) = AsyncStream.makeStream(of: [UInt8].self)
        let (completed, completion) = AsyncStream.makeStream(of: Bool.self)
        try await TestHelpers.withClientServerRequestChannel(
            clientConfiguration: client,
            server: server,
            serverHandler: HTTPServerClosureRequestHandler { _, _, reader, sender in
                defer {
                    sent.finish()
                    completion.finish()
                }
                try await sender.switchProtocols(
                    .init(status: .ok),
                    reader: reader,
                    teardownTimeout: .milliseconds(150)
                ) { input, output in
                    if mode == .concurrent {
                        return try await output.withConcurrentIO(
                            reader: input,
                            read: { input in
                                var input = input
                                var bytes = UniqueArray<UInt8>()
                                var tail: [UInt8] = []
                                while let next = try await input.read(into: &bytes) {
                                    for i in bytes.indices { tail.append(bytes[i]) }
                                    input = next
                                }
                                sent.yield(tail)
                            },
                            write: { writer in
                                var bytes = UniqueArray<UInt8>()
                                bytes.append(42)
                                try await writer.write(buffer: &bytes)
                            }
                        ) { _ in }
                    }
                    var input = input
                    let finished: NIOHTTPServer.UpgradeCompletion<Void>
                    if mode == .generic {
                        finished = try await output.finish { writer in
                            try await Self.sendFinalByte(writer)
                        }
                    } else if mode == .delegated {
                        finished = try await output.finish { writer in
                            var writer = writer
                            var bytes = UniqueArray<UInt8>()
                            bytes.append(42)
                            try await writer.write(buffer: &bytes)
                        }
                    } else {
                        var final = UniqueArray<UInt8>()
                        final.append(42)
                        finished = try await output.finish(buffer: &final)
                    }
                    var bytes = UniqueArray<UInt8>()
                    var tail: [UInt8] = []
                    while let next = try await input.read(into: &bytes) {
                        for i in bytes.indices { tail.append(bytes[i]) }
                        input = next
                    }
                    sent.yield(tail)
                    return finished
                }
                completion.yield(true)
            }
        ) { _, inbound, outbound in
            let request = HTTPRequest(method: .connect, scheme: nil, authority: "localhost:443", path: nil)
            try await outbound.write(.head(request))
            var response = inbound.makeAsyncIterator()
            let head = try await response.next()
            try #require(head == .head(.init(status: .ok)))
            let body = try await response.next()
            try #require(body == .body(ByteBuffer(bytes: [42])))
            let end = try await response.next()
            try #require(end == .end(nil))
            // A half-close must not start the exchange teardown clock.
            try await Task.sleep(for: .milliseconds(300))
            try await outbound.write(.body(ByteBuffer(bytes: [73])))
            try await outbound.write(.end(nil))
            let delivered = await values.first(where: { _ in true })
            #expect(delivered == [73])
            let success = await completed.first(where: { _ in true })
            #expect(success == true, "Clean FINs should return the result to the server handler")
        }
    }

    @available(anyAppleOS 27.0, *)
    enum Termination: Sendable { case cancelledRead, missingFIN, explicitMissingFIN }

    @available(anyAppleOS 27.0, *)
    @Test(
        "An HTTP/2 tunnel torn down by a throw or a missing FIN leaves the connection usable",
        .timeLimit(.minutes(1)),
        arguments: [Termination.cancelledRead, .missingFIN, .explicitMissingFIN]
    )
    func interruptTunnel(mode: Termination) async throws {
        let (server, client) = try TestHelpers.makeServerAndClientConfiguration(
            for: .http2,
            clientLogger: Logger(label: "client"),
            serverLogger: Logger(label: "server")
        )
        try await TestHelpers.withClientServerConnection(
            clientConfiguration: client,
            server: server,
            serverHandler: HTTPServerClosureRequestHandler { request, _, reader, sender in
                guard request.method == .connect else {
                    return try await sender.sendAndFinish(.init(status: .ok))
                }
                try await sender.switchProtocols(
                    .init(status: .ok),
                    reader: reader,
                    // Let END_STREAM reach the peer before the missing-FIN deadline resets the stream.
                    teardownTimeout: .seconds(1)
                ) { input, output in
                    if mode == .explicitMissingFIN {
                        let finished = try await output.finishExchange(reader: input)
                        Issue.record("Teardown returned successfully without a peer FIN")
                        return finished
                    } else if mode == .cancelledRead {
                        // Only cancelling the task that is reading interrupts the read, so the reader moves to a
                        // child task. The deadline throwing is what cancels it, and what tears the tunnel down.
                        return try await output.withConcurrentIO(
                            reader: input,
                            read: { input in
                                var buffer = UniqueArray<UInt8>()
                                _ = try await input.read(into: &buffer)
                            },
                            write: { _ in try await Task.sleep(for: .seconds(30)) }
                        ) { group in
                            group.addTask {
                                try await Task.sleep(for: .milliseconds(100))
                                throw TestError.intentional
                            }
                        }
                    } else {
                        return try await output.finish()
                    }
                }
            }
        ) { _, connection in
            let tunnel = try await connection.makeRawHTTP2RequestStream()
            try await tunnel.executeThenClose { inbound, outbound in
                let headers: HPACKHeaders = [":method": "CONNECT", ":authority": "localhost:443"]
                try await outbound.write(.headers(.init(headers: headers, endStream: false)))
                let start = ContinuousClock.now
                var sawEnd = false
                var reset: NIOHTTP2.HTTP2ErrorCode?
                for try await payload in inbound {
                    switch payload {
                    case .data(let data): sawEnd = sawEnd || data.endStream
                    case .rstStream(let code): reset = code
                    default: break
                    }
                    if reset != nil { break }
                }
                #expect(sawEnd == (mode != .cancelledRead))
                #expect(start.duration(to: .now) < .seconds(3))
                #expect(reset == .cancel)
            }
            let sibling = try await connection.makeRequestChannel(expectedHTTPVersion: .http2)
            try await sibling.executeThenClose { inbound, outbound in
                try await outbound.write(.testHead(method: .get, for: .http2))
                try await outbound.write(.end(nil))
                try await TestHelpers.validateResponse(inbound, expectedHead: [.init(status: .ok)], expectedBody: [])
            }
        }
    }
}

extension TunnelLifetimeTests {
    @available(anyAppleOS 27.0, *)
    @Test(
        "HTTP/1.1 sends 100, drains the request, then half-closes the tunnel",
        .timeLimit(.minutes(1)),
        arguments: [true, false],
        [true, false]
    )
    func http1HalfClose(serverFirst: Bool, handlerReadsBody: Bool) async throws {
        let (server, _) = try TestHelpers.makeServerAndClientConfiguration(
            for: .plaintextHTTP1_1,
            clientLogger: Logger(label: "client"),
            serverLogger: Logger(label: "server")
        )
        let (values, sent) = AsyncStream.makeStream(of: [UInt8].self)
        try await TestHelpers.withServer(
            server: server,
            serverHandler: HTTPServerClosureRequestHandler { _, _, reader, sender in
                defer { sent.finish() }
                var reader = reader
                var sender = sender
                if handlerReadsBody {
                    // The switch must recover the iterator the reader released at the end of the request.
                    try await sender.sendInformational(.init(status: .continue))
                    var ended = false
                    while !ended {
                        try await reader.read { _, end in ended = end != nil }
                    }
                }
                let head = HTTPResponse(
                    status: .switchingProtocols,
                    headerFields: [.upgrade: "test", .connection: "Upgrade"]
                )
                try await sender.switchProtocols(head, reader: reader) { input, output in
                    var bytes = UniqueArray<UInt8>()
                    var final = UniqueArray<UInt8>()
                    final.append(42)
                    if !serverFirst {
                        if let _ = try await input.read(into: &bytes) { Issue.record("Expected client EOF") }
                        return try await output.finish(buffer: &final)
                    }
                    let finished = try await output.finish(buffer: &final)
                    _ = try await input.read(into: &bytes)
                    var result: [UInt8] = []
                    for i in bytes.indices { result.append(bytes[i]) }
                    sent.yield(result)
                    return finished
                }
                if !serverFirst {
                    try Task.checkCancellation()
                    sent.yield([])
                }
            }
        ) { (address: NIOHTTPServer.SocketAddress) in
            let port = try #require(address.port)
            let client = try await ClientBootstrap(group: .singletonMultiThreadedEventLoopGroup)
                .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                .connect(host: "127.0.0.1", port: port) { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                    }
                }
            try await client.executeThenClose { inbound, outbound in
                let request =
                    "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: test\r\n"
                    + "Content-Length: 1\r\nExpect: 100-continue\r\n\r\n"
                try await outbound.write(ByteBuffer(string: request))
                var iterator = inbound.makeAsyncIterator()
                var interim = ""
                while !interim.hasSuffix("\r\n\r\n"), let part = try await iterator.next() {
                    interim += String(buffer: part)
                }
                try #require(interim.hasPrefix("HTTP/1.1 100 "))
                try await outbound.write(ByteBuffer(string: "q"))
                var result = ""
                while !result.contains("\r\n\r\n"), let part = try await iterator.next() {
                    result += String(buffer: part)
                }
                if !serverFirst { try await client.channel.close(mode: .output) }
                while let part = try await iterator.next() { result += String(buffer: part) }
                try #require(result.hasPrefix("HTTP/1.1 101 "))
                try #require(result.hasSuffix("\r\n\r\n*"))
                if !serverFirst {
                    let completed = await values.first(where: { _ in true })
                    #expect(completed == [], "A completed HTTP/1.1 tunnel should return to its handler")
                    return
                }
                try await outbound.write(ByteBuffer(bytes: [73]))
                let delivered = await values.first(where: { _ in true })
                #expect(delivered == [73])
            }
        }
    }

    #if HTTP3
    private final class OutputClosedObserver: ChannelInboundHandler {
        typealias InboundIn = NIOAny
        let signal: AsyncStream<Void>.Continuation

        init(_ signal: AsyncStream<Void>.Continuation) {
            self.signal = signal
        }

        func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
            if case ChannelEvent.outputClosed = event { self.signal.yield(()) }
            context.fireUserInboundEventTriggered(event)
        }

        func channelInactive(context: ChannelHandlerContext) {
            self.signal.finish()
            context.fireChannelInactive()
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("An HTTP/3 CONNECT peer can still send after STOP_SENDING ends the server's output", .timeLimit(.minutes(1)))
    func http3StopSending() async throws {
        let (server, client) = try TestHelpers.makeServerAndClientConfiguration(
            for: .http3,
            clientLogger: Logger(label: "client"),
            serverLogger: Logger(label: "server")
        )
        let (stopped, stop) = AsyncStream.makeStream(of: Void.self)
        enum Stage: Sendable, Equatable {
            case finished
            case received(UInt8)
            case readToEOF
        }
        let (events, event) = AsyncStream.makeStream(of: Stage.self)
        try await TestHelpers.withClientServerConnection(
            clientConfiguration: client,
            server: server,
            serverHandler: HTTPServerClosureRequestHandler { _, context, reader, sender in
                defer { event.finish() }
                let channel = context.channel
                try await channel.eventLoop.submit {
                    try channel.pipeline.syncOperations.addHandler(OutputClosedObserver(stop))
                }.get()
                try await sender.switchProtocols(.init(status: .ok), reader: reader) { input, output in
                    let closed: Void? = await stopped.first(where: { _ in true })
                    try #require(closed != nil)
                    var output = output
                    var rejected = UniqueArray<UInt8>()
                    rejected.append(1)
                    do {
                        try await output.write(buffer: &rejected)
                        Issue.record("Data write succeeded after STOP_SENDING")
                    } catch {
                        #expect(error as? ChannelError == .ioOnClosedChannel)
                    }
                    let completion = try await output.finish()
                    event.yield(.finished)
                    var bytes = UniqueArray<UInt8>()
                    var reader = input
                    while let next = try await reader.read(into: &bytes) {
                        for i in bytes.indices { event.yield(.received(bytes[i])) }
                        reader = next
                    }
                    return completion
                }
                event.yield(.readToEOF)
            }
        ) { _, connection in
            let stream = try await connection.makeRequestChannel(expectedHTTPVersion: .http3)
            try await stream.executeThenClose { inbound, outbound in
                try await outbound.write(
                    .head(.init(method: .connect, scheme: nil, authority: "localhost:443", path: nil))
                )
                var response = inbound.makeAsyncIterator()
                let head = try await response.next()
                try #require(head == .head(.init(status: .ok)))
                let code = try #require(QUICApplicationErrorCode(HTTP3ErrorCode.noError.rawValue))
                try await stream.channel.eventLoop.submit {
                    stream.channel.pipeline.syncOperations.triggerUserOutboundEvent(
                        QUICStopSendingEvent(code: code),
                        promise: nil
                    )
                }.get()
                var results = events.makeAsyncIterator()
                let finished = await results.next()
                try #require(finished == .finished)
                try await outbound.write(.body(ByteBuffer(bytes: [42])))
                // Prove input is still live before ending it. With a reset in the other direction,
                // SwiftNetwork can report ECONNRESET before delivering data sent together with FIN.
                let received = await results.next()
                try #require(received == .received(42))
                try await outbound.write(.end(nil))
                let outcome = await results.next()
                #expect(outcome == .readToEOF)
            }
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("Trailing HEADERS on an established HTTP/3 CONNECT close the connection", .timeLimit(.minutes(1)))
    func http3Trailers() async throws {
        let (server, client) = try TestHelpers.makeServerAndClientConfiguration(
            for: .http3,
            clientLogger: Logger(label: "client"),
            serverLogger: Logger(label: "server")
        )
        let (outcomes, outcome) = AsyncStream.makeStream(of: Bool.self)
        try await TestHelpers.withClientServerConnection(
            clientConfiguration: client,
            server: server,
            serverHandler: HTTPServerClosureRequestHandler { _, _, reader, sender in
                do {
                    try await sender.switchProtocols(.init(status: .ok), reader: reader) { input, output in
                        var bytes = UniqueArray<UInt8>()
                        if case nil = try await input.read(into: &bytes) {
                            Issue.record("Delivered CONNECT trailers as EOF")
                        }
                        return try await output.finish()
                    }
                    outcome.yield(true)
                } catch {
                    outcome.yield(false)
                    throw error
                }
            }
        ) { _, connection in
            let stream = try await connection.makeRequestChannel(expectedHTTPVersion: .http3)
            try await stream.executeThenClose { inbound, outbound in
                try await outbound.write(
                    .head(.init(method: .connect, scheme: nil, authority: "localhost:443", path: nil))
                )
                var response = inbound.makeAsyncIterator()
                let head = try await response.next()
                try #require(head == .head(.init(status: .ok)))
                try await outbound.write(.end([.contentType: "text/plain"]))
                let success = await outcomes.first(where: { _ in true })
                #expect(success == false)
                let parent = try #require(stream.channel.parent)
                try await parent.closeFuture.get()
            }
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("Cancelling a blocked HTTP/3 read and throwing leaves the connection usable", .timeLimit(.minutes(1)))
    func interruptHTTP3() async throws {
        let (server, client) = try TestHelpers.makeServerAndClientConfiguration(
            for: .http3,
            clientLogger: Logger(label: "client"),
            serverLogger: Logger(label: "server")
        )
        let (signals, signal) = AsyncStream.makeStream(of: Bool.self)
        try await TestHelpers.withClientServerConnection(
            clientConfiguration: client,
            server: server,
            serverHandler: HTTPServerClosureRequestHandler { request, _, reader, sender in
                guard request.method == .connect else {
                    return try await sender.sendAndFinish(.init(status: .ok))
                }
                defer { signal.yield(true) }
                try await sender.switchProtocols(.init(status: .ok), reader: reader) { input, output in
                    try await output.withConcurrentIO(
                        reader: input,
                        read: { input in
                            var buffer = UniqueArray<UInt8>()
                            _ = try await input.read(into: &buffer)
                        },
                        write: { _ in try await Task.sleep(for: .seconds(30)) }
                    ) { group in
                        group.addTask {
                            try await Task.sleep(for: .milliseconds(150))
                            throw TestError.intentional
                        }
                    }
                }
            }
        ) { _, connection in
            let stream = try await connection.makeRequestChannel(expectedHTTPVersion: .http3)
            try await stream.executeThenClose { inbound, outbound in
                let request = HTTPRequest(method: .connect, scheme: nil, authority: "localhost:443", path: nil)
                try await outbound.write(.head(request))
                var response = inbound.makeAsyncIterator()
                let head = try await response.next()
                try #require(head == .head(.init(status: .ok)))
                do {
                    let next = try await response.next()
                    #expect(next == nil)
                } catch {
                    // The request stream reset can also surface as an error from the async reader.
                }
                let cancelled = await signals.first(where: { _ in true })
                #expect(cancelled == true)
            }
            let sibling = try await connection.makeRequestChannel(expectedHTTPVersion: .http3)
            try await sibling.executeThenClose { inbound, outbound in
                try await outbound.write(.testHead(method: .get, for: .http3))
                try await outbound.write(.end(nil))
                try await TestHelpers.validateResponse(inbound, expectedHead: [.init(status: .ok)], expectedBody: [])
            }
        }
    }
    #endif
}

extension TunnelLifetimeTests {
    @available(anyAppleOS 27.0, *)
    @Test("Server shutdown bounds a blocked HTTP/1.1 tunnel read", .timeLimit(.minutes(1)))
    func gracefulShutdownDeadline() async throws {
        let (server, _) = try TestHelpers.makeServerAndClientConfiguration(
            for: .plaintextHTTP1_1,
            clientLogger: Logger(label: "client"),
            serverLogger: Logger(label: "server")
        ) { configuration in
            configuration.gracefulShutdown.maximumGracefulShutdownDuration = .milliseconds(200)
        }
        try await testGracefulShutdown { trigger in
            try await TestHelpers.withServer(
                server: server,
                serverHandler: HTTPServerClosureRequestHandler { _, _, reader, sender in
                    let head = HTTPResponse(
                        status: .switchingProtocols,
                        headerFields: [.upgrade: "test", .connection: "Upgrade"]
                    )
                    try await sender.switchProtocols(head, reader: reader) { input, output in
                        var buffer = UniqueArray<UInt8>()
                        _ = try await input.read(into: &buffer)
                        return try await output.finish()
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
                    let request = "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: test\r\n\r\n"
                    try await outbound.write(ByteBuffer(string: request))
                    var iterator = inbound.makeAsyncIterator()
                    var head = ""
                    while !head.hasSuffix("\r\n\r\n"), let part = try await iterator.next() {
                        head += String(buffer: part)
                    }
                    try #require(head.hasPrefix("HTTP/1.1 101 "))
                    let elapsed = try await ContinuousClock().measure {
                        trigger.triggerGracefulShutdown()
                        while let _ = try await iterator.next() {}
                    }
                    #expect(elapsed > .milliseconds(100))
                    #expect(elapsed < .seconds(3))
                }
            }
        }
    }
}

extension TunnelLifetimeTests {
    @available(anyAppleOS 27.0, *)
    @Test("Cancelling a flow-controlled HTTP/2 write wakes it", .timeLimit(.minutes(1)))
    func blockedWrite() async throws {
        let (server, client) = try TestHelpers.makeServerAndClientConfiguration(
            for: .http2,
            clientLogger: Logger(label: "client"),
            serverLogger: Logger(label: "server")
        )
        let (counts, sent) = AsyncStream.makeStream(of: Int.self)
        try await TestHelpers.withClientServerConnection(
            clientConfiguration: client,
            server: server,
            serverHandler: HTTPServerClosureRequestHandler { _, context, reader, sender in
                let channel = context.channel
                let written = NIOLockedValueBox(0)
                try await sender.switchProtocols(.init(status: .ok), reader: reader) { input, output in
                    try await output.withConcurrentIO(
                        reader: input,
                        read: { _ in },
                        write: { output in
                            defer { sent.yield(written.withLockedValue { $0 }) }
                            let block = [UInt8](repeating: 42, count: 32768)
                            for _ in 0..<256 {
                                var data = UniqueArray<UInt8>(copying: block)
                                try await output.write(buffer: &data)
                                written.withLockedValue { $0 += 1 }
                                try await channel.eventLoop.submit {}.get()
                            }
                        }
                    ) { group in
                        group.addTask {
                            // Writability can change briefly while the client fills its own buffers.
                            _ = try await TestHelpers.waitUntilHeldBack(channel) { written.withLockedValue { $0 } }
                            throw TestError.intentional
                        }
                    }
                }
            }
        ) { _, connection in
            let stream = try await connection.makeRawHTTP2RequestStream()
            try await stream.executeThenClose { _, outbound in
                let headers: HPACKHeaders = [":method": "CONNECT", ":authority": "localhost:443"]
                try await outbound.write(.headers(.init(headers: headers, endStream: false)))
                // Hold back all client reads until the server writer has unblocked.
                let result = await counts.first(where: { _ in true })
                let count = try #require(result)
                #expect(count > 0 && count < 256)
            }
        }
    }
}
