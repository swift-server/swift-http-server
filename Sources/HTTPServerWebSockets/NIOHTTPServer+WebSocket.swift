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

import HTTPAPIs
public import NIOHTTPServer

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer {
    /// The messages a WebSocket peer sends.
    ///
    /// Iteration ends when the peer closes the WebSocket, and throws if the peer breaks the protocol or goes away
    /// without closing. Only one iterator can consume them.
    ///
    /// By default, each call to `next()` requests one message. Keep iterating after each reply so the reader
    /// can process Ping and Close. Starting a local Close also releases a reader waiting for demand.
    /// Enable ``NIOHTTPServer/WebSocketConfiguration/readAhead`` to process frames between reads.
    public struct WebSocketInbound: AsyncSequence, Sendable {
        public typealias Element = WebSocketMessage

        let connection: WebSocketConnection

        public struct AsyncIterator: AsyncIteratorProtocol {
            let connection: WebSocketConnection

            let ownsReader: Bool

            public mutating func next() async throws -> WebSocketMessage? {
                guard self.ownsReader else { throw WebSocketError.concurrentRead }
                return try await self.connection.nextMessage()
            }
        }

        public func makeAsyncIterator() -> AsyncIterator {
            AsyncIterator(connection: self.connection, ownsReader: self.connection.claimReader())
        }

        /// What the peer said when it closed the WebSocket, or `nil` if it has not closed it.
        public var closeFrame: WebSocketCloseFrame? {
            self.connection.peerClose
        }
    }

    /// Sends messages to a WebSocket peer.
    ///
    /// Concurrent sends are serialized in enqueue order. Success means the underlying async writer
    /// accepted the frame. Up to 32 frames can be queued within the configured byte limit
    /// (4 MiB by default), with room reserved for Close.
    public struct WebSocketOutbound: Sendable {
        let connection: WebSocketConnection

        /// Sends a text message.
        public func send(text: String) async throws {
            try await self.connection.send(text: text)
        }

        /// Sends a binary message.
        public func send(binary: some Collection<UInt8>) async throws {
            try await self.connection.send(binary: binary)
        }

        /// Sends a message.
        public func send(_ message: WebSocketMessage) async throws {
            switch message {
            case .text(let text): try await self.connection.send(text: text)
            case .binary(let bytes): try await self.connection.send(binary: bytes)
            }
        }

        /// Sends a Ping, which the peer answers with a Pong.
        ///
        /// - Parameter payload: Up to 125 bytes for the peer to echo back.
        public func ping(_ payload: some Collection<UInt8> = [UInt8]()) async throws {
            try await self.connection.sendPing(payload)
        }

        /// Starts closing the WebSocket by sending a Close frame.
        ///
        /// No further application data can be sent. The peer answers with a Close frame of its own, which is what ends
        /// iteration of the inbound messages. Closing a WebSocket that is already closing does nothing.
        ///
        /// A handler does not have to call this: returning from it closes the WebSocket with `1000`.
        public func close(code: WebSocketCloseCode = .normalClosure, reason: String = "") async throws {
            do {
                try await self.connection.sendClose(code: code, reason: reason)
            } catch let error as WebSocketError where error == .closed {
                // Already closing, which is what was asked for.
            }
        }
    }
}

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer.ResponseSender {
    /// Accepts a WebSocket handshake, and runs `body` with the open WebSocket.
    ///
    /// Returning from `body` starts a normal Close if neither side has started closing. A thrown route error
    /// initiates Close with `1011`, and graceful shutdown initiates Close with `1001`. Once both Close frames
    /// have been exchanged, transport teardown begins even if `body` is still running. A missing Close reply
    /// fails the exchange even when `body` never reads a message.
    ///
    /// - Parameters:
    ///   - upgrade: The handshake being accepted.
    ///   - subprotocol: The subprotocol to speak, one of those the client offered, or `nil` for none.
    ///   - reader: The request's reader.
    ///   - configuration: The WebSocket's limits and timings.
    ///   - body: The closure that uses the WebSocket.
    /// - Returns: The value `body` returns.
    public consuming func acceptWebSocketUpgrade<Result>(
        _ upgrade: NIOHTTPServer.WebSocketUpgradeRequest,
        subprotocol: String? = nil,
        reader: consuming sending NIOHTTPServer.Reader,
        configuration: NIOHTTPServer.WebSocketConfiguration = .init(),
        _ body: (NIOHTTPServer.WebSocketInbound, NIOHTTPServer.WebSocketOutbound) async throws -> Result
    ) async throws -> Result {
        try await self.acceptWebSocketUpgrade(
            response: upgrade.response(subprotocol: subprotocol, configuration: configuration),
            reader: reader,
            configuration: configuration,
            body
        )
    }

    /// Accepts a WebSocket handshake with a response the caller built, and runs `body` with the open WebSocket.
    ///
    /// This is the form for a caller that needs a say in the handshake response, such as a framework whose middleware
    /// adds fields to it. Start from ``NIOHTTPServer/WebSocketUpgradeRequest/response(subprotocol:additionalFields:)``,
    /// which sets the fields the handshake itself requires.
    ///
    /// - Parameters:
    ///   - response: The response that accepts the handshake.
    ///   - reader: The request's reader.
    ///   - configuration: The WebSocket's limits and timings.
    ///   - body: The closure that uses the WebSocket.
    /// - Returns: The value `body` returns.
    public consuming func acceptWebSocketUpgrade<Result>(
        response: HTTPResponse,
        reader: consuming sending NIOHTTPServer.Reader,
        configuration: NIOHTTPServer.WebSocketConfiguration = .init(),
        _ body: (NIOHTTPServer.WebSocketInbound, NIOHTTPServer.WebSocketOutbound) async throws -> Result
    ) async throws -> Result {
        guard let context = self.protocolSwitchRequest,
            let offer = NIOHTTPServer.WebSocketUpgradeRequest(context.request, httpVersion: context.version),
            configuration.maxMessageSize >= 0, configuration.maxOutboundBufferSize >= 127,
            configuration.maxInboundBufferSize >= 0,
            !configuration.readAhead || configuration.maxInboundBufferSize >= configuration.maxMessageSize,
            configuration.idleTimeout.map({ $0 > .zero }) ?? true,
            configuration.writeTimeout.map({ $0 > .zero }) ?? true,
            configuration.closeTimeout > .zero
        else { throw ProtocolSwitchError.invalidHandshake }
        let selected = response.headerFields[.secWebSocketProtocol]
        if let selected, !offer.subprotocols.contains(selected) { throw ProtocolSwitchError.invalidHandshake }
        let expected = offer.response(subprotocol: selected, configuration: configuration)
        guard expected.status == response.status,
            expected.headerFields[.secWebSocketExtensions] == response.headerFields[.secWebSocketExtensions],
            expected.headerFields[.secWebSocketAccept] == response.headerFields[.secWebSocketAccept],
            expected.headerFields[.upgrade] == response.headerFields[.upgrade]?.lowercased()
        else { throw ProtocolSwitchError.invalidHandshake }

        let outcome: Swift.Result<Result, any Error> = try await self.switchProtocols(
            response,
            reader: reader,
            teardownTimeout: configuration.closeTimeout
        ) { upgradedReader, upgradedWriter in
            let connection = NIOHTTPServer.WebSocketConnection(
                reader: upgradedReader,
                writer: upgradedWriter,
                configuration: configuration,
                deflateOffer: offer.deflateOffer
            )
            // A route error comes back as a value, after a clean 1011 exchange, so that it does not reset the stream.
            // What `run` throws is the WebSocket itself failing, and letting that out of here is what resets it.
            return try await connection.run(body)
        }
        return try outcome.get()
    }
}
