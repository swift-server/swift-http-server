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

import NIOHTTPServer
import Synchronization

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer {
    /// The messages the reader has decoded and the route has not taken yet.
    ///
    /// One task offers and one task takes. An offer waits while the buffer is full, and a reader that is waiting
    /// here is not reading from the peer, so the transport's own flow control is what holds the peer back.
    final class WebSocketInbox: Sendable {
        private struct State {
            var buffer: [WebSocketMessage] = []
            var byteCount = 0

            // Asking for more input acknowledges the last delivered message. A terminal
            // event can briefly wait for that acknowledgement, including queued messages.
            var outstanding = false
            var drained: AsyncStream<Void>.Continuation?

            /// Suspended after delivering a message, before decoding another one.
            var producer: CheckedContinuation<Void, Never>?

            /// The route, waiting for a message. There is only one when the buffer is empty.
            var taker: CheckedContinuation<WebSocketMessage?, any Error>?

            /// How the reader finished, once it has.
            var end: Result<Void, any Error>?

            /// Set once this side has started closing, after which nothing more is kept.
            var discarding = false
        }

        private enum Offered {
            case done
            case delivered(CheckedContinuation<WebSocketMessage?, any Error>)
            case waiting
        }

        private enum Taken {
            case message(WebSocketMessage, room: CheckedContinuation<Void, Never>?)
            case end(Result<Void, any Error>)
            case cancelled
            case waiting
        }

        private let maxBytes: Int
        private let maxMessageSize: Int
        private let state = Mutex(State())

        init(maxBytes: Int, maxMessageSize: Int) {
            self.maxBytes = maxBytes
            self.maxMessageSize = maxMessageSize
        }

        // Reserve room for a whole decoded message before reading it. A suspended producer must
        // not retain one more message outside the queue, even when compression is negotiated.
        private func hasRoom(_ state: State) -> Bool {
            state.buffer.count < 8 && self.maxMessageSize <= self.maxBytes - state.byteCount
        }

        private func size(_ message: WebSocketMessage) -> Int {
            switch message {
            case .text(let text): text.utf8.count
            case .binary(let bytes): bytes.count
            }
        }

        /// Hands a message to the route, then waits until there is room for the next one.
        func offer(_ message: WebSocketMessage) async {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let offered = self.state.withLock { state -> Offered in
                        if state.discarding || state.end != nil || Task.isCancelled { return .done }
                        state.outstanding = true
                        if let taker = state.taker.take() { return .delivered(taker) }
                        state.buffer.append(message)
                        state.byteCount += self.size(message)
                        if self.hasRoom(state) { return .done }
                        state.producer = continuation
                        return .waiting
                    }
                    switch offered {
                    case .done:
                        continuation.resume()
                    case .delivered(let taker):
                        taker.resume(returning: message)
                        continuation.resume()
                    case .waiting:
                        ()
                    }
                }
            } onCancel: {
                self.state.withLock { $0.producer.take() }?.resume()
            }
        }

        /// The next message, or `nil` once the reader has finished and everything it kept has been taken.
        func take() async throws -> WebSocketMessage? {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<WebSocketMessage?, any Error>) in
                    let taken = self.state.withLock { state -> Taken in
                        if !state.buffer.isEmpty {
                            let message = state.buffer.removeFirst()
                            state.byteCount -= self.size(message)
                            let producer = self.hasRoom(state) ? state.producer.take() : nil
                            return .message(message, room: producer)
                        }
                        if let end = state.end { return .end(end) }
                        if Task.isCancelled { return .cancelled }
                        state.outstanding = false
                        state.drained.take()?.finish()
                        state.taker = continuation
                        return .waiting
                    }
                    switch taken {
                    case .message(let message, let room):
                        room?.resume()
                        continuation.resume(returning: message)
                    case .end(.success):
                        continuation.resume(returning: nil)
                    case .end(.failure(let error)):
                        continuation.resume(throwing: error)
                    case .cancelled:
                        continuation.resume(throwing: CancellationError())
                    case .waiting:
                        ()
                    }
                }
            } onCancel: {
                self.state.withLock { $0.taker.take() }?.resume(throwing: CancellationError())
            }
        }

        /// No more frames will be decoded. Let a request/reply loop finish messages already
        /// delivered or queued, but never wait indefinitely for a route that does not read.
        func awaitReplies(for grace: Duration) async {
            let signal = self.state.withLock { state -> AsyncStream<Void>? in
                guard state.outstanding, !state.discarding else { return nil }
                let (stream, continuation) = AsyncStream<Void>.makeStream()
                state.drained = continuation
                return stream
            }
            guard let signal else { return }
            await withTaskGroup(of: Void.self) { group in
                group.addTask { for await _ in signal {} }
                group.addTask { try? await Task.sleep(for: grace) }
                await group.next()
                group.cancelAll()
            }
            self.state.withLock { $0.drained = nil }
        }

        /// Stops keeping messages, because this side has started closing. What is already buffered can still be taken.
        func stopAccepting() {
            let producer = self.state.withLock { state in
                state.discarding = true
                state.drained.take()?.finish()
                return state.producer.take()
            }
            producer?.resume()
        }

        /// A route may remain busy after the transport has been aborted. Release stored payloads
        /// without waiting for that route to resume or for it to drop its reader.
        func discardOnTimeout() {
            self.stopAccepting()
            self.state.withLock { state in
                state.buffer.removeAll()
                state.byteCount = 0
            }
            self.finish(throwing: WebSocketError.abnormalClosure)
        }

        /// Records how the reader finished. The route finds out once it has taken what is buffered.
        func finish(throwing error: (any Error)? = nil) {
            let waiting = self.state.withLock { state -> (CheckedContinuation<WebSocketMessage?, any Error>?, Bool) in
                guard state.end == nil else { return (nil, false) }
                state.end = error.map { .failure($0) } ?? .success(())
                return (state.taker.take(), true)
            }
            guard waiting.1, let taker = waiting.0 else { return }
            if let error {
                taker.resume(throwing: error)
            } else {
                taker.resume(returning: nil)
            }
        }
    }
}
