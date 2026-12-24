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
    /// path to the peer, the local address, and the peer's validated certificate
    /// chain (when applicable), along with the events that happen on the
    /// connection.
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

        /// The path to the peer, when its address is known.
        ///
        /// Over HTTP/3 this can change during the connection's lifetime, when the client migrates the connection to a
        /// new network path, and when that path is validated. ``withConnectionEventHandler(operation:onEvent:)`` reports
        /// each change.
        public var remotePath: NIOHTTPServer.RemotePath? {
            self.eventManager.remotePath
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
            remotePath: NIOHTTPServer.RemotePath? = nil,
            localAddress: NIOHTTPServer.SocketAddress? = nil,
            validatedPeerCertificateChain: X509.ValidatedCertificateChain? = nil
        ) {
            self.httpVersion = httpVersion
            self.localAddress = localAddress
            self.validatedPeerCertificateChain = validatedPeerCertificateChain
            self.eventManager = ConnectionEventManager(remotePath: remotePath)
        }

        /// Runs `operation` while `onEvent` is called for each event that happens on the connection.
        ///
        /// Use this to react to changes in the connection beneath a request, such as the path to the peer changing when
        /// a client migrates an HTTP/3 connection to a new network path:
        ///
        /// ```swift
        /// try await requestContext.withConnectionEventHandler {
        ///     try await handleRequest()
        /// } onEvent: { event in
        ///     switch event {
        ///     case .networkPathChange(let path):
        ///         logger.info(
        ///             "Client migrated",
        ///             metadata: ["address": "\(path.address)", "validation": "\(path.validation)"]
        ///         )
        ///     default:
        ///         break
        ///     }
        /// }
        /// ```
        ///
        /// `onEvent` is registered before `operation` starts and removed once it finishes, whether it returns or throws.
        /// It is first called with the connection's current state, before `operation` starts, and then with each change
        /// while `operation` is running, so it never misses a change or hears about one twice: there is no need to also
        /// read the state from the context. Events are not buffered.
        ///
        /// - Parameters:
        ///   - operation: The work to run, typically the rest of the request handler.
        ///   - onEvent: Called with each event that happens on the connection while `operation` is running.
        /// - Returns: The value returned by `operation`.
        public func withConnectionEventHandler<Return, Failure: Error>(
            operation: () async throws(Failure) -> Return,
            onEvent: sending (ConnectionEvent) -> Void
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
            onEvent: sending (ConnectionEvent) -> Void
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

        /// Applies an `event` received on the connection to this context, then passes it to the registered handlers.
        func connectionEventReceived(_ event: ConnectionEvent) {
            self.eventManager.send(event)
        }
    }
}
