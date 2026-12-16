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

#if HTTP3
import NIOCore
import NIOQUICHelpers
#endif

/// Keeps track of a connection's peer address and, over HTTP/3, of the handlers that want to hear about its active path
/// changing, and calls them when it does.
///
/// Handlers are called while holding the lock that registering and removing them also takes. A handler is therefore
/// never running once it has been removed, at the cost of it not being able to register or remove handlers itself.
///
/// The same lock makes registering a handler atomic with delivering path updates: a handler is first called with the
/// current path, and from then on with every update.
@available(anyAppleOS 27.0, *)
final class ConnectionEventManager: Sendable {
    #if HTTP3
    /// A registered handler.
    ///
    /// The handler is not `Sendable`, so it is kept in a ``Disconnected``. That is safe since it is received as
    /// `sending`, and only ever called while holding the lock.
    private final class Handler: Sendable {
        let id: Int
        private let handler: Mutex<Disconnected<(QUICPathUpdateEvent) -> Void>>

        init(id: Int, handler: sending @escaping (QUICPathUpdateEvent) -> Void) {
            self.id = id
            self.handler = Mutex(Disconnected(value: handler))
        }

        func callAsFunction(_ event: QUICPathUpdateEvent) {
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
    #endif

    private struct PeerState: Sendable {
        var remoteAddress: NIOHTTPServer.SocketAddress?

        #if HTTP3
        /// The connection's active path, once the QUIC stack has reported one.
        var path: QUICPathUpdateEvent?
        #endif
    }

    /// The peer's state.
    ///
    /// It has a lock of its own so that a handler, which runs while holding the lock of `handlers`, can read it. That
    /// lock is only ever taken while already holding the lock of `handlers`, or on its own, and never the other way
    /// round.
    private let peerState: NIOLockedValueBox<PeerState>

    init(remoteAddress: NIOHTTPServer.SocketAddress?) {
        self.peerState = NIOLockedValueBox(PeerState(remoteAddress: remoteAddress))
    }

    /// The peer's address, when known.
    var remoteAddress: NIOHTTPServer.SocketAddress? {
        self.peerState.withLockedValue { $0.remoteAddress }
    }

    #if HTTP3
    /// Registers `handler`, calls it with the connection's current path if it has one, and returns an ID to remove it
    /// with. From then on it is called with every path update.
    func registerHandler(_ handler: sending @escaping (QUICPathUpdateEvent) -> Void) -> Int {
        let id = self.nextHandlerID.wrappingAdd(1, ordering: .relaxed).oldValue
        let registeredHandler = Handler(id: id, handler: handler)

        self.handlers.withLock { handlers in
            // Updates are delivered under this same lock, so none can arrive between reading the path and adding the
            // handler.
            if let path = self.peerState.withLockedValue({ $0.path }) {
                registeredHandler(path)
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

    /// Applies a path update to the connection's state, then calls every registered handler with it, in the order they
    /// were registered.
    func send(_ event: QUICPathUpdateEvent) {
        self.handlers.withLock { handlers in
            self.peerState.withLockedValue { state in
                state.remoteAddress = try? NIOHTTPServer.SocketAddress(event.remoteAddress)
                state.path = event
            }

            for handler in handlers {
                handler(event)
            }
        }
    }
    #endif
}
