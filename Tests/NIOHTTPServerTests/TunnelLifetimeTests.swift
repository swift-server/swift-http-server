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
import NIOCore
import NIOHPACK
import NIOHTTP2
import NIOHTTPTypes
import NIOPosix
import ServiceLifecycleTestKit
import Synchronization
import Testing

@testable import NIOHTTPServer

@Suite
struct TunnelLifetimeTests {
    @available(anyAppleOS 27.0, *)
    #if HTTP3
    @Test(
        "finish sends EOF while the reader can still receive data",
        .timeLimit(.minutes(1)),
        arguments: [NIOHTTPServer.HTTPVersion.http2, .http3]
    )
    #else
    @Test(
        "finish sends EOF while the reader can still receive data",
        .timeLimit(.minutes(1)),
        arguments: [NIOHTTPServer.HTTPVersion.http2]
    )
    #endif
    func independentDirections(_ version: NIOHTTPServer.HTTPVersion) async throws {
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
                    var input = input
                    var final = UniqueArray<UInt8>()
                    final.append(42)
                    try await output.finish(buffer: &final, finalElement: ())
                    var tail: [UInt8] = []
                    var eof = false
                    while !eof {
                        try await input.read { bytes, end in
                            for i in bytes.indices { tail.append(bytes[i]) }
                            eof = end != nil
                        }
                    }
                    let error = try await #require(throws: EitherError<any Error, Never>.self) {
                        try await input.read { _, _ in }
                    }
                    #expect(throws: RequestBodyReadError.readAfterRequestEnd) { try error.unwrap() }
                    sent.yield(tail)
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
                    teardownTimeout: .milliseconds(250)
                ) { input, output in
                    if mode == .explicitMissingFIN {
                        try await output.finishExchange()
                        Issue.record("Teardown returned successfully without a peer FIN")
                    }
                    if mode == .cancelledRead {
                        // Only cancelling the task that is reading interrupts the read, so the reader moves to a
                        // child task. The deadline throwing is what cancels it, and what tears the tunnel down.
                        let input = Mutex<NIOHTTPServer.UpgradedReader?>(input)
                        try await withThrowingTaskGroup(of: Void.self) { group in
                            group.addTask {
                                guard var input = input.withLock({ $0.take() }) else { return }
                                try await input.read { _, _ in }
                            }
                            group.addTask {
                                try await Task.sleep(for: .milliseconds(100))
                                throw TestError.intentional
                            }
                            try await group.next()
                        }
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
        arguments: [true, false]
    )
    func http1HalfClose(serverFirst: Bool) async throws {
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
                let head = HTTPResponse(
                    status: .switchingProtocols,
                    headerFields: [.upgrade: "test", .connection: "Upgrade"]
                )
                try await sender.switchProtocols(head, reader: reader) { input, output in
                    var input = input
                    var final = UniqueArray<UInt8>()
                    final.append(42)
                    if !serverFirst {
                        try await input.read { _, end in #expect(end != nil) }
                        try await output.finish(buffer: &final, finalElement: ())
                        return
                    }
                    try await output.finish(buffer: &final, finalElement: ())
                    try await input.read { bytes, _ in
                        var result: [UInt8] = []
                        for i in bytes.indices { result.append(bytes[i]) }
                        sent.yield(result)
                    }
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
                    try await sender.switchProtocols(.init(status: .ok), reader: reader) { input, _ in
                        var input = input
                        try await input.read { _, end in
                            if end != nil { Issue.record("Delivered CONNECT trailers as EOF") }
                        }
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
                try await sender.switchProtocols(.init(status: .ok), reader: reader) { input, _ in
                    let input = Mutex<NIOHTTPServer.UpgradedReader?>(input)
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask {
                            guard var input = input.withLock({ $0.take() }) else { return }
                            try await input.read { _, _ in }
                        }
                        group.addTask {
                            try await Task.sleep(for: .milliseconds(150))
                            throw TestError.intentional
                        }
                        try await group.next()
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
                    try await sender.switchProtocols(head, reader: reader) { input, _ in
                        var input = input
                        try await input.read { _, _ in }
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
                try await sender.switchProtocols(.init(status: .ok), reader: reader) { _, output in
                    let output = Mutex<NIOHTTPServer.UpgradedWriter?>(output)
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask {
                            guard var output = output.withLock({ $0.take() }) else { return }
                            var count = 0
                            defer { sent.yield(count) }
                            let block = [UInt8](repeating: 42, count: 32768)
                            for _ in 0..<256 {
                                var data = UniqueArray<UInt8>(copying: block)
                                try await output.write(buffer: &data)
                                count += 1
                                try await channel.eventLoop.submit {}.get()
                            }
                        }
                        group.addTask {
                            // Let the event loop drain the enqueued writes and apply flow control.
                            for _ in 0..<200 where channel.isWritable {
                                try await Task.sleep(for: .milliseconds(5))
                            }
                            try await Task.sleep(for: .milliseconds(100))
                            #expect(!channel.isWritable)
                            throw TestError.intentional
                        }
                        try await group.next()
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
