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

public import BasicContainers
public import HTTPAPIs
public import NIOHTTPServer

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer {
    /// A lifetime anchor created for each invocation of the upgrade handler or one of its children.
    struct WebSocketScope {}

    /// Keep the mutating AsyncReader requirement behind a consuming interface so an
    /// application cannot attempt another read after Close.
    private struct MessageReader: AsyncReader, Sendable, ~Copyable, ~Escapable {
        typealias ReadElement = WebSocketMessage
        typealias Buffer = UniqueArray<WebSocketMessage>
        typealias ReadFailure = any Error
        typealias FinalElement = WebSocketCloseFrame

        let connection: WebSocketConnection
        private var buffer = Buffer()
        private var ended = false

        @_lifetime(borrow scope)
        init(connection: WebSocketConnection, scope: borrowing WebSocketScope) {
            self.connection = connection
        }

        mutating func read<Result: ~Copyable, Failure: Error>(
            body: (inout Buffer, consuming FinalElement?) async throws(Failure) -> Result
        ) async throws(EitherError<ReadFailure, Failure>) -> Result {
            guard !self.ended else { throw .first(WebSocketError.closed) }
            self.buffer.removeAll()
            let close: WebSocketCloseFrame?
            do {
                if let message = try await self.connection.nextMessage() {
                    self.buffer.append(message)
                    close = nil
                } else {
                    self.ended = true
                    guard let frame = self.connection.peerClose else { throw WebSocketError.abnormalClosure }
                    close = frame
                }
            } catch {
                self.ended = true
                throw .first(error)
            }
            do {
                return try await body(&self.buffer, close)
            } catch {
                throw .second(error)
            }
        }
    }

    /// The only input for a socket. Both traversal and a single pull consume the reader.
    public struct WebSocketInbound: Sendable, ~Copyable, ~Escapable {
        private var reader: MessageReader

        @_lifetime(borrow scope)
        init(connection: WebSocketConnection, scope: borrowing WebSocketScope) {
            self.reader = MessageReader(connection: connection, scope: scope)
        }

        /// Process messages in wire order until the peer closes. The traversal consumes this reader.
        /// Await replies inside the callback. A terminal frame allows a short bounded wait for pending replies.
        @discardableResult
        public consuming func forEachMessage(
            _ body: (WebSocketMessage) async throws -> Void
        ) async throws -> WebSocketCloseFrame {
            do {
                if let close = try await self.reader.forEachBuffer(body: { buffer in
                    while !buffer.isEmpty { try await body(buffer.removeFirst()) }
                }) {
                    return close
                }
            } catch {
                try error.unwrap()
            }
            throw WebSocketError.abnormalClosure
        }

        /// One message and the only handle that can continue reading this socket.
        public struct Received: ~Copyable, ~Escapable {
            public let message: WebSocketMessage
            private var input: WebSocketInbound

            @_lifetime(copy remaining)
            fileprivate init(message: WebSocketMessage, remaining: consuming WebSocketInbound) {
                self.message = message
                self.input = remaining
            }

            /// Save the message before consuming this result.
            @_lifetime(copy self)
            public consuming func remaining() -> WebSocketInbound { self.input }
        }

        /// Pull one complete message. On Close there is no reader left to reuse.
        @_lifetime(copy self)
        public consuming func receive() async throws -> Received? {
            var message: WebSocketMessage?
            do {
                message = try await self.reader.read { buffer, _ in
                    buffer.isEmpty ? nil : buffer.removeFirst()
                }
            } catch {
                try error.unwrap()
            }
            guard let message else { return nil }
            return Received(message: message, remaining: self)
        }

        /// Hand both directions to a group with exactly one reader and any number of producers.
        /// The first operation to finish or throw ends the session. Cancel and join the other
        /// operations before returning. Each send still waits for its own transport write.
        /// A producer that encounters `WebSocketError.closed` after a valid peer Close finishes normally.
        public consuming func run(
            with output: consuming WebSocketOutbound,
            receiving: @escaping @Sendable (consuming WebSocketInbound, consuming WebSocketSender) async throws -> Void,
            sending: [@Sendable (consuming WebSocketSender) async throws -> Void]
        ) async throws {
            let connection = self.reader.connection
            guard connection === output.sender.connection else { throw WebSocketError.closed }
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    let scope = WebSocketScope()
                    try await receiving(
                        WebSocketInbound(connection: connection, scope: scope),
                        WebSocketSender(connection: connection, scope: scope)
                    )
                }
                for producer in sending {
                    group.addTask {
                        let scope = WebSocketScope()
                        do {
                            try await producer(WebSocketSender(connection: connection, scope: scope))
                        } catch let error as WebSocketError where error == .closed && connection.peerClose != nil {
                            // The peer closed before the receiver could cancel this producer.
                            return
                        }
                    }
                }
                // A write already in flight may be blocked by transport flow control. Start
                // the closing deadline before joining the sender that is waiting for it.
                do {
                    try await group.next()
                } catch {
                    group.cancelAll()
                    try? await connection.sendClose(
                        code: error is CancellationError ? .goingAway : .internalError,
                        reason: ""
                    )
                    throw error
                }
                group.cancelAll()
                try? await connection.sendClose(code: .normalClosure, reason: "")
            }
        }
    }

    /// Send-only access for a structured child. Only the owner can explicitly close the socket.
    public struct WebSocketSender: Sendable, ~Copyable, ~Escapable {
        fileprivate let connection: WebSocketConnection

        @_lifetime(borrow scope)
        fileprivate init(connection: WebSocketConnection, scope: borrowing WebSocketScope) {
            self.connection = connection
        }

        public borrowing func send(_ message: WebSocketMessage) async throws {
            switch message {
            case .text(let text): try await self.send(text)
            case .binary(let bytes): try await self.send(bytes)
            }
        }

        public borrowing func send(_ text: String) async throws {
            try await self.connection.send(text: text)
        }

        /// Send validated UTF-8 bytes as text without constructing a String.
        public borrowing func send(text bytes: some Collection<UInt8>) async throws {
            try await self.connection.send(textBytes: bytes)
        }

        public borrowing func send(_ bytes: some Collection<UInt8>) async throws {
            try await self.connection.send(binary: bytes)
        }

        public borrowing func ping(_ payload: some Collection<UInt8> = [UInt8]()) async throws {
            try await self.connection.sendPing(payload)
        }
    }

    /// The sole owner of local Close. Returning from the handler also closes an open socket.
    public struct WebSocketOutbound: CallerAsyncWriter, Sendable, ~Copyable, ~Escapable {
        public typealias WriteElement = WebSocketMessage
        public typealias WriteFailure = any Error
        public typealias FinalElement = Void

        fileprivate let sender: WebSocketSender
        public let subprotocol: String?

        @_lifetime(borrow scope)
        init(connection: WebSocketConnection, subprotocol: String?, scope: borrowing WebSocketScope) {
            self.sender = WebSocketSender(connection: connection, scope: scope)
            self.subprotocol = subprotocol
        }

        public borrowing func send(_ message: WebSocketMessage) async throws {
            try await self.sender.send(message)
        }

        public borrowing func send(_ text: String) async throws {
            try await self.sender.send(text)
        }

        /// Send validated UTF-8 bytes as text without constructing a String.
        public borrowing func send(text bytes: some Collection<UInt8>) async throws {
            try await self.sender.send(text: bytes)
        }

        public borrowing func send(_ bytes: some Collection<UInt8>) async throws {
            try await self.sender.send(bytes)
        }

        public borrowing func ping(_ payload: some Collection<UInt8> = [UInt8]()) async throws {
            try await self.sender.ping(payload)
        }

        /// Write a batch in order. Each element remains a separate WebSocket message.
        public mutating func write<Buffer: RangeReplaceableContainer<WriteElement> & ~Copyable>(
            buffer: inout Buffer
        ) async throws where Buffer.Element: ~Copyable {
            var messages = buffer.consumeAll()
            while let message = messages.next() { try await self.send(message) }
        }

        public consuming func finish<Buffer: RangeReplaceableContainer<WriteElement> & ~Copyable>(
            buffer: inout Buffer,
            finalElement: consuming Void
        ) async throws where Buffer.Element: ~Copyable {
            try await self.write(buffer: &buffer)
            try await self.close()
        }

        /// Start a closing handshake. Consumes the writer even if the supplied frame is invalid.
        public consuming func close(code: WebSocketCloseCode = .normalClosure, reason: String = "") async throws {
            do {
                try await self.sender.connection.sendClose(code: code, reason: reason)
            } catch let error as WebSocketError where error == .closed {
                // The peer or shutdown may already have initiated Close.
            }
        }
    }
}

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer.ResponseSender {
    /// Accepts a WebSocket handshake, and runs `body` with the open WebSocket.
    ///
    /// HTTP/2 and HTTP/3 require Extended CONNECT, which is disabled by default. Before starting the server,
    /// set `enableConnectProtocol` on the HTTP/2 configuration or on the HTTP/3 connection settings.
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
        _ body: (consuming NIOHTTPServer.WebSocketInbound, consuming NIOHTTPServer.WebSocketOutbound) async throws ->
            Result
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
    /// For HTTP/2 or HTTP/3, enable Extended CONNECT before starting the server. The HTTP/2 configuration
    /// and HTTP/3 connection settings both default to `enableConnectProtocol = false`.
    ///
    /// Use this form when middleware adds response fields. Build the initial response with
    /// ``NIOHTTPServer/WebSocketUpgradeRequest/response(subprotocol:additionalFields:configuration:)``
    /// to include the required handshake fields.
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
        _ body: (consuming NIOHTTPServer.WebSocketInbound, consuming NIOHTTPServer.WebSocketOutbound) async throws ->
            Result
    ) async throws -> Result {
        try configuration.validate()
        guard let context = self.protocolSwitchRequest,
            let offer = NIOHTTPServer.WebSocketUpgradeRequest(context.request, httpVersion: context.version)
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
                configuration: configuration,
                deflateOffer: offer.deflateOffer
            )
            // A route error comes back as a value, after a clean 1011 exchange, so that it does not reset the stream.
            // What `run` throws is the WebSocket itself failing, and letting that out of here is what resets it.
            return try await connection.run(reader: upgradedReader, writer: upgradedWriter, subprotocol: selected, body)
        }
        return try outcome.get()
    }
}
