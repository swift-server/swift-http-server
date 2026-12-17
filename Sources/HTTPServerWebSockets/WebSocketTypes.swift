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

public import NIOHTTPServer

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer {
    /// A complete WebSocket message.
    ///
    /// Fragmented messages are reassembled before they are delivered, so a message is always whole.
    public enum WebSocketMessage: Sendable, Hashable {
        case text(String)
        case binary([UInt8])
    }

    /// The status code of a Close frame (RFC 6455 § 7.4).
    public struct WebSocketCloseCode: RawRepresentable, Sendable, Hashable, ExpressibleByIntegerLiteral {
        public var rawValue: UInt16

        public init(rawValue: UInt16) {
            self.rawValue = rawValue
        }

        public init(integerLiteral value: UInt16) {
            self.rawValue = value
        }

        /// `1000`: the purpose the connection was opened for has been fulfilled.
        public static let normalClosure: Self = 1000
        /// `1001`: the endpoint is going away, such as a server shutting down or a page being navigated away from.
        public static let goingAway: Self = 1001
        /// `1002`: the peer broke the protocol.
        public static let protocolError: Self = 1002
        /// `1003`: the endpoint received a kind of data it cannot accept.
        public static let unsupportedData: Self = 1003
        /// `1007`: a message's payload did not match its type, such as text that is not UTF-8.
        public static let invalidPayloadData: Self = 1007
        /// `1008`: a message broke the endpoint's policy.
        public static let policyViolation: Self = 1008
        /// `1009`: a message was too large to process.
        public static let messageTooBig: Self = 1009
        /// `1011`: the server met a condition that stopped it fulfilling the request.
        public static let internalError: Self = 1011

        /// Whether a peer may put this code in a Close frame. Some codes are reserved for reporting locally and
        /// never appear on the wire.
        var isValidOnTheWire: Bool {
            switch self.rawValue {
            case 1000...1003, 1007...1014, 3000...4999: true
            default: false
            }
        }
    }

    /// What the peer said when it closed the WebSocket.
    public struct WebSocketCloseFrame: Sendable, Hashable {
        /// The status code, or `nil` if the peer sent a Close frame without one.
        public var code: WebSocketCloseCode?
        /// The reason the peer gave, which is empty if it gave none.
        public var reason: String

        public init(code: WebSocketCloseCode?, reason: String = "") {
            self.code = code
            self.reason = reason
        }
    }

    /// Limits and timings for one WebSocket.
    public struct WebSocketConfiguration: Sendable {
        /// The largest message accepted from the peer, in bytes. A larger one closes the WebSocket with `1009`.
        public var maxMessageSize: Int

        /// Maximum decoded payload bytes prefetched with `readAhead`. Defaults to 4 MiB.
        /// The reader reserves room for one maximum-size message before decoding the next one.
        /// With read-ahead enabled this must be at least `maxMessageSize`. At most eight messages
        /// are queued. Transport buffers and messages already delivered to the application are separate.
        public var maxInboundBufferSize = 4 << 20

        /// Abort after this long without a nonempty read or a completed frame write, including while
        /// the application is busy or the inbox is full. Unread network traffic does not reset the timer.
        /// Set a positive duration to enable this deadline. By default it is disabled.
        public var idleTimeout: Duration?

        /// Abort when a single transport write takes longer than this, even if reads are progressing.
        /// This bounds backpressure, not delivery to the peer. Disabled by default. Once a Close is
        /// queued, `closeTimeout` takes over from both active deadlines.
        public var writeTimeout: Duration?

        /// Maximum queued outbound bytes, including frame headers. Defaults to 4 MiB.
        /// Allow at least 127 bytes for a full Pong frame. Close has its own reserved space.
        public var maxOutboundBufferSize: Int

        /// Process incoming frames while the application is busy. Defaults to `false`.
        ///
        /// By default each call to `next()` requests one message. Await the reply before requesting the
        /// next message to preserve request/reply order. Between reads, Ping and Close wait until the
        /// application requests another message or starts closing.
        ///
        /// Set to `true` for a send-only handler or to process control frames while working on a message.
        /// The reader can queue up to eight messages before it pauses. A peer Close or protocol error
        /// can then prevent the application from sending a reply to an earlier message.
        public var readAhead = false

        /// Enables permessage-deflate negotiation when a codec is supplied.
        public var perMessageDeflate: WebSocketPerMessageDeflate?

        /// How long the peer has to finish the closing handshake, counted from the first Close frame being queued.
        /// A peer that takes longer has its connection closed or its stream reset. One that answers in time gets as
        /// long again for the transport to end in order.
        public var closeTimeout: Duration

        public init(
            maxMessageSize: Int = 1 << 20,
            maxOutboundBufferSize: Int = 4 << 20,
            closeTimeout: Duration = .seconds(5)
        ) {
            self.maxMessageSize = maxMessageSize
            self.maxOutboundBufferSize = maxOutboundBufferSize
            self.closeTimeout = closeTimeout
        }
    }

    /// An error using a WebSocket.
    public struct WebSocketError: Error, Sendable, Hashable, CustomStringConvertible {
        private enum Kind: Sendable, Hashable {
            case closed
            case abnormalClosure
            case invalidControlFrame, bufferFull
            case concurrentRead
            case protocolViolation
            case invalidPayloadData
            case messageTooBig
        }

        private let kind: Kind

        /// The WebSocket has been closed, so nothing more can be sent on it.
        public static let closed = Self(kind: .closed)

        /// The connection ended without the peer sending a Close frame.
        public static let abnormalClosure = Self(kind: .abnormalClosure)

        /// Two tasks tried to read messages at once. A WebSocket has a single reader.
        public static let bufferFull = Self(kind: .bufferFull)
        public static let invalidControlFrame = Self(kind: .invalidControlFrame)
        public static let concurrentRead = Self(kind: .concurrentRead)

        /// The peer broke the WebSocket protocol.
        public static let protocolViolation = Self(kind: .protocolViolation)

        /// The peer sent a payload that does not match its type, such as text that is not UTF-8.
        public static let invalidPayloadData = Self(kind: .invalidPayloadData)

        /// The peer sent a message larger than ``NIOHTTPServer/WebSocketConfiguration/maxMessageSize``.
        public static let messageTooBig = Self(kind: .messageTooBig)

        /// The Close code that tells the peer about this error, for the errors that are the peer's doing.
        var closeCode: WebSocketCloseCode? {
            switch self.kind {
            case .protocolViolation: .protocolError
            case .invalidPayloadData: .invalidPayloadData
            case .messageTooBig: .messageTooBig
            case .closed, .abnormalClosure, .concurrentRead, .bufferFull, .invalidControlFrame: nil
            }
        }

        init(_ violation: WebSocketFrameViolation) {
            switch violation {
            case .protocolError: self = .protocolViolation
            case .tooLarge: self = .messageTooBig
            }
        }

        private init(kind: Kind) {
            self.kind = kind
        }

        public var description: String {
            switch self.kind {
            case .invalidControlFrame: "Invalid outgoing control frame"
            case .bufferFull: "WebSocket buffer limit exceeded"
            case .closed: "The WebSocket is closed"
            case .abnormalClosure: "The connection ended without a Close frame"
            case .concurrentRead: "The WebSocket is already being read by another task"
            case .protocolViolation: "The peer broke the WebSocket protocol"
            case .invalidPayloadData: "The peer sent a payload that does not match its type"
            case .messageTooBig: "The peer sent a message that is too large"
            }
        }
    }
}
