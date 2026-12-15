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
import NIOCore

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer.Connection {
    /// Controls the lifecycle of a single connection: shutting it down gracefully, or closing it outright.
    public struct Lifecycle: Sendable {
        private let channel: any Channel
        private let hasTriggeredGracefulShutdown = NIOLockedValueBox(false)

        init(channel: any Channel) {
            self.channel = channel
        }

        /// Shuts the connection down gracefully: in-flight requests are allowed to complete, and the connection
        /// closes once they have.
        ///
        /// - On HTTP/1.1, the channel is closed once the current response has been written, or right away if no
        ///   request is in flight. The response carries `Connection: close`, but only if the shutdown was triggered
        ///   before the response head was flushed to the wire; otherwise the connection is still closed after the
        ///   response, just without the header. Requests pipelined behind the current one that have not started are
        ///   not processed: a server that sends `Connection: close` must not process further requests on that
        ///   connection (RFC 9112 §9.6), and clients retry unanswered pipelined requests on a new connection
        ///   (RFC 9112 §9.3.2).
        /// - On HTTP/2 and HTTP/3, the connection sends `GOAWAY`: streams already in flight complete normally and
        ///   new ones are rejected, and the connection closes once the in-flight streams have finished.
        ///
        /// A graceful shutdown waits for in-flight requests for as long as they take. Use
        /// ``triggerGracefulShutdown(forceCloseAfter:)`` to bound the wait, or ``close()`` to force-close.
        public func triggerGracefulShutdown() {
            // The event is sent at most once: NIO's `HTTPServerPipelineHandler` asserts if it receives a second one.
            let isFirstTrigger = self.hasTriggeredGracefulShutdown.withLockedValue { hasTriggered -> Bool in
                defer { hasTriggered = true }
                return !hasTriggered
            }

            if isFirstTrigger {
                // This is the event a server-wide graceful shutdown sends to every connection, and each protocol
                // reacts to it by shutting the connection down gracefully.
                self.channel.pipeline.fireUserInboundEventTriggered(ChannelShouldQuiesceEvent())
            }
        }

        /// Closes the connection immediately, without waiting for in-flight requests.
        ///
        /// Requests that are still in flight are cut short: a request handler that goes on to read or write sees an
        /// error. Prefer ``triggerGracefulShutdown()`` unless the peer is misbehaving or you are out of time.
        public func close() {
            self.channel.close(promise: nil)
        }

        /// Shuts the connection down gracefully like ``triggerGracefulShutdown()``, and closes it outright like
        /// ``close()`` if it is still open after `gracePeriod`.
        ///
        /// If the connection closes by itself before `gracePeriod` has passed, nothing further happens.
        ///
        /// - Parameter gracePeriod: How long in-flight requests have to complete before the connection is closed.
        ///
        /// - Note: This can be used to escalate a graceful shutdown that is already under way. If
        ///   ``triggerGracefulShutdown()`` (or an earlier call to this method) has already started the shutdown, it is
        ///   not started again, but the force close still applies: `gracePeriod` is counted from the moment of this
        ///   call, not from the start of the shutdown. Each call starts its own timer, so if you call this more than
        ///   once the connection is closed when the earliest grace period ends.
        public func triggerGracefulShutdown(forceCloseAfter gracePeriod: Duration) {
            self.triggerGracefulShutdown()

            let channel = self.channel
            let forceClose = channel.eventLoop.scheduleTask(in: TimeAmount(gracePeriod)) {
                channel.close(promise: nil)
            }
            channel.closeFuture.whenComplete { _ in forceClose.cancel() }
        }
    }
}

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer.Connection.HTTPProtocol {
    /// The channel that carries the whole connection.
    var connectionChannel: any Channel {
        switch self {
        case .http1_1(let channel, _, _, _):
            channel

        case .http2(let connectionChannel, _):
            connectionChannel

        #if HTTP3
        case .http3(_, let connectionChannel):
            connectionChannel
        #endif
        }
    }
}
