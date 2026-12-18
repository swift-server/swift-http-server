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

public import BasicContainers
public import HTTPAPIs
import NIOCore
import NIOHTTPTypes
import ServiceLifecycle
import Synchronization

/// An error thrown when an exchange cannot be switched to another protocol.
public struct ProtocolSwitchError: Error, Hashable, Sendable, CustomStringConvertible {
    private enum Kind: Hashable, Sendable {
        case requestDidNotAskToSwitch
        case invalidResponseStatus
        case requestBodyTooLarge
        case invalidHandshake
        case requestStreamUnavailable
        case unexpectedRequestHead
        case unexpectedTrailers
    }

    private let kind: Kind

    /// The request did not ask to switch protocols: it carried no `Upgrade` over HTTP/1.1, or was not a `CONNECT`
    /// over HTTP/2 or HTTP/3.
    public static let requestDidNotAskToSwitch = Self(kind: .requestDidNotAskToSwitch)

    /// More than 16 KiB of the HTTP/1.1 request body remained unread. Consume larger bodies before switching.
    public static let requestBodyTooLarge = Self(kind: .requestBodyTooLarge)

    /// The handshake fields or protocol selection are invalid, or the teardown timeout is nonpositive.
    public static let invalidHandshake = Self(kind: .invalidHandshake)

    /// The response status must be `101 Switching Protocols` over HTTP/1.1 or a `2xx` over HTTP/2 or HTTP/3.
    public static let invalidResponseStatus = Self(kind: .invalidResponseStatus)

    /// The request stream was no longer available to carry the new protocol.
    public static let requestStreamUnavailable = Self(kind: .requestStreamUnavailable)

    /// A request head arrived on a stream that had already switched protocols.
    public static let unexpectedRequestHead = Self(kind: .unexpectedRequestHead)

    /// An accepted CONNECT stream received a trailing HEADERS frame.
    public static let unexpectedTrailers = Self(kind: .unexpectedTrailers)

    public var description: String {
        switch self.kind {
        case .requestDidNotAskToSwitch: "The request did not ask to switch protocols"
        case .requestBodyTooLarge: "Unread upgrade request body exceeds 16 KiB"
        case .invalidHandshake: "Invalid protocol switch headers or selection"
        case .invalidResponseStatus: "The response status does not accept a protocol switch"
        case .requestStreamUnavailable: "The request stream is no longer available"
        case .unexpectedRequestHead: "Received a request head after switching protocols"
        case .unexpectedTrailers: "Received trailers on an accepted CONNECT stream"
        }
    }
}

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer {
    /// What a response sender needs in order to switch its exchange to another protocol.
    ///
    /// Present only when the request asked for a switch, so its absence is how
    /// ``NIOHTTPServer/ResponseSender/switchProtocols(_:reader:teardownTimeout:_:)`` knows to refuse.
    struct ProtocolSwitchContext: Sendable {
        enum Kind: Sendable {
            /// An HTTP/1.1 request carrying `Upgrade`. Accepted with `101 Switching Protocols`, after which the
            /// whole connection belongs to the new protocol.
            case http1Upgrade

            /// A `CONNECT` request on an HTTP/2 or HTTP/3 stream. Accepted with a `2xx`, after which the stream's
            /// data frames belong to the new protocol.
            case connectStream
        }

        var kind: Kind
        let request: HTTPRequest
        let version: HTTPVersion
        let shutdownTimeout: Duration?

        /// The channel carrying the exchange: the connection over HTTP/1.1, the stream over HTTP/2 and HTTP/3.
        var channel: any Channel

        init?(request: HTTPRequest, requestContext: RequestContext, shutdownTimeout: Duration? = nil) {
            self.request = request
            self.version = requestContext.httpVersion
            self.shutdownTimeout = shutdownTimeout
            switch requestContext.connectionContext.httpVersion {
            case .plaintextHTTP1_1, .http1_1:
                guard request.asksToSwitchProtocolsOverHTTP1 else { return nil }
                self.kind = .http1Upgrade

            case .http2:
                guard request.method == .connect else { return nil }
                self.kind = .connectStream

            #if HTTP3
            case .http3:
                guard request.method == .connect else { return nil }
                self.kind = .connectStream
            #endif
            }
            self.channel = requestContext.channel
        }
    }

    fileprivate struct Scope {}

    /// Returned only by an operation that has taken responsibility for output.
    /// Tying its lifetime to the writer keeps it local to this switch.
    public struct UpgradeCompletion<Value>: ~Copyable, ~Escapable {
        fileprivate let value: Value
        fileprivate let control: TunnelControl

        @_lifetime(copy writer)
        fileprivate init(_ writer: consuming UpgradedWriter, _ value: Value) {
            self.control = writer.control
            self.value = value
        }

        @_lifetime(copy previous)
        fileprivate init(previous: consuming UpgradeCompletion<Void>, value: Value) {
            self.control = previous.control
            self.value = value
        }

        @_lifetime(copy self)
        public consuming func returning<Result>(_ result: Result) -> UpgradeCompletion<Result> where Value == Void {
            UpgradeCompletion<Result>(previous: self, value: result)
        }
    }

    /// Reads the bytes of an exchange that has switched to another protocol.
    ///
    /// Each read consumes the current reader. Bind its successor to keep reading.
    public struct UpgradedReader: ~Copyable, ~Escapable {
        public typealias Buffer = UniqueArray<UInt8>

        fileprivate var storage: ReaderStorage

        @_lifetime(borrow scope)
        fileprivate init(storage: consuming sending ReaderStorage, scope: borrowing Scope) {
            self.storage = storage
        }

        #if UnstableHTTPDatagrams
        /// Claim the stream's negotiated datagram input once, if available.
        public mutating func takeDatagramReader() async -> sending NIOHTTPServer.DatagramReader? {
            await self.storage.takeDatagramReader()
        }
        #endif

        /// Replaces the caller's buffer with one chunk. Only a nonterminal read returns a reader.
        /// A nil result carries no bytes. The next read can reuse the previous buffer's capacity.
        @_lifetime(copy self)
        public consuming func read(into buffer: inout Buffer) async throws -> UpgradedReader? {
            var reader = self
            guard try await reader.storage.read(into: &buffer) else { return nil }
            return reader
        }
    }

    fileprivate struct ReaderStorage: ~Copyable {
        private var iterator: NIOAsyncChannelInboundStream<HTTPRequestPart>.AsyncIterator

        #if UnstableHTTPDatagrams
        var datagrams: EventLoopFuture<HTTP3UnreliableDatagramStream>?

        /// Claim the stream's negotiated datagram input once, if available.
        public mutating func takeDatagramReader() async -> sending NIOHTTPServer.DatagramReader? {
            guard self.control.canRead, let future = self.datagrams.take(),
                let stream = try? await future.get(), self.control.canRead
            else { return nil }
            return NIOHTTPServer.DatagramReader(iterator: stream.inbound.makeAsyncIterator(), control: self.control)
        }
        #endif

        let control: TunnelControl

        init(
            iterator: consuming Disconnected<Reader.Iterator>,
            control: TunnelControl
        ) {
            self.control = control
            self.iterator = iterator.take()
        }

        mutating func read(into buffer: inout UpgradedReader.Buffer) async throws -> Bool {
            guard self.control.canRead else { throw ChannelError.ioOnClosedChannel }
            buffer.removeAll()
            let part = try await self.iterator.next(isolation: #isolation)
            if part == nil, Task.isCancelled { throw CancellationError() }
            switch part {
            case .body(let bytes):
                buffer.reserveCapacity(bytes.readableBytes)
                buffer.append(copying: bytes.readableBytesUInt8Span)
                return true
            case .end, .none:
                // A transport close can end the iterator before it delivers the framing error.
                if self.control.receivedTrailers { throw ProtocolSwitchError.unexpectedTrailers }
                return false
            case .head:
                throw ProtocolSwitchError.unexpectedRequestHead
            }
        }
    }

    /// Writes the bytes of an exchange that has switched to another protocol.
    ///
    /// Finishing sends EOF in this direction. The reader can still receive the peer's remaining bytes.
    public struct UpgradedWriter: CallerAsyncWriter, ~Copyable, ~Escapable {
        public typealias WriteFailure = any Error
        public typealias FinalElement = Void
        public typealias WriteElement = UInt8

        private let writer: NIOAsyncChannelOutboundWriter<HTTPResponsePart>

        fileprivate let control: TunnelControl

        #if UnstableHTTPDatagrams
        var datagrams: EventLoopFuture<HTTP3UnreliableDatagramStream>?

        /// Claim the stream's negotiated datagram output once, if available.
        public mutating func takeDatagramWriter() async -> sending NIOHTTPServer.DatagramWriter? {
            guard self.control.canRead, let future = self.datagrams.take(),
                let stream = try? await future.get(), self.control.canRead
            else { return nil }
            return NIOHTTPServer.DatagramWriter(unreliableStream: stream, control: self.control)
        }
        #endif

        @_lifetime(borrow scope)
        fileprivate init(
            writer: NIOAsyncChannelOutboundWriter<HTTPResponsePart>,
            control: TunnelControl,
            scope: borrowing Scope
        ) {
            self.control = control
            self.writer = writer
        }

        public mutating func write<Buffer: RangeReplaceableContainer<WriteElement> & ~Copyable>(
            buffer: inout Buffer
        ) async throws where Buffer.Element: ~Copyable {
            try self.control.checkOpen()
            try await self.writer.write(.body(ByteBuffer(draining: &buffer)))
        }

        /// Finish sending while keeping input available. If an HTTP/3 peer has already
        /// stopped receiving, there is no EOF left to write. Sending data still fails.
        @_lifetime(copy self)
        public consuming func finish() async throws -> UpgradeCompletion<Void> {
            try await self.control.finish(self.writer)
            return UpgradeCompletion(self, ())
        }

        @_lifetime(copy self)
        public consuming func finish<Buffer: RangeReplaceableContainer<WriteElement> & ~Copyable>(
            buffer: inout Buffer
        ) async throws -> UpgradeCompletion<Void> where Buffer.Element: ~Copyable {
            if !buffer.isEmpty {
                try self.control.checkOpen()
                try await self.writer.write(.body(ByteBuffer(draining: &buffer)))
            }
            return try await self.finish()
        }

        /// Delegate output to a consuming operation such as a generic CallerAsyncWriter algorithm.
        /// On success send EOF if the operation hasn't already done so. Input remains available.
        /// The result is bound to this switch, even if the algorithm returns Void.
        @_lifetime(copy self)
        public consuming func finish<Result>(
            using operation: (consuming sending UpgradedWriter) async throws -> Result
        ) async throws -> UpgradeCompletion<Result> {
            let scope = Scope()
            #if UnstableHTTPDatagrams
            var output = UpgradedWriter(writer: self.writer, control: self.control, scope: scope)
            output.datagrams = self.datagrams
            #else
            let output = UpgradedWriter(writer: self.writer, control: self.control, scope: scope)
            #endif
            let result = try await operation(output)
            try await self.control.finish(self.writer)
            return UpgradeCompletion(self, result)
        }

        /// Protocol witness for CallerAsyncWriter. Use finish(using:) when a generic algorithm
        /// consumes the writer and finishes through this witness.
        public consuming func finish<Buffer: RangeReplaceableContainer<WriteElement> & ~Copyable>(
            buffer: inout Buffer,
            finalElement: consuming Void
        ) async throws where Buffer.Element: ~Copyable {
            _ = try await self.finish(buffer: &buffer)
        }

        /// Ends the whole exchange in order while the switch closure can continue running.
        ///
        /// Call this once the protocol is done reading. The server stops accepting reads, finishes output and
        /// closes the HTTP/1.1 connection or waits for the peer's HTTP/2 or HTTP/3 stream end. The teardown
        /// timeout covers the final write and the wait. An earlier shutdown deadline still applies.
        /// To keep reading after sending EOF, use `finish(buffer:)` instead.
        @_lifetime(copy self)
        public consuming func finishExchange(
            reader: consuming sending UpgradedReader
        ) async throws -> UpgradeCompletion<Void> {
            guard reader.storage.control === self.control else { throw ProtocolSwitchError.requestStreamUnavailable }
            try await self.control.finishExchange(self.writer)
            return UpgradeCompletion(self, ())
        }

        /// Consumes both halves and runs one structured child per direction alongside `body`.
        /// Returning from `write` half-closes output immediately, leaving `read` free to continue.
        /// Returning from both starts bounded teardown even if `body` is still working. Throwing interrupts the other direction.
        /// The group is available to run protocol timers and other work scoped to this exchange.
        @_lifetime(copy self)
        public consuming func withConcurrentIO<Result>(
            reader: consuming sending UpgradedReader,
            read: @escaping @Sendable (consuming UpgradedReader) async throws -> Void,
            write: @escaping @Sendable (inout UpgradedWriter) async throws -> Void,
            _ body: (inout ThrowingDiscardingTaskGroup<any Error>) async throws -> Result
        ) async throws -> UpgradeCompletion<Result> {
            guard reader.storage.control === self.control else { throw ProtocolSwitchError.requestStreamUnavailable }
            let result = try await self.runConcurrentIO(reader: reader, read: read, write: write, body)
            return UpgradeCompletion(self, result)
        }

        // End the task group's borrow of the writer before consuming it for the completion.
        private borrowing func runConcurrentIO<Result>(
            reader: consuming sending UpgradedReader,
            read: @escaping @Sendable (consuming UpgradedReader) async throws -> Void,
            write: @escaping @Sendable (inout UpgradedWriter) async throws -> Void,
            _ body: (inout ThrowingDiscardingTaskGroup<any Error>) async throws -> Result
        ) async throws -> Result {
            // Only the server transfers the iterator. Each public view is bound to its own child task.
            let storage = Mutex<ReaderStorage?>(reader.storage)
            let control = self.control
            let writer = self.writer
            #if UnstableHTTPDatagrams
            let datagrams = self.datagrams
            #endif
            let readerDone = AsyncStream<Void>.makeStream()
            let finished = AsyncStream<Void>.makeStream()
            return try await withThrowingDiscardingTaskGroup(returning: Result.self) { group in
                group.addTask {
                    defer { readerDone.continuation.finish() }
                    let token = Scope()
                    let input = UpgradedReader(storage: storage.withLock { $0.take()! }, scope: token)
                    do {
                        try await read(input)
                        control.directionFinished()
                    } catch {
                        control.abort(internalDeadline: true)
                        throw error
                    }
                }
                group.addTask {
                    defer { finished.continuation.finish() }
                    let token = Scope()
                    var output = UpgradedWriter(writer: writer, control: control, scope: token)
                    #if UnstableHTTPDatagrams
                    output.datagrams = datagrams
                    #endif
                    do {
                        try await write(&output)
                        try Task.checkCancellation()
                        control.directionFinished()
                        try await control.finish(writer)
                        for await _ in readerDone.stream {}
                        try Task.checkCancellation()
                        try await control.finishExchange(writer)
                    } catch {
                        control.abort(internalDeadline: true)
                        throw error
                    }
                }
                defer { group.cancelAll() }
                let result = try await body(&group)
                for await _ in finished.stream {}
                return result
            }
        }

        /// Tears the exchange down now, instead of ending it in order as `finish` does: the connection is closed
        /// over HTTP/1.1, and the stream is reset over HTTP/2 and HTTP/3.
        ///
        /// Like `finishExchange(reader:)`, this consumes both directions. A protocol running its
        /// directions concurrently can interrupt a blocked operation by throwing from a sibling.
        public consuming func abort(reader: consuming sending UpgradedReader) throws -> Never {
            guard reader.storage.control === self.control else { throw ProtocolSwitchError.requestStreamUnavailable }
            self.control.abort(internalDeadline: false)
            throw CancellationError()
        }
    }
}

@available(*, unavailable)
extension NIOHTTPServer.UpgradedReader: Sendable {}

@available(*, unavailable)
extension NIOHTTPServer.UpgradedWriter: Sendable {}

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer.ResponseSender {
    /// Original offer for validating protocol-specific handshake fields at commit time.
    /// This is available before the sender is consumed, including from another module.
    public var protocolSwitchRequest: (request: HTTPRequest, version: NIOHTTPServer.HTTPVersion)? {
        self.protocolSwitch.map { ($0.request, $0.version) }
    }

    /// Accepts a request to switch protocols, and runs `body` with the raw byte stream of the new protocol.
    ///
    /// How a client asks for the switch, and how the server agrees to it, depends on the HTTP version:
    ///
    /// - Over HTTP/1.1 the request carries `Upgrade`, and `response` must be `101 Switching Protocols`. Once it is
    ///   sent the whole connection belongs to the new protocol and closes during teardown.
    /// - Over HTTP/2 and HTTP/3 the request is a `CONNECT` (an Extended CONNECT when it names a protocol), and
    ///   the response must have a successful status. On return the server finishes the local direction
    ///   if still open and waits for stream termination up to the teardown deadline.
    ///
    /// Every successful path returns the completion of `finish()`, `finish(buffer:)`, `finish(using:)`,
    /// `finishExchange(reader:)` or `withConcurrentIO`. To pass the writer to a consuming generic
    /// algorithm, call it inside `finish(using:)`. Use `returning(_:)` to supply a result after half-close.
    /// Neither stream can escape the closure. Use `withConcurrentIO` for a task per direction.
    /// Finishing only the writer leaves reads available. Calling
    /// `finishExchange(reader:)` starts orderly teardown early. Returning from the closure joins that teardown.
    ///
    /// After a switch the HTTP request and keep-alive timeouts no longer bound the active protocol.
    /// The teardown timeout only applies once teardown begins. A protocol that needs an active deadline
    /// can use child tasks and cancel pending reads or writes when the deadline expires.
    ///
    /// Throwing from the closure or cancelling the calling task closes the HTTP/1.1 connection
    /// or resets the HTTP/2 or HTTP/3 stream.
    ///
    /// - Parameters:
    ///   - response: The response that accepts the switch, including any fields the new protocol requires.
    ///   - reader: The request's reader. On HTTP/1.1 at most 16 KiB of unread request body is discarded.
    ///   - teardownTimeout: Bounds the final write and wait for peer FIN. Starts when both concurrent
    ///     operations have returned, when `finishExchange(reader:)` is called or when the switch
    ///     closure returns, whichever comes first. A half-close alone leaves the reader unbounded.
    ///   - body: The closure that speaks the new protocol. Throwing from it aborts the exchange.
    /// - Throws: ``ProtocolSwitchError`` if the request did not ask to switch or `response` does not accept it, or
    ///   whatever `body` throws.
    public consuming func switchProtocols(
        _ response: HTTPResponse,
        reader: consuming sending NIOHTTPServer.Reader,
        teardownTimeout: Duration = .seconds(5),
        _ body:
            @_lifetime(copy writer) (
                _ reader: consuming sending NIOHTTPServer.UpgradedReader,
                _ writer: consuming sending NIOHTTPServer.UpgradedWriter
            ) async throws -> NIOHTTPServer.UpgradeCompletion<Void>
    ) async throws {
        try await self.performSwitch(response, reader: reader, teardownTimeout: teardownTimeout) { input, output in
            try await body(input, output)
        }
    }

    /// Switch protocols and return an application value carried by the writer completion.
    public consuming func switchProtocols<Result>(
        _ response: HTTPResponse,
        reader: consuming sending NIOHTTPServer.Reader,
        teardownTimeout: Duration = .seconds(5),
        _ body:
            @_lifetime(copy writer) (
                _ reader: consuming sending NIOHTTPServer.UpgradedReader,
                _ writer: consuming sending NIOHTTPServer.UpgradedWriter
            ) async throws -> NIOHTTPServer.UpgradeCompletion<Result>
    ) async throws -> Result {
        try await self.performSwitch(response, reader: reader, teardownTimeout: teardownTimeout, body)
    }

    private consuming func performSwitch<Result>(
        _ response: HTTPResponse,
        reader: consuming sending NIOHTTPServer.Reader,
        teardownTimeout: Duration = .seconds(5),
        _ body:
            @_lifetime(copy writer) (
                _ reader: consuming sending NIOHTTPServer.UpgradedReader,
                _ writer: consuming sending NIOHTTPServer.UpgradedWriter
            ) async throws -> NIOHTTPServer.UpgradeCompletion<Result>
    ) async throws -> Result {
        guard let context = self.protocolSwitch else {
            throw ProtocolSwitchError.requestDidNotAskToSwitch
        }

        guard response.headerFields[.contentLength] == nil, response.headerFields[.transferEncoding] == nil,
            teardownTimeout > .zero
        else { throw ProtocolSwitchError.invalidHandshake }
        #if UnstableHTTPDatagrams
        let datagramInput = reader.datagramStreamFuture
        let datagramOutput = self.datagramStreamFuture
        #endif
        var transferred: Disconnected<NIOHTTPServer.Reader.Iterator>?
        switch context.kind {
        case .http1Upgrade:
            guard response.status == .switchingProtocols else {
                throw ProtocolSwitchError.invalidResponseStatus
            }
            guard let selected = response.headerFields[.upgrade],
                context.request.offersUpgrade(selected),
                response.headerFields[.connection].containsToken("upgrade"),
                !response.headerFields[.connection].containsToken("close")
            else { throw ProtocolSwitchError.invalidHandshake }
            if !self.sentContinue, context.request.headerFields[.expect].containsToken("100-continue") {
                try await self.writer.write(.head(HTTPResponse(status: .continue)))
            }
            // The request has to be over before the connection changes hands. A handler that already read it to
            // the end has released the iterator back to the exchange, so that is the other place to find it.
            if let relinquished = try await reader.relinquishIterator(waitingForRequestEnd: true) {
                transferred = consume relinquished
            } else if let released = self.exchangeState.takeRequestIterator() {
                transferred = Disconnected(value: released)
            } else {
                throw ProtocolSwitchError.requestStreamUnavailable
            }

        case .connectStream:
            guard response.status.kind == .successful else {
                throw ProtocolSwitchError.invalidResponseStatus
            }
            guard response.headerFields[.connection] == nil, response.headerFields[.upgrade] == nil,
                response.headerFields[HTTPField.Name("keep-alive")!] == nil,
                response.headerFields[HTTPField.Name("proxy-connection")!] == nil,
                response.headerFields[.te] == nil
            else { throw ProtocolSwitchError.invalidHandshake }
            // A CONNECT stream has no request body to wait for: what follows the head is already the tunnel.
            guard let relinquished = try await reader.relinquishIterator(waitingForRequestEnd: false) else {
                throw ProtocolSwitchError.requestStreamUnavailable
            }
            transferred = consume relinquished
        }

        let control = NIOHTTPServer.TunnelControl(context: context, teardownTimeout: teardownTimeout)
        if case .connectStream = context.kind {
            // A stream may already be half closed locally when the last inbound frame arrives. Its
            // closeFuture alone cannot distinguish malformed trailers from a clean transport finish.
            try await context.channel.eventLoop.submit { [weak control] in
                let monitor = try context.channel.pipeline.syncOperations.handler(type: ClientClosedMonitor.self)
                monitor.onInvalidTrailers = { [weak control] in control?.receivedInvalidTrailers() }
                #if HTTP3
                if context.version == .http3 {
                    monitor.onOutputClosed = { [weak control] in control?.outputClosed() }
                }
                #endif
            }.get()
        }
        // Over HTTP/1.1 this write is what makes `HTTP1ProtocolSwitchHandler` swap the pipeline over. Everything
        // written after it is ordered behind it, so it is bytes of the new protocol by the time it gets there.
        try await self.writer.write(.head(response))

        let writer = self.writer
        // Once accepted, only the tunnel can end this exchange. The HTTP error path must
        // never send a second response or reset a stream already closed by the tunnel.
        self.exchangeState.recordEnd()
        defer { control.release() }
        return try await withTaskCancellationHandler {
            try await withGracefulShutdownHandler {
                do {
                    let scope = NIOHTTPServer.Scope()
                    let iterator = transferred.take()!
                    #if UnstableHTTPDatagrams
                    var storage = NIOHTTPServer.ReaderStorage(iterator: iterator, control: control)
                    storage.datagrams = datagramInput
                    var output = NIOHTTPServer.UpgradedWriter(writer: writer, control: control, scope: scope)
                    output.datagrams = datagramOutput
                    #else
                    let storage = NIOHTTPServer.ReaderStorage(iterator: iterator, control: control)
                    let output = NIOHTTPServer.UpgradedWriter(writer: writer, control: control, scope: scope)
                    #endif
                    let input = NIOHTTPServer.UpgradedReader(storage: storage, scope: scope)
                    let completion = try await body(input, output)
                    guard completion.control === control else { throw ProtocolSwitchError.requestStreamUnavailable }
                    try await control.finishExchange(writer)
                    return completion.value
                } catch {
                    control.abort(internalDeadline: true)
                    throw error
                }
            } onGracefulShutdown: {
                if let limit = context.shutdownTimeout {
                    control.limitLifetime(to: limit)
                }
            }
        } onCancel: {
            control.abort(internalDeadline: true)
        }
    }
}
