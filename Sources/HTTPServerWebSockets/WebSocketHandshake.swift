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

import Crypto
import HTTPAPIs
public import NIOHTTPServer

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer {
    /// A request to open a WebSocket, in whichever form the HTTP version in use gives it.
    ///
    /// A client asks for a WebSocket differently on each HTTP version: a `GET` carrying `Upgrade: websocket` over
    /// HTTP/1.1 (RFC 6455), and an Extended CONNECT naming the `websocket` protocol over HTTP/2 (RFC 8441) and
    /// HTTP/3 (RFC 9220). This type recognises all of them, and builds the response that accepts each one, so a
    /// handler does not need to care which it was given.
    ///
    /// ```swift
    /// guard let upgrade = NIOHTTPServer.WebSocketUpgradeRequest(request, httpVersion: requestContext.httpVersion)
    /// else {
    ///     return try await responseSender.sendAndFinish(HTTPResponse(status: .badRequest), buffer: &empty)
    /// }
    /// try await responseSender.acceptWebSocketUpgrade(upgrade, reader: reader) { inbound, outbound in
    ///     try await inbound.forEachMessage { message in
    ///         try await outbound.send(message)
    ///     }
    /// }
    /// ```
    public struct WebSocketUpgradeRequest: Sendable, Hashable {
        enum Handshake: Sendable, Hashable {
            /// An HTTP/1.1 upgrade. The accept key is derived from the client's `Sec-WebSocket-Key`.
            case http1Upgrade(acceptKey: String)
            /// An Extended CONNECT on an HTTP/2 or HTTP/3 stream, which has no key exchange.
            case extendedConnect
        }

        let handshake: Handshake
        let deflateOffer: WebSocketDeflateOffer?

        /// The subprotocols the client offered in `Sec-WebSocket-Protocol`, most preferred first.
        public let subprotocols: [String]

        /// Recognises a request to open a WebSocket.
        ///
        /// - Parameters:
        ///   - request: The request head.
        ///   - httpVersion: The HTTP version the request arrived on, which decides the form the handshake takes.
        /// - Returns: `nil` if the request is not a well-formed WebSocket handshake for that HTTP version.
        public init?(_ request: HTTPRequest, httpVersion: NIOHTTPServer.HTTPVersion) {
            guard request.headerFields[.secWebSocketVersion] == "13",
                request.authority?.isEmpty == false, request.path?.isEmpty == false,
                request.headerFields[.transferEncoding] == nil,
                (request.headerFields[.contentLength] ?? "0") == "0"
            else { return nil }

            let isHTTP1: Bool
            switch httpVersion {
            case .plaintextHTTP1_1, .http1_1:
                isHTTP1 = true
            case .http2:
                isHTTP1 = false
            #if HTTP3
            case .http3:
                isHTTP1 = false
            #endif
            }

            if isHTTP1 {
                guard
                    request.method == .get,
                    request.headerFields[.connection].containsToken("upgrade"),
                    request.headerFields[.upgrade].containsToken("websocket"),
                    let key = request.headerFields[.secWebSocketKey]?.trimmingASCIIWhitespace(),
                    request.headerFields[values: .secWebSocketKey].count == 1,
                    key.utf8.count == 24, let nonce = Data(base64Encoded: String(key)),
                    nonce.count == 16, nonce.base64EncodedString() == key
                else {
                    return nil
                }
                self.handshake = .http1Upgrade(acceptKey: WebSocketAcceptKey.make(forKey: String(key)))
            } else {
                guard request.method == .connect, request.extendedConnectProtocol == "websocket",
                    request.scheme == "https" || request.scheme == "http",
                    request.headerFields[.connection] == nil, request.headerFields[.upgrade] == nil
                else {
                    return nil
                }
                self.handshake = .extendedConnect
            }

            let offers =
                request.headerFields[values: .secWebSocketProtocol]
                .flatMap { $0.split(separator: ",") }
                .map { String($0).trimmingASCIIWhitespace() }
                .filter { !$0.isEmpty }
                .map { String($0) }
            guard offers.allSatisfy({ HTTPField.Name($0) != nil }),
                Set(offers).count == offers.count,
                !offers.isEmpty || request.headerFields[.secWebSocketProtocol] == nil
            else { return nil }
            self.subprotocols = offers
            do {
                self.deflateOffer = try WebSocketDeflateOffer.negotiate(
                    request.headerFields[values: .secWebSocketExtensions]
                )
            } catch {
                return nil
            }
        }

        /// The response that accepts this request.
        ///
        /// - Parameters:
        ///   - subprotocol: The subprotocol to speak, which must be one of ``subprotocols``, or `nil` for none.
        ///   - additionalFields: Any further fields to send with the response, such as cookies.
        ///   - configuration: The same configuration that will be used to accept the upgrade.
        public func response(
            subprotocol: String? = nil,
            additionalFields: HTTPFields = [:],
            configuration: WebSocketConfiguration = .init()
        ) -> HTTPResponse {
            var response: HTTPResponse
            switch self.handshake {
            case .http1Upgrade(let acceptKey):
                response = HTTPResponse(status: .switchingProtocols, headerFields: additionalFields)
                response.headerFields[.upgrade] = "websocket"
                response.headerFields[.connection] = "Upgrade"
                response.headerFields[.secWebSocketAccept] = acceptKey

            case .extendedConnect:
                response = HTTPResponse(status: .ok, headerFields: additionalFields)
            }
            if let subprotocol {
                response.headerFields[.secWebSocketProtocol] = subprotocol
            }
            response.headerFields[.secWebSocketExtensions] =
                configuration.perMessageDeflate == nil ? nil : self.deflateOffer?.response
            return response
        }
    }
}

/// Derives `Sec-WebSocket-Accept` from `Sec-WebSocket-Key` (RFC 6455 § 4.2.2).
enum WebSocketAcceptKey {
    private static let magic = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    static func make(forKey key: String) -> String {
        Data(Insecure.SHA1.hash(data: Data((key + Self.magic).utf8))).base64EncodedString()
    }
}

extension String {
    /// The string without leading and trailing spaces and tabs, the only whitespace an HTTP field value may carry.
    fileprivate func trimmingASCIIWhitespace() -> Substring {
        var view = self[...]
        while let first = view.first, first == " " || first == "\t" { view.removeFirst() }
        while let last = view.last, last == " " || last == "\t" { view.removeLast() }
        return view
    }
}

extension String? {
    /// Whether this field value lists `token`, compared without regard to case.
    fileprivate func containsToken(_ token: String) -> Bool {
        guard let self else { return false }
        return self.split(separator: ",").contains { String($0).trimmingASCIIWhitespace().lowercased() == token }
    }
}
