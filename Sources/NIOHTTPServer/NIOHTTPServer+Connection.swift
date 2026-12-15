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
import NIOHTTP2
import NIOHTTPTypes

#if HTTP3
import NIOHTTP3
import NIOQUIC
#endif

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer {
    /// An active HTTP server connection.
    ///
    /// Call ``handleRequests(handler:)-(Handler)`` on the connection to run the request loop, which continues until
    /// the peer closes the connection, the server shuts down, the connection is closed through its ``lifecycle``, or
    /// an error occurs. Returning without calling ``handleRequests(handler:)-(Handler)`` closes the connection and its
    /// underlying channel on scope exit.
    ///
    /// Connection-scoped data is exposed on the accompanying ``ConnectionContext`` passed alongside the connection.
    /// To shut this connection down while it is being served, for example in response to something a request handler
    /// decided, take its ``lifecycle`` before calling ``handleRequests(handler:)-(Handler)`` and use it from a task
    /// that runs alongside the request loop.
    public struct Connection: ~Copyable, Sendable {
        /// Per-protocol state.
        ///
        /// - `http1_1` carries the request channel plus its already-running inbound stream and outbound writer (the
        ///   dispatcher owns the channel and drives `executeThenClose`, so the writer is finished cleanly even if the
        ///   connection handler returns without calling ``handleRequests(handler:)``).
        /// - `http2` carries the connection channel and stream multiplexer.
        /// - `http3` carries an ``HTTP3ServerConnection`` and the QUIC connection channel.
        enum HTTPProtocol: Sendable {
            case http1_1(
                channel: any Channel,
                inbound: NIOAsyncChannelInboundStream<HTTPRequestPart>,
                outbound: NIOAsyncChannelOutboundWriter<HTTPResponsePart>,
                clientClosed: AsyncStream<Void>
            )

            case http2(
                connectionChannel: any Channel,
                multiplexer: NIOHTTP2Handler.AsyncStreamMultiplexer<HTTPRequestChannelAndCancellationSignal>
            )

            #if HTTP3
            case http3(connection: HTTP3ServerConnection<NIOHTTPServer.HTTP3Stream>, connectionChannel: any Channel)
            #endif
        }

        let server: NIOHTTPServer
        let context: ConnectionContext
        let httpProtocol: HTTPProtocol

        /// Control the lifecycle of this connection, such as shutting it down gracefully, or closing it outright.
        ///
        /// Take this handle before calling ``handleRequests(handler:)-(Handler)`` to be able to use it from another
        /// task while the request loop runs.
        public let lifecycle: Lifecycle

        init(server: NIOHTTPServer, context: ConnectionContext, httpProtocol: HTTPProtocol) {
            self.server = server
            self.context = context
            self.httpProtocol = httpProtocol
            self.lifecycle = Lifecycle(channel: httpProtocol.connectionChannel)
        }

        /// Run the request loop on this connection until it terminates.
        ///
        /// Each request received on this connection is dispatched to `handler`. The
        /// loop returns when the peer closes the connection, the server shuts down,
        /// the connection is closed through its ``lifecycle``, or an error occurs.
        ///
        /// A handler reports a failure by throwing. The error is not propagated out of this method: it aborts the
        /// exchange carrying that request on the wire, closing the connection over HTTP/1.1, or resetting the stream
        /// over HTTP/2 and HTTP/3. Conform the error to ``HTTPServerHTTP2StreamResetErrorConvertible`` and
        /// ``HTTPServerHTTP3StreamResetErrorConvertible`` as appropriate to choose the protocol error codes; see
        /// ``NIOHTTPServer/serve(handler:)`` for the full description.
        public consuming func handleRequests<Handler: HTTPServerRequestHandler>(
            handler: Handler
        ) async
        where
            Handler.RequestContext == NIOHTTPServer.RequestContext,
            Handler.Reader == NIOHTTPServer.Reader,
            Handler.ResponseSender == NIOHTTPServer.ResponseSender
        {
            let server = self.server
            let context = self.context
            switch self.httpProtocol {
            case .http1_1(let channel, let inbound, let outbound, let clientClosed):
                await server.handleHTTP1RequestLoop(
                    channel: channel,
                    inbound: inbound,
                    outbound: outbound,
                    handler: handler,
                    context: context,
                    signalledBy: clientClosed
                )

            case .http2(let connectionChannel, let multiplexer):
                await server.handleHTTP2Connection(
                    connectionChannel: connectionChannel,
                    multiplexer: multiplexer,
                    handler: handler,
                    context: context
                )

            #if HTTP3
            case .http3(let connection, _):
                await server.handleHTTP3Connection(connection: connection, handler: handler, context: context)
            #endif
            }
        }

        /// Convenience overload accepting a closure instead of a
        /// ``HTTPServerRequestHandler`` conformance.
        ///
        /// Throwing from the closure aborts the exchange carrying that request on the wire rather than propagating the
        /// error; see ``handleRequests(handler:)``.
        ///
        /// ```swift
        /// try await server.serve { connection, context in
        ///     try await connection.handleRequests { request, requestContext, reader, responseSender in
        ///         var body = UniqueArray<UInt8>(copying: "Hello, World!".utf8)
        ///         try await responseSender.sendAndFinish(.init(status: .ok), buffer: &body)
        ///     }
        /// }
        /// ```
        public consuming func handleRequests(
            handler:
                @Sendable @escaping (
                    _ request: HTTPRequest,
                    _ requestContext: consuming NIOHTTPServer.RequestContext,
                    _ reader: consuming sending NIOHTTPServer.Reader,
                    _ responseSender: consuming sending NIOHTTPServer.ResponseSender
                ) async throws -> Void
        ) async {
            await self.handleRequests(
                handler: HTTPServerClosureRequestHandler<
                    NIOHTTPServer.RequestContext,
                    NIOHTTPServer.Reader,
                    NIOHTTPServer.ResponseSender
                >(handler: handler)
            )
        }
    }
}
