//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift HTTP Server open source project
//
// Copyright (c) 2025 Apple Inc. and the Swift HTTP Server project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of Swift HTTP Server project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import NIOConcurrencyHelpers
import NIOCore
import NIOSSL
public import X509

#if HTTP3
public import NIOQUICHelpers
#endif

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer {
    /// The application-level HTTP version negotiated for a connection.
    @nonexhaustive
    public enum HTTPVersion: String, Sendable, Hashable, CaseIterable {
        case plaintextHTTP1_1 = "Plaintext HTTP/1.1"
        case http1_1 = "HTTP/1.1"
        case http2 = "HTTP/2"
        #if HTTP3
        case http3 = "HTTP/3"
        #endif
    }
}

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer {
    /// Connection-scoped state.
    ///
    /// Carries connection-scoped data such as the negotiated HTTP version, the
    /// peer / local addresses, and the peer's validated certificate chain (when
    /// applicable), along with the events that happen on the connection.
    ///
    /// User code accesses this state via the corresponding ``RequestContext``
    /// capabilities (``HTTPServerCapability/ConnectionInfo``,
    /// ``HTTPServerCapability/HTTPVersion``,
    /// ``HTTPServerCapability/PeerCertificate``,
    /// ``HTTPServerCapability/ConnectionEvents``) when handling individual
    /// requests, and directly when implementing an
    /// ``NIOHTTPServerConnectionHandler``.
    public struct ConnectionContext: Sendable {
        /// The application-level HTTP version negotiated for this connection.
        public let httpVersion: HTTPVersion

        /// The peer's address, when known.
        ///
        /// Over HTTP/3 this can change during the connection's lifetime, when the client migrates the connection to a
        /// new network path. ``withConnectionEventHandler(operation:onEvent:)`` reports each change.
        public var remoteAddress: NIOHTTPServer.SocketAddress? {
            self.eventManager.remoteAddress
        }

        /// The local address the connection is bound to, when known.
        public let localAddress: NIOHTTPServer.SocketAddress?

        /// The peer's validated certificate chain. Returns `nil` if a custom verification callback was not set when
        /// configuring mTLS in the server configuration, or if the custom verification callback did not return the
        /// derived validated chain.
        public var validatedPeerCertificateChain: X509.ValidatedCertificateChain?

        /// Shared by every copy of this context, so that over HTTP/3 the connection's ``ConnectionEventsHandler`` keeps
        /// them all current.
        private let eventManager: ConnectionEventManager

        init(
            httpVersion: HTTPVersion,
            remoteAddress: NIOHTTPServer.SocketAddress? = nil,
            localAddress: NIOHTTPServer.SocketAddress? = nil,
            validatedPeerCertificateChain: X509.ValidatedCertificateChain? = nil
        ) {
            self.httpVersion = httpVersion
            self.localAddress = localAddress
            self.validatedPeerCertificateChain = validatedPeerCertificateChain
            self.eventManager = ConnectionEventManager(remoteAddress: remoteAddress)
        }

        #if HTTP3
        /// Runs `operation` while `onEvent` is called whenever the connection's active path changes.
        ///
        /// Use this to react to the client migrating an HTTP/3 connection to a new network path (RFC 9000 § 9), or to
        /// that path being validated:
        ///
        /// ```swift
        /// try await requestContext.withConnectionEventHandler {
        ///     try await handleRequest()
        /// } onEvent: { path in
        ///     logger.info("Active path changed", metadata: ["address": "\(path.remoteAddress)"])
        /// }
        /// ```
        ///
        /// `onEvent` is registered before `operation` starts and removed once it finishes, whether it returns or throws.
        /// It is first called with the connection's current path, before `operation` starts, and then with each update
        /// while `operation` is running, so it never misses a change or hears about one twice. Updates are not
        /// buffered.
        ///
        /// - Parameters:
        ///   - operation: The work to run, typically the rest of the request handler.
        ///   - onEvent: Called with the connection's current path, and then with each update to it while `operation` is
        ///     running.
        /// - Returns: The value returned by `operation`.
        public func withConnectionEventHandler<Return, Failure: Error>(
            operation: () async throws(Failure) -> Return,
            onEvent: sending (QUICPathUpdateEvent) -> Void
        ) async throws(Failure) -> Return {
            // The method below needs `operation` to be `sending`, because the compiler wrongly
            // treats the closure it passes to `withoutActuallyEscaping` as nonisolated, and so
            // refuses to let it call a closure that isn't. It doesn't actually run anywhere other
            // than the isolation domain where this method was called, so `operation` does not need
            // the `sending` requirement.
            nonisolated(unsafe) let operation = operation
            return try await self.withEventHandlerRegistered(operation: unsafe operation, onEvent: onEvent)
        }

        private func withEventHandlerRegistered<Return, Failure: Error>(
            operation: sending () async throws(Failure) -> Return,
            onEvent: sending (QUICPathUpdateEvent) -> Void
        ) async throws(Failure) -> Return {
            // `onEvent` is stored while `operation` runs, but is guaranteed to be removed again before this method
            // returns, so it doesn't really escape: `withoutActuallyEscaping` checks that at runtime.
            try await withoutActuallyEscaping(onEvent) { (onEvent) async throws(Failure) -> Return in
                // The compiler can't tell that nothing else uses this copy of `onEvent`, but it was
                // received as `sending`, so it's safe.
                nonisolated(unsafe) let onEvent = onEvent

                let handlerID = self.eventManager.registerHandler(unsafe onEvent)
                defer { self.eventManager.removeHandler(id: handlerID) }

                return try await operation()
            }
        }

        /// Applies a path update received on the connection to this context, then passes it to the registered handlers.
        func connectionEventReceived(_ event: QUICPathUpdateEvent) {
            self.eventManager.send(event)
        }
        #endif
    }
}
