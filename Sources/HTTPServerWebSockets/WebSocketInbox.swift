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

            /// The reader, waiting for room. There is only one when the buffer is full.
            var offer: (message: WebSocketMessage, continuation: CheckedContinuation<Bool, Never>)?

            /// The route, waiting for a message. There is only one when the buffer is empty.
            var taker: CheckedContinuation<WebSocketMessage?, any Error>?

            /// How the reader finished, once it has.
            var end: Result<Void, any Error>?

            /// Set once this side has started closing, after which nothing more is kept.
            var discarding = false
        }

        private enum Offered {
            case answered(Bool)
            case delivered(CheckedContinuation<WebSocketMessage?, any Error>)
            case waiting
        }

        private enum Taken {
            case message(WebSocketMessage, room: CheckedContinuation<Bool, Never>?)
            case end(Result<Void, any Error>)
            case cancelled
            case waiting
        }

        private let capacity: Int
        private let state = Mutex(State())

        init(capacity: Int) {
            precondition(capacity > 0)
            self.capacity = capacity
        }

        /// Hands a message to the route, waiting for room if there is none.
        ///
        /// - Returns: Whether the message was kept. It is dropped if this side is closing, or if the task is
        ///   cancelled while it waits.
        func offer(_ message: WebSocketMessage) async -> Bool {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    let offered = self.state.withLock { state -> Offered in
                        if state.discarding || state.end != nil || Task.isCancelled { return .answered(false) }
                        if let taker = state.taker.take() { return .delivered(taker) }
                        if state.buffer.count < self.capacity {
                            state.buffer.append(message)
                            return .answered(true)
                        }
                        state.offer = (message, continuation)
                        return .waiting
                    }
                    switch offered {
                    case .answered(let kept):
                        continuation.resume(returning: kept)
                    case .delivered(let taker):
                        taker.resume(returning: message)
                        continuation.resume(returning: true)
                    case .waiting:
                        ()
                    }
                }
            } onCancel: {
                self.state.withLock { $0.offer.take() }?.continuation.resume(returning: false)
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
                            // The message the reader was waiting to hand over takes the place that has come free.
                            guard let offer = state.offer.take() else { return .message(message, room: nil) }
                            state.buffer.append(offer.message)
                            return .message(message, room: offer.continuation)
                        }
                        if let end = state.end { return .end(end) }
                        if Task.isCancelled { return .cancelled }
                        state.taker = continuation
                        return .waiting
                    }
                    switch taken {
                    case .message(let message, let room):
                        room?.resume(returning: true)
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

        /// Stops keeping messages, because this side has started closing. What is already buffered can still be taken.
        func stopAccepting() {
            let offer = self.state.withLock { state in
                state.discarding = true
                return state.offer.take()
            }
            offer?.continuation.resume(returning: false)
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
