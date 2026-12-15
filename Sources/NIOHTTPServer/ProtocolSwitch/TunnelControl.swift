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
import NIOQUICHelpers
#endif

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer {
    /// A sendable, one-exchange escape hatch for a protocol's deadline or cancellation.
    /// Aborting never closes the parent connection of a multiplexed stream.
    public final class TunnelControl: Sendable {
        private struct State {
            var channel: (any Channel)?
            var outputEnded = false
            var inScope = true
            var aborted = false
            var deadline: NIODeadline?
            var timer: Scheduled<Void>?
        }

        private let state: Mutex<State>
        private let version: HTTPVersion

        init(context: ProtocolSwitchContext) {
            self.state = Mutex(State(channel: context.channel))
            self.version = context.version
        }

        /// Safe to call repeatedly. Does nothing after the user closure returns.
        public func abort() {
            self.abort(internalDeadline: false)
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
                let code = QUICApplicationErrorCode(0x010c)!
                channel.triggerUserOutboundEvent(QUICResetStreamEvent(code: code), promise: nil)
                channel.triggerUserOutboundEvent(QUICStopSendingEvent(code: code), promise: nil)
            }
            #endif
            channel.close(promise: nil)
        }

        /// Shorten the remaining lifetime, including transport teardown. Once armed,
        /// a deadline survives closure return. A retained handle cannot change it then.
        public func limitLifetime(to duration: Duration) {
            self.limitLifetime(to: duration, server: false)
        }

        func limitLifetime(to duration: Duration, server: Bool) {
            let previous = self.state.withLock { state -> Scheduled<Void>? in
                guard state.inScope || server, let channel = state.channel else { return nil }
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

        func leaveScope() {
            self.state.withLock { $0.inScope = false }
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

        var canRead: Bool {
            self.state.withLock { $0.inScope && !$0.aborted }
        }

        func checkOpen() throws {
            guard self.state.withLock({ $0.inScope && !$0.aborted && !$0.outputEnded }) else {
                throw ChannelError.ioOnClosedChannel
            }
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

        func waitForStreamEnd(on channel: any Channel) async throws {
            // NIOAsyncChannel.finish triggers close(.output). On a live HTTP/2 stream this
            // means RST_STREAM, even after .end has sent END_STREAM. Defer it until both FINs.
            try await channel.closeFuture.get()
            if self.state.withLock({ $0.aborted }) { throw CancellationError() }
        }
    }
}
