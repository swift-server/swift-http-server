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

import NIOCore

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer {
    /// The network path to a connection's peer.
    ///
    /// Only the peer's end of a path can change during a connection: over HTTP/3 a client can migrate its QUIC
    /// connection to a new network path (RFC 9000 § 9), whereas the local address stays the same. The context reports
    /// the current path as ``ConnectionContext/remotePath``, and each change as a
    /// ``ConnectionEvent/networkPathChange(_:)``.
    public struct RemotePath: Sendable, Hashable {
        /// Whether the server has validated a path.
        public enum Validation: Sendable, Hashable {
            /// The server has confirmed that the peer can receive at the path's address (RFC 9000 § 8.2).
            case validated

            /// The server has not yet confirmed that the peer can receive at the path's address, as is the case right
            /// after the client migrates the connection to a new path.
            case unvalidated

            /// The connection doesn't validate paths: HTTP/1.1 and HTTP/2 connections are bound to their address pair
            /// by TCP for their whole lifetime.
            case notApplicable
        }

        /// The peer's address on this path.
        public var address: NIOHTTPServer.SocketAddress

        /// Whether the server has validated this path.
        public var validation: Validation

        /// Creates a path to a peer.
        ///
        /// - Parameters:
        ///   - address: The peer's address on this path.
        ///   - validation: Whether the server has validated this path.
        public init(address: NIOHTTPServer.SocketAddress, validation: Validation) {
            self.address = address
            self.validation = validation
        }
    }
}

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer.RemotePath {
    /// Creates a path to a peer from the address NIO reports for it, or returns `nil` if there is no address or it
    /// isn't one that ``NIOHTTPServer/SocketAddress`` can represent.
    init?(_ address: NIOCore.SocketAddress?, validation: Validation) {
        guard let address = try? NIOHTTPServer.SocketAddress(address) else {
            return nil
        }
        self.init(address: address, validation: validation)
    }
}
