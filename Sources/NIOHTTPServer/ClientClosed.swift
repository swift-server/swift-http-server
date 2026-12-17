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

import HTTPTypes
import NIOCore
import NIOHTTPTypes

/// This channel handler detects a client going away and yields into a continuation that results in the request handler being
/// cancelled. This allows the request handler to be prevented from doing unnecessary work after the peer has gone away.
final class ClientClosedMonitor: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPRequestPart
    typealias InboundOut = HTTPRequestPart
    typealias OutboundIn = HTTPResponsePart
    typealias OutboundOut = HTTPResponsePart

    private let rejectTrailers: ((ChannelHandlerContext) -> Void)?
    private var isStream: Bool { self.rejectTrailers != nil }
    private var connect = false
    private var accepted = false
    private var sentEnd = false
    private var receivedEnd = false
    private var closingUpgrade = false
    var onInvalidTrailers: (() -> Void)?
    var onOutputClosed: (() -> Void)?

    private let clientClosed: AsyncStream<Void>.Continuation

    init(clientClosed: AsyncStream<Void>.Continuation, rejectTrailers: ((ChannelHandlerContext) -> Void)? = nil) {
        self.rejectTrailers = rejectTrailers
        self.clientClosed = clientClosed
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if self.isStream {
            switch self.unwrapInboundIn(data) {
            case .head(let request): self.connect = request.method == .connect
            case .end(.some) where self.accepted:
                // The codecs distinguish a trailing HEADERS block (even an empty one) from DATA with
                // END_STREAM or a QUIC FIN. Enforce this even if the application has stopped reading.
                self.onInvalidTrailers?()
                self.rejectTrailers?(context)
                context.fireErrorCaught(ProtocolSwitchError.unexpectedTrailers)
                return
            case .end: self.receivedEnd = true
            case .body: break
            }
        }
        context.fireChannelRead(data)
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        if self.connect || !self.isStream {
            switch self.unwrapOutboundIn(data) {
            case .head(let response):
                self.accepted =
                    self.connect ? response.status.kind == .successful : response.status == .switchingProtocols
            case .end: self.sentEnd = self.accepted
            case .body: break
            }
        }
        context.write(data, promise: promise)
    }

    func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
        // The writer can finish an upgraded connection while the handler continues running.
        // A half-close alone still leaves the handler interested in a client disconnect.
        if !self.isStream, self.sentEnd, mode == .all { self.closingUpgrade = true }
        context.close(mode: mode, promise: promise)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        // If the TCP peer finished first, sending our own EOF can make the channel inactive
        // before the explicit close reaches this handler.
        if !self.isStream, case ChannelEvent.inputClosed = event { self.receivedEnd = true }
        // NIOHTTP3 reports STOP_SENDING as outputClosed. For a switched CONNECT the peer
        // can still send data and FIN. Don't cancel the final read when that FIN arrives.
        if self.connect, self.accepted, let onOutputClosed = self.onOutputClosed, case ChannelEvent.outputClosed = event
        {
            self.sentEnd = true
            onOutputClosed()
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        // A completed tunnel also becomes inactive. Cancelling the operation here
        // races its final read and can discard a successful handler result.
        if !self.closingUpgrade && !(self.accepted && self.sentEnd && self.receivedEnd) {
            self.clientClosed.yield()
        }
        context.fireChannelInactive()
    }
}

/// Runs `operation` and cancels it if the client stops waiting for the response first.
///
/// - Note: `operation` is a whole HTTP/1.1 request loop or a whole HTTP/2 or HTTP/3 stream.
func withCancellationWhenClientCloses(
    signalledBy clientClosed: AsyncStream<Void>,
    operation: @escaping @Sendable () async throws -> Void
) async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask {
            try await operation()
        }

        group.addTask {
            for await _ in clientClosed { break }
        }

        try await group.next()

        group.cancelAll()
    }
}
