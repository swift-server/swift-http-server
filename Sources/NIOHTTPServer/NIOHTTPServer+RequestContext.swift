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

public import HTTPAPIs
import NIOCore
public import X509

#if HTTP3
public import NIOQUICHelpers
#endif

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer {
    /// The request context provided to handlers by ``NIOHTTPServer``.
    ///
    /// Conforms to:
    /// - ``HTTPServerCapability/ConnectionInfo`` — peer / local addresses.
    /// - ``HTTPServerCapability/HTTPVersion`` — HTTP version of the connection.
    /// - ``HTTPServerCapability/PeerCertificate`` — mTLS-validated peer chain.
    /// - ``HTTPServerCapability/ConnectionEvents`` — active path changes of the connection carrying the request
    ///   (HTTP/3 only).
    ///
    /// Generic library code can constrain on these capabilities to access
    /// per-request data without depending on ``NIOHTTPServer`` directly.
    public struct RequestContext: HTTPServerCapability.RequestContext, Sendable {
        let connectionContext: ConnectionContext

        /// The channel carrying this request.
        ///
        /// For HTTP/1.1, which has no per-request stream, this is the connection channel; for HTTP/2 and HTTP/3 it is
        /// the request's own stream channel. Used to abort the exchange when the request handler throws.
        let channel: any Channel

        init(connectionContext: ConnectionContext, channel: any Channel) {
            self.connectionContext = connectionContext
            self.channel = channel
        }
    }
}

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer.RequestContext: HTTPServerCapability.ConnectionInfo {
    /// The peer's address, when known.
    ///
    /// Returns `nil` if the underlying transport could not report an address
    /// or if the address is of an unsupported kind.
    public var remoteAddress: NIOHTTPServer.SocketAddress? {
        self.connectionContext.remoteAddress
    }

    /// The local address the connection is bound to, when known.
    ///
    /// Returns `nil` under the same conditions as ``remoteAddress``.
    public var localAddress: NIOHTTPServer.SocketAddress? {
        self.connectionContext.localAddress
    }
}

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer.RequestContext: HTTPServerCapability.HTTPVersion {
    /// The application-level HTTP version in use on the connection carrying
    /// this request.
    public var httpVersion: NIOHTTPServer.HTTPVersion {
        self.connectionContext.httpVersion
    }
}

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer.RequestContext: HTTPServerCapability.PeerCertificate {
    /// The peer's mTLS-validated certificate chain, when available.
    ///
    /// Returns `nil` when mTLS is not configured, or when the configured custom verification callback did not return
    /// the derived validated chain.
    public var validatedPeerCertificateChain: X509.ValidatedCertificateChain? {
        self.connectionContext.validatedPeerCertificateChain
    }
}

#if HTTP3
@available(anyAppleOS 27.0, *)
extension NIOHTTPServer.RequestContext: HTTPServerCapability.ConnectionEvents {
    /// Runs `operation` while `onEvent` is called whenever the active path of the connection carrying this request
    /// changes.
    ///
    /// See ``NIOHTTPServer/ConnectionContext/withConnectionEventHandler(operation:onEvent:)`` for details.
    public func withConnectionEventHandler<Return, Failure: Error>(
        operation: () async throws(Failure) -> Return,
        onEvent: sending (QUICPathUpdateEvent) -> Void
    ) async throws(Failure) -> Return {
        try await self.connectionContext.withConnectionEventHandler(operation: operation, onEvent: onEvent)
    }
}
#endif
