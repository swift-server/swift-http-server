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
    /// With read-ahead enabled the reader keeps up to eight messages. Past that it stops reading, so a slow route
    /// holds the peer back through the transport's flow control. The cost is that a Ping or Close sent behind those
    /// messages is not seen until the route catches up.
    ///
    /// Nothing here reaches into the transport. The tasks that read and write are children of ``run(_:)``'s task
    /// group, so a deadline or a failed write ends the WebSocket by throwing from a sibling task: that cancels the
    /// group, cancellation interrupts whichever of them is waiting on the peer, and the error leaves `run`.
    final class WebSocketConnection: Sendable {
        fileprivate struct ReadSide: ~Copyable {
            var reader: UpgradedReader
            var decoder: WebSocketFrameDecoder

            /// The message being reassembled from fragments, if one has been started.
            var fragments: (isText: Bool, compressed: Bool, bytes: [UInt8], validated: Int)?

            /// A spare buffer, swapped with the reader's on every read so that neither side allocates per read.
            var spare = UniqueArray<UInt8>()

            /// Whether the peer has stopped sending.
            var reachedEnd = false
        }

        private final class Ticket: Sendable {}
        private struct Frame: Sendable {
            let id: Ticket
            let bytes: [UInt8]
            let isClose: Bool
            let completion: CheckedContinuation<Void, any Error>
        }
        private struct Output {
            var pending: [Frame] = []
            var byteCount = 0
            var lastActivity = ContinuousClock.now
            var writeDeadline: ContinuousClock.Instant?
            var closing = false
            var stopped = false
            var closeWritten = false
            var peerClose: WebSocketCloseFrame?

            var handshakeComplete: Bool { self.closeWritten && self.peerClose != nil }
        }

        private let configuration: WebSocketConfiguration
        private let serverWindow: Int?
        private let reader: Mutex<ReadSide?>
        private let writer: Mutex<UpgradedWriter?>
        private let output = Mutex(Output())
        private let wakeWriter = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        private let writerDone = AsyncStream<Void>.makeStream()

        /// Yields once, when the first Close frame is queued, which is when the close timeout starts.
        private let closeDeadline = AsyncStream<ContinuousClock.Instant>.makeStream()

        /// By default the route asks for each message. Enabling read-ahead removes this demand gate.
        private let demand: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)?
        private let inbox: WebSocketInbox
        private let writeDeadlines:
            (
                stream: AsyncStream<ContinuousClock.Instant>,
                continuation: AsyncStream<ContinuousClock.Instant>.Continuation
            )?
        private let claimed = Mutex(false)
        private let reading = Mutex(false)

        init(
            reader: consuming sending UpgradedReader,
            writer: consuming sending UpgradedWriter,
            configuration: WebSocketConfiguration,
            deflateOffer: WebSocketDeflateOffer?
        ) {
            self.configuration = configuration
            self.inbox = WebSocketInbox(
                maxBytes: configuration.readAhead ? configuration.maxInboundBufferSize : configuration.maxMessageSize,
                maxMessageSize: configuration.maxMessageSize
            )
            self.writeDeadlines =
                configuration.writeTimeout == nil ? nil : AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
            self.demand = configuration.readAhead ? nil : AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
            let window = configuration.perMessageDeflate == nil ? nil : deflateOffer.map { $0.serverWindow ?? 15 }
            self.serverWindow = window
            self.reader = Mutex(
                ReadSide(
                    reader: reader,
                    decoder: WebSocketFrameDecoder(
                        maxPayloadSize: configuration.maxMessageSize,
                        allowCompression: window != nil
                    )
                )
            )
            self.writer = Mutex(writer)
        }

        var peerClose: WebSocketCloseFrame? {
            self.output.withLock { $0.peerClose }
        }

        func claimReader() -> Bool {
            self.claimed.withLock {
                guard !$0 else { return false }
                $0 = true
                return true
            }
        }

        func nextMessage() async throws -> WebSocketMessage? {
            guard
                self.reading.withLock({ busy in
                    guard !busy else { return false }
                    busy = true
                    return true
                })
            else { throw WebSocketError.concurrentRead }
            defer { self.reading.withLock { $0 = false } }
            self.demand?.continuation.yield(())
            return try await self.inbox.take()
        }

        /// Runs the WebSocket until `body` is done with it and the closing handshake is over.
        ///
        /// - Returns: What `body` returned or threw after an orderly close.
        /// - Throws: If the WebSocket itself failed: the transport refused a write, or the peer did not finish the
        ///   closing handshake in time. Throwing is what asks the transport to tear the exchange down.
        func run<Result>(
            _ body: (WebSocketInbound, WebSocketOutbound) async throws -> Result
        ) async throws -> Swift.Result<Result, any Error> {
            // A discarding group is cancelled as soon as one of its tasks throws.
            try await withThrowingDiscardingTaskGroup(returning: Swift.Result<Result, any Error>.self) { group in
                group.addTask { try await self.runWriter() }
                group.addTask { try await self.runReader() }
                group.addTask { await self.closeWhenServerShutsDown() }
                group.addTask { try await self.enforceCloseTimeout() }
                if let timeout = self.configuration.idleTimeout {
                    group.addTask { try await self.enforceIdleTimeout(timeout) }
                }
                if let deadlines = self.writeDeadlines {
                    group.addTask { try await self.enforceWriteTimeout(deadlines.stream) }
                }
                defer { group.cancelAll() }
                do {
                    let result = try await body(WebSocketInbound(connection: self), WebSocketOutbound(connection: self))
                    await self.close(code: .normalClosure)
                    return .success(result)
                } catch {
                    await self.close(code: error is CancellationError ? .goingAway : .internalError)
                    return .failure(error)
                }
            }
        }

        private func close(code: WebSocketCloseCode) async {
            try? await self.sendClose(code: code, reason: "")
            // Do not cancel the writer while it is waiting for the peer's transport finish.
            for await _ in self.writerDone.stream {}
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
                    let deadline = self.output.withLock({ $0.closing || $0.stopped ? nil : $0.lastActivity + timeout })
                else { return }
                if deadline <= .now {
                    self.inbox.discardOnTimeout()
                    throw WebSocketError.abnormalClosure
                }
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            }
        }

        /// Later writes have later deadlines. Keeping the newest signal suffices while the previous
        /// sleep runs. A completed write clears its deadline even if the writer then goes idle.
        private func enforceWriteTimeout(_ deadlines: AsyncStream<ContinuousClock.Instant>) async throws {
            for await deadline in deadlines {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                if self.output.withLock({ !$0.closing && !$0.stopped && $0.writeDeadline == deadline }) {
                    self.inbox.discardOnTimeout()
                    throw WebSocketError.abnormalClosure
                }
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

        private func runReader() async throws {
            guard var side = self.reader.withLock({ $0.take() }) else { return }
            do {
                var demand = self.demand?.stream.makeAsyncIterator()
                while true {
                    // In ordered request/reply mode the next frame cannot overtake the previous reply.
                    // Finishing the demand stream releases the reader to complete a local Close.
                    if demand != nil {
                        if await demand?.next() == nil { demand = nil }
                        try Task.checkCancellation()
                    }
                    guard let message = try await self.readMessage(from: &side) else { break }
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
                guard !state.pending.isEmpty else { return nil }
                let frame = state.pending.removeFirst()
                state.byteCount -= frame.bytes.count
                return frame
            }
        }

        private func runWriter() async throws {
            defer {
                self.stopWriter()
                self.writerDone.continuation.finish()
            }
            guard var writer = self.writer.withLock({ $0.take() }) else { return }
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
                        if frame.isClose || self.configuration.idleTimeout != nil || self.writeDeadlines != nil {
                            self.output.withLock { state in
                                state.writeDeadline = nil
                                state.lastActivity = .now
                                if frame.isClose { state.closeWritten = true }
                            }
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
                    // This task still owns the writer. Hand teardown to the server now, even if the route is busy.
                    try await writer.finishExchange()
                    return
                }
            }

            writer.abort()
            if let failure { throw failure }
        }

        private func cancelPending(_ id: Ticket) {
            let frame = self.output.withLock { state -> Frame? in
                guard let index = state.pending.firstIndex(where: { $0.id === id }) else { return nil }
                let frame = state.pending.remove(at: index)
                state.byteCount -= frame.bytes.count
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
                        // Reserve capacity for the first Close even when all data slots are occupied.
                        let available = self.configuration.maxOutboundBufferSize - state.byteCount
                        guard isClose || (state.pending.count < 32 && bytes.count <= available)
                        else { return WebSocketError.bufferFull }
                        if isClose {
                            state.closing = true
                            self.closeDeadline.continuation.yield(.now + self.configuration.closeTimeout)
                        }
                        state.pending.append(Frame(id: id, bytes: bytes, isClose: isClose, completion: completion))
                        state.byteCount += bytes.count
                        return nil
                    }
                    if let failure {
                        completion.resume(throwing: failure)
                    } else {
                        // Nothing the peer sends after this side starts closing is kept, so a reader that was
                        // waiting on the route, or on the route asking for a message, goes back to reading, which
                        // is how it finds the peer's Close.
                        if isClose {
                            self.demand?.continuation.finish()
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
            // Reject a frame that can never fit before allocating its encoded bytes.
            let count = payload.count
            let headerSize = WebSocketFrameEncoder.headerSize(for: count)
            guard count <= self.configuration.maxOutboundBufferSize - headerSize else {
                throw WebSocketError.bufferFull
            }
            if let serverWindow, let codec = self.configuration.perMessageDeflate {
                let encoded = try codec.compress(Array(payload), serverWindow)
                let header = WebSocketFrameEncoder.headerSize(for: encoded.count)
                if encoded.count <= self.configuration.maxOutboundBufferSize - header {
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

        private func readMessage(from side: inout ReadSide) async throws -> WebSocketMessage? {
            while true {
                let frame: WebSocketFrame?
                do {
                    frame = try side.decoder.nextFrame()
                } catch {
                    throw await self.rejecting(WebSocketError(error))
                }

                guard let frame else {
                    guard !side.reachedEnd else {
                        throw WebSocketError.abnormalClosure
                    }
                    try await self.fill(&side)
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
                    ()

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
        private func fill(_ side: inout ReadSide) async throws {
            var incoming = UniqueArray<UInt8>()
            swap(&incoming, &side.spare)

            // The closure only swaps buffers, so that it captures nothing but these two locals.
            var reachedEnd = false
            do {
                try await side.reader.read { buffer, finalElement in
                    reachedEnd = finalElement != nil
                    swap(&buffer, &incoming)
                }
            } catch {
                switch error {
                case .first(let failure): throw failure
                }
            }

            if !incoming.isEmpty, self.configuration.idleTimeout != nil {
                self.output.withLock { $0.lastActivity = .now }
            }
            side.decoder.append(incoming.span)
            incoming.removeAll()
            swap(&incoming, &side.spare)
            side.reachedEnd = reachedEnd
        }

        /// Tells the peer what it did wrong, where the error is the peer's doing, and hands the error back to throw.
        private func rejecting(_ error: WebSocketError) async -> WebSocketError {
            if let code = error.closeCode {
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
                    guard error.kind == .truncatedScalar else { throw .invalidPayloadData }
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
