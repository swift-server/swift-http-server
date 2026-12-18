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

import BasicContainers
import HTTPAPIs
import NIOHTTPServer
import ServiceLifecycle
import Synchronization

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer {
    /// One task owns each direction, and the route runs alongside both.
    ///
    /// The reader keeps up to eight messages. Past that it stops reading, so a slow route
    /// holds the peer back through the transport's flow control. The cost is that a Ping or Close sent behind those
    /// messages is not seen until the route catches up.
    ///
    /// The server scopes each direction to a child task. A timeout or a failed write cancels the group,
    /// interrupting blocked I/O. Returning from both directions starts teardown independently of the route.
    final class WebSocketConnection: Sendable {
        fileprivate struct ReadSide: ~Copyable {
            var decoder: WebSocketFrameDecoder

            /// The message being reassembled from fragments, if one has been started.
            var fragments: (isText: Bool, compressed: Bool, bytes: [UInt8], validated: Int)?

            /// A spare buffer, swapped with the reader's on every read so that neither side allocates per read.
            var spare = UniqueArray<UInt8>()

        }

        private final class Ticket: Sendable {}
        private struct Frame: Sendable {
            let id: Ticket
            let bytes: [UInt8]
            let queuedBytes: Int
            let isClose: Bool
            let completion: CheckedContinuation<Void, any Error>
        }
        private struct Output {
            var pending: [Frame] = []
            var writing = false
            var byteCount = 0
            var lastRead = ContinuousClock.now
            var writeDeadline: ContinuousClock.Instant?
            var probe: (payload: [UInt8], deadline: ContinuousClock.Instant)?
            var closing = false
            var stopped = false
            var closeWritten = false
            var peerClose: WebSocketCloseFrame?

            var handshakeComplete: Bool { self.closeWritten && self.peerClose != nil }
        }

        private let configuration: WebSocketConfiguration
        private let serverWindow: Int?
        private let output = Mutex(Output())
        private let wakeWriter = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

        /// Yields once, when the first Close frame is queued, which is when the close timeout starts.
        private let closeDeadline = AsyncStream<ContinuousClock.Instant>.makeStream()

        private let inbox: WebSocketInbox
        private let writeDeadlines: Deadlines?
        private let pongDeadlines: Deadlines?
        private typealias Deadlines =
            (
                stream: AsyncStream<ContinuousClock.Instant>,
                continuation: AsyncStream<ContinuousClock.Instant>.Continuation
            )

        init(
            configuration: WebSocketConfiguration,
            deflateOffer: WebSocketDeflateOffer?
        ) {
            self.configuration = configuration
            self.inbox = WebSocketInbox(
                maxBytes: configuration.maxInboundBufferSize,
                maxMessageSize: configuration.maxMessageSize
            )
            self.writeDeadlines =
                configuration.writeTimeout == nil ? nil : AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
            self.pongDeadlines =
                configuration.pingInterval == nil ? nil : AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
            let window = configuration.perMessageDeflate == nil ? nil : deflateOffer.map { $0.serverWindow ?? 15 }
            self.serverWindow = window
        }

        var peerClose: WebSocketCloseFrame? {
            self.output.withLock { $0.peerClose }
        }

        func nextMessage() async throws -> WebSocketMessage? {
            try await self.inbox.take()
        }

        /// Runs the WebSocket until `body` is done with it and the closing handshake is over.
        ///
        /// - Returns: What `body` returned or threw after an orderly close.
        /// - Throws: If the WebSocket itself failed: the transport refused a write, or the peer did not finish the
        ///   closing handshake in time. Throwing is what asks the transport to tear the exchange down.
        @_lifetime(copy writer)
        func run<Result>(
            reader: consuming sending UpgradedReader,
            writer: consuming sending UpgradedWriter,
            subprotocol: String?,
            _ body: (consuming WebSocketInbound, consuming WebSocketOutbound) async throws -> Result
        ) async throws -> UpgradeCompletion<Swift.Result<Result, any Error>> {
            try await writer.withConcurrentIO(
                reader: reader,
                read: self.runReader,
                write: self.runWriter
            ) { group in
                group.addTask { await self.closeWhenServerShutsDown() }
                group.addTask { try await self.enforceCloseTimeout() }
                if let timeout = self.configuration.readIdleTimeout {
                    group.addTask { try await self.enforceIdleTimeout(timeout) }
                }
                if let deadlines = self.writeDeadlines {
                    group.addTask { try await self.enforceTimeout(deadlines.stream) { $0.writeDeadline } }
                }
                if let interval = self.configuration.pingInterval, let deadlines = self.pongDeadlines {
                    group.addTask {
                        try await self.sendHeartbeats(interval: interval, deadlines: deadlines.continuation)
                    }
                    group.addTask { try await self.enforceTimeout(deadlines.stream) { $0.probe?.deadline } }
                }
                do {
                    let scope = WebSocketScope()
                    let result = try await body(
                        WebSocketInbound(connection: self, scope: scope),
                        WebSocketOutbound(connection: self, subprotocol: subprotocol, scope: scope)
                    )
                    try? await self.sendClose(code: .normalClosure, reason: "")
                    return .success(result)
                } catch {
                    try? await self.sendClose(
                        code: error is CancellationError ? .goingAway : .internalError,
                        reason: ""
                    )
                    return .failure(error)
                }
            }
        }

        private func closeWhenServerShutsDown() async {
            do { try await gracefulShutdown() } catch { return }
            try? await self.sendClose(code: .goingAway, reason: "")
        }

        /// Sleep to the current deadline, then recheck it. Activity can only move it later, so
        /// incoming data does not create timers or wake a task on every read.
        private func enforceIdleTimeout(_ timeout: Duration) async throws {
            while !Task.isCancelled {
                guard
                    let deadline = self.output.withLock({ $0.closing || $0.stopped ? nil : $0.lastRead + timeout })
                else { return }
                if deadline <= .now {
                    try self.failIfTimedOut { $0.lastRead + timeout <= .now }
                    continue
                }
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            }
        }

        /// A separate deadline task can interrupt a probe even if the Ping itself is flow-controlled.
        private func sendHeartbeats(
            interval: Duration,
            deadlines: AsyncStream<ContinuousClock.Instant>.Continuation
        ) async throws {
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                let payload = Array(String(UInt64.random(in: .min ... .max)).utf8)
                let deadline = ContinuousClock.now + self.configuration.pongTimeout
                let send = self.output.withLock { state in
                    guard !state.closing, !state.stopped, state.probe == nil else { return false }
                    state.probe = (payload, deadline)
                    return true
                }
                if !send {
                    if self.output.withLock({ $0.closing || $0.stopped }) { return }
                    continue
                }
                deadlines.yield(deadline)
                do {
                    try await self.sendPing(payload)
                } catch let error as WebSocketError where error == .closed {
                    return
                }
            }
        }

        /// Deadlines for a given operation only move forwards. Recheck the current operation
        /// after waking so an old timer cannot expire a later write or heartbeat.
        private func enforceTimeout(
            _ deadlines: AsyncStream<ContinuousClock.Instant>,
            current: @Sendable (Output) -> ContinuousClock.Instant?
        ) async throws {
            for await deadline in deadlines {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                try self.failIfTimedOut { current($0) == deadline }
            }
        }

        /// Reject new writes before waking the route. Otherwise its read can throw and the route's
        /// error handler can queue a 1011 Close before the timeout cancels the writer.
        private func failIfTimedOut(_ expired: (Output) -> Bool) throws {
            let timedOut = self.output.withLock { state in
                guard !state.closing, !state.stopped, expired(state) else { return false }
                state.stopped = true
                return true
            }
            if timedOut {
                self.inbox.discardOnTimeout()
                throw WebSocketError.abnormalClosure
            }
        }

        /// Gives the peer `closeTimeout` to finish the closing handshake, counted from the first Close frame queued.
        private func enforceCloseTimeout() async throws {
            for await deadline in self.closeDeadline.stream {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard self.output.withLock({ $0.handshakeComplete }) else { throw WebSocketError.abnormalClosure }
                return
            }
        }

        private func runReader(_ input: consuming UpgradedReader) async throws {
            var reader: UpgradedReader? = consume input
            var side = ReadSide(
                decoder: WebSocketFrameDecoder(
                    maxPayloadSize: self.configuration.maxMessageSize,
                    allowCompression: self.serverWindow != nil
                )
            )
            do {
                while true {
                    guard let message = try await self.readMessage(from: &side, reader: &reader) else { break }
                    // Waits while the route is behind. A message offered once this side is closing is dropped.
                    await self.inbox.offer(message)
                    try Task.checkCancellation()
                }
                self.inbox.finish()
            } catch is CancellationError where Task.isCancelled {
                // The group was cancelled: the close timeout passed or a write failed, with the peer still there.
                self.inbox.finish(throwing: WebSocketError.abnormalClosure)
            } catch {
                // A send-only route may never observe the inbox's terminal error. The switch must still fail.
                self.inbox.finish(throwing: error)
                throw error
            }
        }

        private func stopWriter() {
            let frames = self.output.withLock { state in
                state.stopped = true
                state.byteCount = 0
                let frames = state.pending
                state.pending = []
                return frames
            }
            self.wakeWriter.continuation.finish()
            for frame in frames { frame.completion.resume(throwing: WebSocketError.closed) }
        }

        private func takeFrame() -> Frame? {
            self.output.withLock { state in
                guard !state.stopped, !state.pending.isEmpty else { return nil }
                state.writing = true
                let frame = state.pending.removeFirst()
                state.byteCount -= frame.queuedBytes
                return frame
            }
        }

        private func runWriter(_ writer: inout UpgradedWriter) async throws {
            defer { self.stopWriter() }
            var buffer = UniqueArray<UInt8>()
            var failure: (any Error)?
            frames: for await _ in self.wakeWriter.stream {
                while let frame = self.takeFrame() {
                    do {
                        buffer.append(copying: frame.bytes.span)
                        if let timeout = self.configuration.writeTimeout {
                            let deadline = ContinuousClock.now + timeout
                            self.output.withLock { $0.writeDeadline = deadline }
                            self.writeDeadlines?.continuation.yield(deadline)
                        }
                        try await writer.write(buffer: &buffer)
                        self.output.withLock { state in
                            state.writing = false
                            state.writeDeadline = nil
                            if frame.isClose { state.closeWritten = true }
                        }
                        frame.completion.resume()
                    } catch is CancellationError where Task.isCancelled {
                        // The group was cancelled while flow control held this write. Whatever cancelled it has
                        // already decided how the WebSocket ends.
                        frame.completion.resume(throwing: WebSocketError.closed)
                        break frames
                    } catch {
                        frame.completion.resume(throwing: error)
                        // Throwing cancels the group, which is what stops the reader waiting on a dead transport.
                        failure = error
                        break frames
                    }
                }
                if self.output.withLock({ $0.handshakeComplete }) {
                    return
                }
            }

            if let failure { throw failure }
        }

        private func cancelPending(_ id: Ticket) {
            let frame = self.output.withLock { state -> Frame? in
                guard let index = state.pending.firstIndex(where: { $0.id === id }) else { return nil }
                let frame = state.pending.remove(at: index)
                state.byteCount -= frame.queuedBytes
                return frame
            }
            frame?.completion.resume(throwing: CancellationError())
        }

        private func write(_ bytes: [UInt8], isClose: Bool = false, isPong: Bool = false) async throws {
            let id = Ticket()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, any Error>) in
                    let failure = self.output.withLock { state -> (any Error)? in
                        if Task.isCancelled { return CancellationError() }
                        guard !state.stopped, !state.closing || isPong else { return WebSocketError.closed }
                        // The first frame owns the transport slot even before the writer task
                        // wakes up. Only frames behind it consume the backlog budget.
                        let occupiesSlot = !state.writing && state.pending.isEmpty
                        let queuedBytes = isClose || occupiesSlot ? 0 : bytes.count
                        let available = self.configuration.maxOutboundBufferSize - state.byteCount
                        guard isClose || (state.pending.count < 32 && queuedBytes <= available)
                        else { return WebSocketError.bufferFull }
                        if isClose {
                            state.closing = true
                            self.closeDeadline.continuation.yield(.now + self.configuration.closeTimeout)
                        }
                        state.pending.append(
                            Frame(
                                id: id,
                                bytes: bytes,
                                queuedBytes: queuedBytes,
                                isClose: isClose,
                                completion: completion
                            )
                        )
                        state.byteCount += queuedBytes
                        return nil
                    }
                    if let failure {
                        completion.resume(throwing: failure)
                    } else {
                        // Nothing the peer sends after this side starts closing is kept, so a reader that was
                        // waiting on the route for room resumes to find the peer's Close.
                        if isClose {
                            self.inbox.stopAccepting()
                        }
                        self.wakeWriter.continuation.yield(())
                    }
                }
            } onCancel: {
                if !isClose { self.cancelPending(id) }
            }
        }

        private func sendData(_ opcode: WebSocketOpcode, payload: some Collection<UInt8>) async throws {
            guard payload.count <= self.configuration.maxOutboundMessageSize else {
                throw WebSocketError.messageTooBig
            }
            if let serverWindow, let codec = self.configuration.perMessageDeflate {
                let encoded = try codec.compress(Array(payload), serverWindow)
                if encoded.count <= self.configuration.maxOutboundMessageSize {
                    try await self.write(WebSocketFrameEncoder.frame(opcode, payload: encoded, compressed: true))
                    return
                }
                // Incompressible data at the limit can still fit in an uncompressed message.
            }
            try await self.write(WebSocketFrameEncoder.frame(opcode, payload: payload))
        }

        func send(text: String) async throws {
            try await self.sendData(.text, payload: text.utf8)
        }

        func send(textBytes bytes: some Collection<UInt8>) async throws {
            guard bytes.count <= self.configuration.maxOutboundMessageSize else { throw WebSocketError.messageTooBig }
            let payload = Array(bytes)
            do {
                _ = try UTF8Span(validating: payload.span)
            } catch {
                throw WebSocketError.invalidPayloadData
            }
            try await self.sendData(.text, payload: payload)
        }

        func send(binary: some Collection<UInt8>) async throws {
            try await self.sendData(.binary, payload: binary)
        }

        func sendPing(_ payload: some Collection<UInt8>) async throws {
            guard payload.count <= 125 else { throw WebSocketError.invalidControlFrame }
            try await self.write(WebSocketFrameEncoder.frame(.ping, payload: payload))
        }

        func sendClose(code: WebSocketCloseCode, reason: String) async throws {
            guard code.isValidOnTheWire, code.rawValue != 1010, reason.utf8.count <= 123 else {
                throw WebSocketError.invalidControlFrame
            }
            try await self.write(WebSocketFrameEncoder.closeFrame(code: code.rawValue, reason: reason), isClose: true)
        }

        private func readMessage(
            from side: inout ReadSide,
            reader: inout UpgradedReader?
        ) async throws -> WebSocketMessage? {
            while true {
                let frame: WebSocketFrame?
                do {
                    frame = try side.decoder.nextFrame()
                } catch {
                    throw await self.rejecting(WebSocketError(error))
                }

                guard let frame else {
                    try await self.fill(&side, reader: &reader)
                    continue
                }

                switch frame.opcode {
                case .ping:
                    // A Pong that cannot be sent means the WebSocket is closing, which the reader will find out
                    // about on its own.
                    do {
                        try await self.write(WebSocketFrameEncoder.frame(.pong, payload: frame.payload), isPong: true)
                    } catch {
                        try? await self.sendClose(code: .policyViolation, reason: "Writer stalled")
                        throw error
                    }

                case .pong:
                    self.output.withLock { state in
                        if state.probe?.payload == frame.payload { state.probe = nil }
                    }

                case .close:
                    let close: WebSocketCloseFrame
                    do {
                        close = try Self.parseClose(frame.payload)
                    } catch {
                        throw await self.rejecting(error)
                    }
                    let complete = self.output.withLock { state in
                        state.peerClose = close
                        return state.handshakeComplete
                    }
                    if complete {
                        self.wakeWriter.continuation.yield(())
                        return nil
                    }
                    await self.inbox.awaitReplies(for: min(.milliseconds(250), self.configuration.closeTimeout))
                    // Answer with a Close frame of our own, unless ours is what the peer is answering.
                    try? await self.sendClose(
                        code: close.code == 1010 ? .normalClosure : close.code ?? .normalClosure,
                        reason: ""
                    )
                    return nil

                case .text, .binary, .continuation:
                    do {
                        if let message = try side.assemble(frame, configuration: self.configuration) {
                            return message
                        }
                    } catch {
                        throw await self.rejecting(error)
                    }
                }
            }
        }

        /// Reads more bytes from the peer into the decoder.
        private func fill(_ side: inout ReadSide, reader: inout UpgradedReader?) async throws {
            guard let current = reader.take() else { throw WebSocketError.abnormalClosure }
            guard let next = try await current.read(into: &side.spare) else {
                throw WebSocketError.abnormalClosure
            }
            reader = consume next
            if !side.spare.isEmpty, self.configuration.readIdleTimeout != nil {
                self.output.withLock { $0.lastRead = .now }
            }
            side.decoder.append(side.spare.span)
            side.spare.removeAll()
        }

        /// Tells the peer what it did wrong, where the error is the peer's doing, and hands the error back to throw.
        private func rejecting(_ error: WebSocketError) async -> WebSocketError {
            // Stop decoding immediately. Only previously accepted messages may finish.
            if let code = error.closeCode {
                await self.inbox.awaitReplies(for: min(.milliseconds(250), self.configuration.closeTimeout))
                try? await self.sendClose(code: code, reason: "")
            }
            return error
        }

        private static func parseClose(_ payload: [UInt8]) throws(WebSocketError) -> WebSocketCloseFrame {
            guard !payload.isEmpty else {
                return WebSocketCloseFrame(code: nil)
            }
            // A status code is two bytes, so a single byte is neither nothing nor a code.
            guard payload.count >= 2 else { throw .protocolViolation }

            let code = WebSocketCloseCode(rawValue: UInt16(payload[0]) << 8 | UInt16(payload[1]))
            guard code.isValidOnTheWire else { throw .protocolViolation }
            guard let reason = String(validating: payload[2...], as: UTF8.self) else {
                throw .invalidPayloadData
            }
            return WebSocketCloseFrame(code: code, reason: reason)
        }
    }
}

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer.WebSocketConnection.ReadSide {
    /// Adds a data frame to the message being reassembled.
    ///
    /// - Returns: The message, if `frame` completed one.
    fileprivate mutating func assemble(
        _ frame: WebSocketFrame,
        configuration: NIOHTTPServer.WebSocketConfiguration
    ) throws(NIOHTTPServer.WebSocketError) -> NIOHTTPServer.WebSocketMessage? {
        let isText: Bool
        let compressed: Bool
        let maxMessageSize = configuration.maxMessageSize
        var bytes: [UInt8]
        var validated = 0

        switch frame.opcode {
        case .text, .binary:
            // A new message cannot start while another is still missing its last fragment.
            guard self.fragments == nil else { throw .protocolViolation }
            isText = frame.opcode == .text
            compressed = frame.compressed
            bytes = frame.payload

        case .continuation:
            guard var fragments = self.fragments.take() else { throw .protocolViolation }
            guard frame.payload.count <= maxMessageSize - fragments.bytes.count else { throw .messageTooBig }
            isText = fragments.isText
            compressed = fragments.compressed
            validated = fragments.validated
            fragments.bytes.append(contentsOf: frame.payload)
            bytes = fragments.bytes

        case .close, .ping, .pong:
            return nil
        }

        guard frame.isFinal else {
            if isText && !compressed {
                // Restart at the last complete scalar. Only an incomplete trailing scalar can
                // become valid when the next chunk arrives.
                do {
                    _ = try UTF8Span(validating: bytes.span.extracting(validated...))
                    validated = bytes.count
                } catch {
                    // A bad continuation byte also produces truncatedScalar, but lies outside
                    // the reported range. Only a range reaching the end can be completed later.
                    guard error.kind == .truncatedScalar, error.byteOffsets.upperBound == bytes.count - validated else {
                        throw .invalidPayloadData
                    }
                    validated += error.byteOffsets.lowerBound
                }
            }
            self.fragments = (isText, compressed, bytes, validated)
            return nil
        }

        if compressed {
            guard let codec = configuration.perMessageDeflate else { throw .protocolViolation }
            do {
                bytes = try codec.decompress(bytes, maxMessageSize)
            } catch let error as NIOHTTPServer.WebSocketError where error == .messageTooBig {
                throw .messageTooBig
            } catch {
                throw .protocolViolation
            }
            guard bytes.count <= maxMessageSize else { throw .messageTooBig }
        }
        guard isText else {
            return .binary(bytes)
        }
        guard let text = String(validating: bytes, as: UTF8.self) else {
            throw .invalidPayloadData
        }
        return .text(text)
    }
}
