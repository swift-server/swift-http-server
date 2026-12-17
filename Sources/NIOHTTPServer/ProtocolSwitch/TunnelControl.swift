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
import NIOHTTPTypes
import Synchronization

#if HTTP3
import HTTPTypes
import NIOQUICHelpers
#endif

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer {
    /// How the server ends one switched exchange: on a thrown error, on cancellation, and at its own deadlines.
    /// Aborting never closes the parent connection of a multiplexed stream.
    final class TunnelControl: Sendable {
        private struct State {
            var channel: (any Channel)?
            var outputEnded = false
            var oneDirectionDone = false
            var inScope = true
            var aborted = false
            var invalidTrailers = false
            var deadline: NIODeadline?
            var timer: Scheduled<Void>?
        }

        private let state: Mutex<State>
        private let version: HTTPVersion
        private let teardownTimeout: Duration

        init(context: ProtocolSwitchContext, teardownTimeout: Duration) {
            self.state = Mutex(State(channel: context.channel))
            self.version = context.version
            self.teardownTimeout = teardownTimeout
        }

        func abort(internalDeadline: Bool) {
            let channel = self.state.withLock { state -> (any Channel)? in
                guard state.inScope || internalDeadline, let channel = state.channel else { return nil }
                state.channel = nil
                state.aborted = true
                return channel
            }
            guard let channel else { return }
            #if HTTP3
            if self.version == .http3 {
                // H3_REQUEST_CANCELLED. A normal QUIC close would send FIN, not RESET_STREAM.
                let code = QUICApplicationErrorCode(HTTPTypes.HTTP3ErrorCode.requestCancelled.rawValue)!
                channel.triggerUserOutboundEvent(QUICResetStreamEvent(code: code), promise: nil)
                channel.triggerUserOutboundEvent(QUICStopSendingEvent(code: code), promise: nil)
            }
            #endif
            channel.close(promise: nil)
        }

        func limitLifetime(to duration: Duration) {
            let previous = self.state.withLock { state -> Scheduled<Void>? in
                guard let channel = state.channel else { return nil }
                let deadline = NIODeadline.now() + TimeAmount(max(.zero, duration))
                if let existing = state.deadline, existing <= deadline { return nil }
                let previous = state.timer
                state.deadline = deadline
                state.timer = channel.eventLoop.scheduleTask(deadline: deadline) { [weak self] in
                    self?.abort(internalDeadline: true)
                }
                return previous
            }
            previous?.cancel()
        }

        func release() {
            let timer = self.state.withLock { state -> Scheduled<Void>? in
                state.channel = nil
                state.inScope = false
                let timer = state.timer
                state.timer = nil
                return timer
            }
            timer?.cancel()
        }

        func receivedInvalidTrailers() {
            self.state.withLock { $0.invalidTrailers = true }
        }

        var receivedTrailers: Bool {
            self.state.withLock { $0.invalidTrailers }
        }

        var canRead: Bool {
            self.state.withLock { $0.inScope && !$0.aborted }
        }

        /// The peer closed our sending direction. Further data writes must fail, but an
        /// empty finish no longer needs to send EOF and must leave input available.
        func outputClosed() {
            self.state.withLock { $0.outputEnded = true }
        }

        func checkOpen() throws {
            guard self.state.withLock({ $0.inScope && !$0.aborted && !$0.outputEnded }) else {
                throw ChannelError.ioOnClosedChannel
            }
        }

        /// Once both protocol callbacks return, even a flow-controlled EOF must be bounded.
        /// A half-close by itself leaves the peer free to keep sending indefinitely.
        func directionFinished() {
            let bothDone = self.state.withLock { state in
                defer { state.oneDirectionDone = true }
                return state.oneDirectionDone
            }
            if bothDone { self.limitLifetime(to: self.teardownTimeout) }
        }

        func finish(_ writer: NIOAsyncChannelOutboundWriter<HTTPResponsePart>) async throws {
            let needsEnd = try self.state.withLock { state in
                guard !state.aborted else { throw CancellationError() }
                guard !state.outputEnded else { return false }
                state.outputEnded = true
                return true
            }
            if needsEnd {
                do {
                    try await writer.write(.end(nil))
                } catch {
                    self.abort(internalDeadline: true)
                    throw error
                }
            }
        }

        /// The writer and the returning switch closure share one final write, deadline and channel close.
        func finishExchange(_ writer: NIOAsyncChannelOutboundWriter<HTTPResponsePart>) async throws {
            let (channel, start) = try self.state.withLock { state in
                guard !state.aborted else { throw CancellationError() }
                let start = state.inScope
                state.inScope = false
                return (state.channel, start)
            }
            guard let channel else { return }
            try await withTaskCancellationHandler {
                if start {
                    // The final write itself can be blocked by flow control.
                    self.limitLifetime(to: self.teardownTimeout)
                    try await self.finish(writer)
                    if self.version == .plaintextHTTP1_1 || self.version == .http1_1 {
                        channel.close(promise: nil)
                    }
                }
                // Closing a live HTTP/2 channel after sending END_STREAM would reset the stream.
                // Let the stream finish in both directions, even if the route is still running.
                try await channel.closeFuture.get()
                self.release()
                if self.receivedTrailers { throw ProtocolSwitchError.unexpectedTrailers }
                if self.state.withLock({ $0.aborted }) { throw CancellationError() }
            } onCancel: {
                self.abort(internalDeadline: true)
            }
        }
    }
}
