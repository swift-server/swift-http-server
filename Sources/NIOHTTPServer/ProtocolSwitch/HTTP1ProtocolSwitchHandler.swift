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
import NIOHTTP1
import NIOHTTPTypes
import NIOHTTPTypesHTTP1

/// Turns an HTTP/1.1 connection into a raw byte tunnel when the server answers `101 Switching Protocols`.
///
/// The handler sits directly behind `HTTP1ToHTTPServerCodec` and passes everything through untouched until it sees
/// the 101 on its way out. At that point, in the same event loop turn, it removes NIO's HTTP/1.1 handlers and swaps
/// itself for an ``HTTP1TunnelHandler``, which presents the connection's raw bytes as request and response *body*
/// parts. Everything behind this handler (the keep-alive and timeout handlers, and the `NIOAsyncChannel` the request
/// loop reads from) therefore keeps seeing the types it was built for, which is what lets a request handler that is
/// already running carry on with the reader and writer it holds: HTTP/1.1 ends up looking exactly like an Extended
/// CONNECT stream on HTTP/2 or HTTP/3.
///
/// The swap is safe to do this late because NIO's request decoder stops parsing as soon as it has seen a request that
/// asks to upgrade, so no bytes of the new protocol are ever misread as HTTP.
@available(anyAppleOS 27.0, *)
final class HTTP1ProtocolSwitchHandler: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPRequestPart
    typealias InboundOut = HTTPRequestPart
    typealias OutboundIn = HTTPResponsePart
    typealias OutboundOut = HTTPResponsePart

    /// Whether the request currently being served asked to switch protocols.
    private var requestAskedToSwitch = false

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if case .head(let request) = self.unwrapInboundIn(data) {
            self.requestAskedToSwitch = request.asksToSwitchProtocolsOverHTTP1
        }
        context.fireChannelRead(data)
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        guard case .head(let response) = self.unwrapOutboundIn(data), response.status == .switchingProtocols else {
            context.write(data, promise: promise)
            return
        }

        guard self.requestAskedToSwitch else {
            // A 101 nobody asked for cannot be honoured, and the connection is unusable as HTTP once it is sent.
            // `ResponseSender.switchProtocols` rules this out before writing, so this is a last line of defence.
            promise?.fail(ProtocolSwitchError.requestDidNotAskToSwitch)
            context.close(promise: nil)
            return
        }

        // The 101 has to be encoded by the HTTP handlers, so it goes out before they do.
        context.write(data, promise: promise)
        self.switchToTunnel(context: context)
    }

    private func switchToTunnel(context: ChannelHandlerContext) {
        let pipeline = context.pipeline.syncOperations

        do {
            // The peer can finish its request direction and still wait for a reply.
            try context.channel.syncOptions?.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            // The typed HTTP handlers between the decoder and this one go first, nearest the socket first. Should
            // `HTTPServerPipelineHandler` be holding any buffered request parts, it delivers them as it leaves, and
            // they still find a correctly typed path through the handlers behind it.
            self.remove(HTTPServerPipelineHandler.self, from: pipeline)
            self.remove(NIOHTTPResponseHeadersValidator.self, from: pipeline)
            self.remove(HTTPServerProtocolErrorHandler.self, from: pipeline)
            self.remove(HTTP1UpgradeVersionFilter.self, from: pipeline)
            self.remove(HTTP1ToHTTPServerCodec.self, from: pipeline)
            self.remove(ConnectionIdleTimeoutHandler.self, from: pipeline)
            self.remove(RequestTimeoutHandler.self, from: pipeline)

            // Nothing typed as HTTP/1.1 can reach this position any more, so the tunnel can take it over.
            try pipeline.addHandler(HTTP1TunnelHandler(), position: .after(self))
            pipeline.removeHandler(self, promise: nil)

            // The encoder is outbound only. The decoder goes last. `ByteToMessageHandler` leaves on the next event
            // loop tick, and anything it forwards then must arrive at the tunnel.
            self.remove(HTTPResponseEncoder.self, from: pipeline)
            self.remove(ByteToMessageHandler<HTTPRequestDecoder>.self, from: pipeline)
        } catch {
            context.fireErrorCaught(error)
            context.close(promise: nil)
        }
    }

    private func remove<Handler: RemovableChannelHandler>(
        _ type: Handler.Type,
        from pipeline: ChannelPipeline.SynchronousOperations
    ) {
        // A handler that is not there (header validation or error handling switched off) has nothing to remove.
        guard let handler = try? pipeline.handler(type: type) else { return }
        pipeline.removeHandler(handler, promise: nil)
    }
}

/// Presents the raw bytes of a switched HTTP/1.1 connection as HTTP body parts.
///
/// Inbound bytes become request `.body` parts and outbound response `.body` parts are written as bytes. The response
/// `.end` half-closes the connection: the server has nothing more to send on a connection that can never carry
/// another request.
@available(anyAppleOS 27.0, *)
final class HTTP1TunnelHandler: ChannelDuplexHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = HTTPRequestPart
    typealias OutboundIn = HTTPResponsePart
    typealias OutboundOut = ByteBuffer

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.fireChannelRead(self.wrapInboundOut(.body(self.unwrapInboundIn(data))))
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        switch self.unwrapOutboundIn(data) {
        case .head:
            // The connection no longer speaks HTTP, so a response head has nowhere to go. The one writer that can
            // still produce one is the abort path, which offers a `500` when a handler throws; dropping it leaves
            // the close that follows as the signal.
            promise?.succeed()

        case .body(let bytes):
            context.write(self.wrapOutboundOut(bytes), promise: promise)

        case .end:
            context.flush()
            context.close(mode: .output, promise: promise)
        }
    }
}

// The HTTPTypes conversion drops the HTTP/1 minor version. Ignore an ineligible
// Upgrade offer here and close after the response because the decoder may have paused.
final class HTTP1UpgradeVersionFilter: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias InboundOut = HTTPServerRequestPart

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .head(var head) = self.unwrapInboundIn(data),
            head.version != .http1_1, head.headers.contains(name: "upgrade")
        else {
            context.fireChannelRead(data)
            return
        }
        head.headers.remove(name: "upgrade")
        head.headers.replaceOrAdd(name: "connection", value: "close")
        context.fireChannelRead(self.wrapInboundOut(.head(head)))
    }
}

extension HTTPRequest {
    /// Whether this HTTP/1.1 request asks to switch to another protocol: an `Upgrade` field naming a protocol, and
    /// `upgrade` listed in `Connection`.
    // Compare the protocol name case-insensitively. Keep any version token exact.
    func offersUpgrade(_ selection: String) -> Bool {
        let parts = selection.trimmingASCIIWhitespace().split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), parts.allSatisfy({ HTTPField.Name(String($0)) != nil }) else {
            return false
        }
        return self.headerFields[.upgrade]?.split(separator: ",").contains { item in
            let offered = String(item).trimmingASCIIWhitespace().split(separator: "/", omittingEmptySubsequences: false)
            return offered.count == parts.count && offered[0].lowercased() == parts[0].lowercased()
                && (parts.count == 1 || offered[1] == parts[1])
        } ?? false
    }

    var asksToSwitchProtocolsOverHTTP1: Bool {
        guard self.headerFields[.upgrade] != nil, let connection = self.headerFields[.connection] else {
            return false
        }
        return connection.utf8.split(separator: UInt8(ascii: ",")).contains { token in
            String(decoding: token, as: UTF8.self).trimmingASCIIWhitespace().lowercased() == "upgrade"
        }
    }
}

extension String {
    /// The string without leading and trailing spaces and tabs, the only whitespace an HTTP field value may carry.
    func trimmingASCIIWhitespace() -> Substring {
        var view = self[...]
        while let first = view.first, first == " " || first == "\t" { view.removeFirst() }
        while let last = view.last, last == " " || last == "\t" { view.removeLast() }
        return view
    }
}

extension String? {
    /// Whether this field value lists `token`, compared without regard to case.
    func containsToken(_ token: String) -> Bool {
        guard let self else { return false }
        return self.split(separator: ",").contains { String($0).trimmingASCIIWhitespace().lowercased() == token }
    }
}
