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
import NIOHPACK
import NIOHTTP2
import NIOHTTPServer
import NIOHTTPTypes
import Testing

#if HTTP3
import NIOHTTP3
#endif

@Suite
struct WebSocketConnectTests {
    @available(anyAppleOS 27.0, *)
    @Test("Configuration errors identify the local setting before accepting any request")
    func validateSettings() throws {
        typealias Settings = NIOHTTPServer.WebSocketConfiguration
        var settings = Settings(maxMessageSize: 16 << 20)
        try settings.validate()
        settings.maxInboundBufferSize = 1024
        #expect(throws: Settings.InvalidSetting.maxInboundBufferSize) { try settings.validate() }
        settings = Settings(maxOutboundBufferSize: 126)
        #expect(throws: Settings.InvalidSetting.maxOutboundBufferSize) { try settings.validate() }
        settings = Settings()
        settings.pingInterval = .zero
        #expect(throws: Settings.InvalidSetting.pingInterval) { try settings.validate() }
        settings.pingInterval = .seconds(1)
        settings.pongTimeout = .zero
        #expect(throws: Settings.InvalidSetting.pongTimeout) { try settings.validate() }
        settings.pongTimeout = .seconds(1)
        settings.readIdleTimeout = .seconds(-1)
        #expect(throws: Settings.InvalidSetting.readIdleTimeout) { try settings.validate() }
    }

    @available(anyAppleOS 27.0, *)
    @Test("Extended CONNECT negotiates only compatible permessage-deflate offers")
    func deflateOffers() throws {
        var configuration = NIOHTTPServer.WebSocketConfiguration()
        configuration.perMessageDeflate = .init(compress: { bytes, _ in bytes }, decompress: { bytes, _ in bytes })
        let name = "permessage-deflate"
        let accepted = name + "; server_no_context_takeover; client_no_context_takeover"
        let offers: [(String, String?)] = [
            (name, accepted),
            (name + "; client_max_window_bits", accepted),
            (name + "; client_max_window_bits=12", accepted),
            (name + "; server_max_window_bits=8", nil),
            (name + "; server_max_window_bits=09", nil),
            (name + "; server_max_window_bits", nil),
            (name + "; client_max_window_bits=16", nil),
            (name + "; server_no_context_takeover=1", nil),
            (name + "; client_no_context_takeover; client_no_context_takeover", nil),
            ("other; key=\"value\"", nil),
            (name + "; server_max_window_bits=\"\\9\"", accepted + "; server_max_window_bits=9"),
            (name + "; unknown, " + name + "; server_max_window_bits=\"9\"", accepted + "; server_max_window_bits=9"),
        ]
        for (value, expected) in offers {
            var request = HTTPRequest(method: .connect, scheme: "https", authority: "localhost", path: "/echo")
            request.extendedConnectProtocol = "websocket"
            request.headerFields[.secWebSocketVersion] = "13"
            request.headerFields[.secWebSocketExtensions] = value
            let offer = try #require(NIOHTTPServer.WebSocketUpgradeRequest(request, httpVersion: .http2))
            #expect(offer.response().headerFields[.secWebSocketExtensions] == nil)
            let response = offer.response(configuration: configuration)
            #expect(response.headerFields[.secWebSocketExtensions] == expected, "Offer: \(value)")
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("Malformed extension syntax invalidates the whole handshake")
    func malformedExtensions() {
        for field in [
            "other; key=", "other; key=\"\"", "other; key=\"x, permessage-deflate, y\"",
            "other; key=\"bad value\"", "bad name", "other;", "other; =value", "other; key=\"unterminated",
            "other; key=\"bad\\\"", "permessage-deflate, other; key=", "other; key=, permessage-deflate",
        ] {
            var request = HTTPRequest(method: .connect, scheme: "https", authority: "localhost", path: "/")
            request.extendedConnectProtocol = "websocket"
            request.headerFields[.secWebSocketVersion] = "13"
            request.headerFields[.secWebSocketExtensions] = field
            #expect(NIOHTTPServer.WebSocketUpgradeRequest(request, httpVersion: .http2) == nil, "\(field)")
            request.headerFields[values: .secWebSocketExtensions] = ["permessage-deflate", field]
            #expect(NIOHTTPServer.WebSocketUpgradeRequest(request, httpVersion: .http2) == nil, "\(field)")
        }
    }

    @available(anyAppleOS 27.0, *)
    #if HTTP3
    @Test(
        "WebSocket survives the body deadline",
        .timeLimit(.minutes(1)),
        arguments: [NIOHTTPServer.HTTPVersion.http2, .http3]
    )
    #else
    @Test("WebSocket survives the body deadline", .timeLimit(.minutes(1)), arguments: [NIOHTTPServer.HTTPVersion.http2])
    #endif
    func echo(_ version: NIOHTTPServer.HTTPVersion) async throws {
        // The body timer starts at the request head. Allow time to schedule the handshake under load.
        let bodyTimeout = Duration.seconds(2)
        let (hold, release) = AsyncStream.makeStream(of: Void.self)
        let (canEcho, pongSeen) = AsyncStream<Void>.makeStream()
        var (server, client) = try TestHelpers.makeServerAndClientConfiguration(
            for: version,
            clientLogger: Logger(label: "WebSocketConnectTests.client"),
            serverLogger: Logger(label: "WebSocketConnectTests.server")
        ) { configuration in
            configuration.connectionTimeouts.readBody = bodyTimeout
            if version == .http2 {
                configuration.supportedHTTPVersions = [.http2(config: .init(enableConnectProtocol: true))]
            }
            #if HTTP3
            if version == .http3 {
                var h3 = NIOHTTPServerConfiguration.HTTP3.defaults
                h3.connectionSettings.enableConnectProtocol = true
                configuration.supportedHTTPVersions = [.http3(config: h3)]
            }
            #endif
        }

        let negotiation = client.observeExtendedConnect()
        try await TestHelpers.withClientServerRequestChannel(
            clientConfiguration: client,
            server: server,
            serverHandler: HTTPServerClosureRequestHandler { request, context, reader, sender in
                let handshake = try #require(
                    NIOHTTPServer.WebSocketUpgradeRequest(request, httpVersion: context.httpVersion)
                )
                try await sender.acceptWebSocketUpgrade(handshake, reader: reader) { inbound, outbound in
                    let close = try await inbound.forEachMessage { message in
                        for await _ in canEcho {}
                        try await outbound.send(message)
                    }
                    #expect(close.code == .normalClosure)
                    // The peer initiates Close and waits for us to finish the stream before releasing the route.
                    for await _ in hold {}
                }
            }
        ) { _, inbound, outbound in
            defer {
                pongSeen.finish()
                release.finish()
            }
            var responses = inbound.makeAsyncIterator()
            var request = HTTPRequest(method: .connect, scheme: "https", authority: "localhost", path: "/echo")
            request.extendedConnectProtocol = "websocket"
            request.headerFields[.secWebSocketVersion] = "13"
            let advertised = await negotiation.first(where: { _ in true })
            try #require(advertised == true)
            try await outbound.write(.head(request))
            guard case .head(let response) = try await responses.next() else {
                Issue.record("Expected response headers before tunnel data")
                return
            }
            try #require(response.status == .ok)
            #expect(response.headerFields[.connection] == nil)
            #expect(response.headerFields[.upgrade] == nil)
            #expect(response.headerFields[.contentLength] == nil)
            #expect(response.headerFields[.secWebSocketAccept] == nil)

            // Wait a full body timeout *after* acceptance before sending any tunnel data.
            try await Task.sleep(for: bodyTimeout)
            // Hold the echo until the protocol has answered Ping independently of the route.
            let frames: [UInt8] = [0x81, 0x82, 1, 2, 3, 4, 105, 107, 0x89, 0x80, 1, 2, 3, 4]
            try await outbound.write(.body(ByteBuffer(bytes: frames)))
            var echo: [UInt8] = []
            while echo.count < 6 {
                guard case .body(let bytes) = try await responses.next() else {
                    Issue.record("Expected echo before stream end")
                    return
                }
                echo.append(contentsOf: bytes.readableBytesView)
                if echo.count >= 2 { pongSeen.finish() }
            }
            try #require(echo == [0x8a, 0, 0x81, 2, 104, 105])

            // Send a masked Close(1000) but keep our direction open until the server sends END_STREAM or FIN.
            try await outbound.write(.body(ByteBuffer(bytes: [0x88, 0x82, 1, 2, 3, 4, 2, 234])))
            var close: [UInt8] = []
            while close.count < 4 {
                guard case .body(let bytes) = try await responses.next() else {
                    Issue.record("Expected a Close reply before stream end")
                    return
                }
                close.append(contentsOf: bytes.readableBytesView)
            }
            try #require(close == [0x88, 2, 3, 232])
            let end = try await responses.next()
            #expect(end == .end(nil))
            try await outbound.write(.end(nil))
        }
    }
}

extension WebSocketConnectTests {
    @available(anyAppleOS 27.0, *)
    @Test(
        "One payload may exceed the pending budget and headers do not reduce the message limit",
        .timeLimit(.minutes(1))
    )
    func outboundBufferSize() async throws {
        var (server, client) = try TestHelpers.makeServerAndClientConfiguration(
            for: .http2,
            clientLogger: Logger(label: "WebSocketConnectTests.client"),
            serverLogger: Logger(label: "WebSocketConnectTests.server")
        ) { configuration in
            configuration.supportedHTTPVersions = [.http2(config: .init(enableConnectProtocol: true))]
        }
        let negotiation = client.observeExtendedConnect()
        try await TestHelpers.withClientServerRequestChannel(
            clientConfiguration: client,
            server: server,
            serverHandler: HTTPServerClosureRequestHandler { request, context, reader, sender in
                let handshake = try #require(
                    NIOHTTPServer.WebSocketUpgradeRequest(request, httpVersion: context.httpVersion)
                )
                try await sender.acceptWebSocketUpgrade(
                    handshake,
                    reader: reader,
                    configuration: .init(maxOutboundMessageSize: 126, maxOutboundBufferSize: 127)
                ) { inbound, outbound in
                    // The 126-byte message fits exactly. Its 130-byte frame exceeds the queue budget.
                    await #expect(throws: NIOHTTPServer.WebSocketError.messageTooBig) {
                        try await outbound.send(String(repeating: "x", count: 127))
                    }
                    await #expect(throws: NIOHTTPServer.WebSocketError.messageTooBig) {
                        try await outbound.send(repeatElement(UInt8(42), count: 127))
                    }
                    try await outbound.send(repeatElement(UInt8(42), count: 126))
                    _ = try await inbound.forEachMessage { _ in }
                }
            }
        ) { _, inbound, outbound in
            var responses = inbound.makeAsyncIterator()
            var request = HTTPRequest(method: .connect, scheme: "https", authority: "localhost", path: "/echo")
            request.extendedConnectProtocol = "websocket"
            request.headerFields[.secWebSocketVersion] = "13"
            let advertised = await negotiation.first(where: { _ in true })
            try #require(advertised == true)
            try await outbound.write(.head(request))
            let head = try await responses.next()
            try #require(head == .head(.init(status: .ok)))
            var frame: [UInt8] = []
            while frame.count < 130, case .body(let bytes) = try await responses.next() {
                frame.append(contentsOf: bytes.readableBytesView)
            }
            #expect(frame == [0x82, 126, 0, 126] + [UInt8](repeating: 42, count: 126))
            try await outbound.write(.body(ByteBuffer(bytes: [0x88, 0x82, 1, 2, 3, 4, 2, 234])))
            try await outbound.write(.end(nil))
            while try await responses.next() != nil {}
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("HTTP/2 peer waits for server END_STREAM before sending its own", .timeLimit(.minutes(1)))
    func delayedFinish() async throws {
        var (server, client) = try TestHelpers.makeServerAndClientConfiguration(
            for: .http2,
            clientLogger: Logger(label: "WebSocketConnectTests.client"),
            serverLogger: Logger(label: "WebSocketConnectTests.server")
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
                try await sender.acceptWebSocketUpgrade(handshake, reader: reader) { inbound, _ in
                    _ = try await inbound.forEachMessage { _ in }
                }
            }
        ) { _, connection in
            let stream = try await connection.makeRawHTTP2RequestStream()
            try await stream.executeThenClose { inbound, outbound in
                let headers: HPACKHeaders = [
                    ":method": "CONNECT",
                    ":scheme": "https",
                    ":authority": "localhost",
                    ":path": "/echo",
                    ":protocol": "websocket",
                    "sec-websocket-version": "13",
                ]
                let advertised = await negotiation.first(where: { _ in true })
                try #require(advertised == true)
                try await outbound.write(.headers(.init(headers: headers, endStream: false)))
                var receivedClose: [UInt8] = []
                var sawEnd = false
                var finishFailed = false
                for try await payload in inbound {
                    switch payload {
                    case .headers(let head):
                        try #require(head.headers.first(name: ":status") == "200")
                        let close = ByteBuffer(bytes: [0x88, 0x82, 1, 2, 3, 4, 2, 234])
                        try await outbound.write(.data(.init(data: .byteBuffer(close), endStream: false)))
                    case .data(let data):
                        if case .byteBuffer(let buffer) = data.data {
                            receivedClose.append(contentsOf: buffer.readableBytesView)
                        }
                        if data.endStream {
                            sawEnd = true
                            #expect(receivedClose == [0x88, 2, 3, 232])
                            // Let a premature reset become visible even on a fast loopback connection.
                            try await Task.sleep(for: .milliseconds(150))
                            do {
                                try await outbound.write(.data(.init(data: .byteBuffer(ByteBuffer()), endStream: true)))
                            } catch {
                                // Continue to inspect any queued RST_STREAM before reporting a generic I/O error.
                                finishFailed = true
                            }
                        }
                    case .rstStream(let code):
                        Issue.record(
                            "Unexpected RST_STREAM after WebSocket Close (END_STREAM seen = \(sawEnd)), code \(code)"
                        )
                        return
                    default:
                        break
                    }
                }
                #expect(!finishFailed)
                #expect(sawEnd)
            }
        }
    }
}

@available(anyAppleOS 27.0, *)
extension TestClientConnection.Configuration {
    mutating func observeExtendedConnect() -> AsyncStream<Bool> {
        let (values, result) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingOldest(1))
        let isHTTP2 = self.httpVersion == .http2
        let previous = self.additionalConnectionChannelInitializer
        self.additionalConnectionChannelInitializer = { channel in
            try previous?(channel)
            try channel.pipeline.syncOperations.addHandler(ConnectSettingsObserver(isHTTP2: isHTTP2, result: result))
        }
        return values
    }
}

/// Wait for the peer to advertise Extended CONNECT before issuing a WebSocket request.
@available(anyAppleOS 27.0, *)
private final class ConnectSettingsObserver: ChannelInboundHandler {
    typealias InboundIn = HTTP2Frame

    private let isHTTP2: Bool
    private let result: AsyncStream<Bool>.Continuation

    init(isHTTP2: Bool, result: AsyncStream<Bool>.Continuation) {
        self.isHTTP2 = isHTTP2
        self.result = result
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if self.isHTTP2, case .settings(.settings(let settings)) = self.unwrapInboundIn(data).payload {
            self.result.yield(settings.contains { $0.parameter == .enableConnectProtocol && $0.value == 1 })
            self.result.finish()
        }
        context.fireChannelRead(data)
    }

    #if HTTP3
    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let settings = event as? ReceivedSettings {
            self.result.yield(settings.extendedConnectSupported)
            self.result.finish()
        }
        context.fireUserInboundEventTriggered(event)
    }
    #endif

    func channelInactive(context: ChannelHandlerContext) {
        self.result.finish()
        context.fireChannelInactive()
    }
}
