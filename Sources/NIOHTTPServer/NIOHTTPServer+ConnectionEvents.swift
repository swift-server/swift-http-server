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

import NIOConcurrencyHelpers
import Synchronization

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer {
    /// Something that happened on a connection, as reported to the handler passed to
    /// ``ConnectionContext/withConnectionEventHandler(operation:onEvent:)``.
    @nonexhaustive
    public enum ConnectionEvent: Sendable, Hashable {
        /// The path to the peer changed, or is being reported for the first time.
        ///
        /// A handler is called with this once when it is registered, with the path the peer has at that point, and
        /// then again whenever the path changes. Over HTTP/3, a client can migrate its QUIC connection to a new network
        /// path (RFC 9000 § 9): for example, when it moves from Wi-Fi to cellular, or when a NAT rebinds the port it is
        /// reachable on. The new path isn't validated when it is first reported, and is reported again once it is.
        /// The associated value is the peer's path, which ``ConnectionContext/remotePath`` reports from then on.
        case networkPathChange(NIOHTTPServer.RemotePath)
    }
}

/// Keeps track of the handlers that want to hear about a connection's events, and of the state those events change,
/// and calls the handlers when an event happens.
///
/// Handlers are called while holding the lock that registering and removing them also takes. A handler is therefore
/// never running once it has been removed, at the cost of it not being able to register or remove handlers itself.
@available(anyAppleOS 27.0, *)
final class ConnectionEventManager: Sendable {
    /// A registered handler.
    ///
    /// The handler is not `Sendable`, so it is kept in a ``Disconnected``. That is safe since it is received as
    /// `sending`, and only ever called while holding the lock.
    private final class Handler: Sendable {
        let id: Int
        private let handler: Mutex<Disconnected<(NIOHTTPServer.ConnectionEvent) -> Void>>

        init(id: Int, handler: sending @escaping (NIOHTTPServer.ConnectionEvent) -> Void) {
            self.id = id
            self.handler = Mutex(Disconnected(value: handler))
        }

        func callAsFunction(_ event: NIOHTTPServer.ConnectionEvent) {
            // A `Disconnected` can only be used by taking its value out, so put it back once it has been called.
            self.handler.withLock { disconnected in
                let handler = disconnected.swap(newValue: { _ in })
                handler(event)
                _ = disconnected.swap(newValue: handler)
            }
        }
    }

    private let handlers = Mutex<[Handler]>([])
    private let nextHandlerID = Atomic<Int>(0)

    /// What is known about a connection, and is changed by its events.
    private struct ConnectionInformation: Sendable {
        /// The path to the peer, when its address is known.
        var remotePath: NIOHTTPServer.RemotePath?
    }

    /// The connection's current state.
    ///
    /// It has a lock of its own so that a handler, which runs while holding the lock of `handlers`, can read it. That
    /// lock is only ever taken while already holding the lock of `handlers`, or on its own, and never the other way
    /// round.
    private let information: NIOLockedValueBox<ConnectionInformation>

    init(remotePath: NIOHTTPServer.RemotePath?) {
        self.information = NIOLockedValueBox(ConnectionInformation(remotePath: remotePath))
    }

    /// The path to the peer, when its address is known.
    var remotePath: NIOHTTPServer.RemotePath? {
        self.information.withLockedValue { $0.remotePath }
    }

    /// Registers `handler`, calls it with the connection's current state, and returns an ID to remove it with. From
    /// then on it is called with every event.
    func registerHandler(_ handler: sending @escaping (NIOHTTPServer.ConnectionEvent) -> Void) -> Int {
        let id = self.nextHandlerID.wrappingAdd(1, ordering: .relaxed).oldValue
        let registeredHandler = Handler(id: id, handler: handler)

        self.handlers.withLock { handlers in
            // Events are delivered under this same lock, so none can arrive between reading the state and adding the
            // handler.
            if let path = self.remotePath {
                registeredHandler(.networkPathChange(path))
            }
            handlers.append(registeredHandler)
        }

        return id
    }

    /// Removes the handler registered with `id`. It is not called again.
    func removeHandler(id: Int) {
        self.handlers.withLock { handlers in
            handlers.removeAll { $0.id == id }
        }
    }

    /// Applies `event` to the connection's state, then calls every registered handler with it, in the order they were
    /// registered.
    func send(_ event: NIOHTTPServer.ConnectionEvent) {
        self.handlers.withLock { handlers in
            switch event {
            case .networkPathChange(let path):
                self.information.withLockedValue { $0.remotePath = path }
            }

            for handler in handlers {
                handler(event)
            }
        }
    }
}
