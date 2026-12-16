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
public import X509

#if HTTP3
public import NIOQUICHelpers
#endif

@available(anyAppleOS 27.0, *)
extension HTTPServerCapability {
    /// A request-context capability exposing connection-scoped peer and local addresses.
    ///
    /// Servers whose request context conforms to this capability surface the
    /// peer's address and the local address the connection is bound to. Both
    /// are reported best-effort: implementations may return `nil` when the
    /// underlying transport cannot report an address.
    public protocol ConnectionInfo: RequestContext {
        /// The peer's address, when known.
        ///
        /// This can change during the connection's lifetime: for example, when a client migrates an HTTP/3 connection
        /// to a new network path.
        var remoteAddress: NIOHTTPServer.SocketAddress? { get }

        /// The local address the connection is bound to, when known.
        var localAddress: NIOHTTPServer.SocketAddress? { get }
    }

    /// A request-context capability exposing the application-level HTTP version.
    ///
    /// Servers whose request context conforms to this capability surface the
    /// HTTP version in use on the connection carrying the request, whether it
    /// was negotiated via ALPN or fixed by a plaintext listener.
    public protocol HTTPVersion: RequestContext {
        /// The application-level HTTP version in use on the connection.
        var httpVersion: NIOHTTPServer.HTTPVersion { get }
    }

    /// A request-context capability exposing the validated peer certificate chain.
    ///
    /// Servers whose request context conforms to this capability surface the
    /// peer's mTLS-validated certificate chain (when applicable). Implementations
    /// return `nil` if mTLS isn't configured, or if no validated chain was
    /// derived.
    public protocol PeerCertificate: RequestContext {
        /// The peer's validated certificate chain, when available.
        var validatedPeerCertificateChain: X509.ValidatedCertificateChain? { get }
    }

    #if HTTP3
    /// A request-context capability exposing changes to the active path of the connection carrying the request.
    ///
    /// Servers whose request context conforms to this capability let request
    /// handlers react to the client migrating an HTTP/3 connection to a new
    /// network path, or to that path being validated.
    public protocol ConnectionEvents: RequestContext {
        /// Runs `operation` while `onEvent` is called whenever the active path of the connection carrying the
        /// request changes.
        ///
        /// `onEvent` is registered before `operation` starts and removed once it finishes. It is first called with the
        /// connection's current path, before `operation` starts, and then with each update while `operation` is
        /// running. Updates are not buffered.
        ///
        /// - Parameters:
        ///   - operation: The work to run, typically the rest of the request handler.
        ///   - onEvent: Called with the connection's current path, and then with each update to it while `operation` is
        ///     running.
        /// - Returns: The value returned by `operation`.
        func withConnectionEventHandler<Return, Failure: Error>(
            operation: () async throws(Failure) -> Return,
            onEvent: sending (QUICPathUpdateEvent) -> Void
        ) async throws(Failure) -> Return
    }
    #endif
}
