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

public import NIOHTTPServer

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer {
    /// A raw DEFLATE codec for RFC 7692. Both directions negotiate no context takeover,
    /// so every message is independent and concurrent sends need no shared compressor.
    public struct WebSocketPerMessageDeflate: Sendable {
        let compress: @Sendable ([UInt8], Int) throws -> [UInt8]
        let decompress: @Sendable ([UInt8], Int) throws -> [UInt8]

        /// - Parameters:
        ///   - compress: Compress one message with the supplied window bits (9...15), omitting
        ///     the final four sync-flush bytes.
        ///   - decompress: Decode one message, restoring the sync-flush bytes. Stop at the
        ///     supplied output limit and throw WebSocketError.messageTooBig if it is exceeded.
        public init(
            compress: @escaping @Sendable ([UInt8], Int) throws -> [UInt8],
            decompress: @escaping @Sendable ([UInt8], Int) throws -> [UInt8]
        ) {
            self.compress = compress
            self.decompress = decompress
        }
    }
}

/// The first compatible offer wins. Unknown or repeated parameters invalidate only that offer.
struct WebSocketDeflateOffer: Hashable, Sendable {
    let serverWindow: Int?

    var response: String {
        var value = "permessage-deflate; server_no_context_takeover; client_no_context_takeover"
        if let serverWindow { value += "; server_max_window_bits=\(serverWindow)" }
        return value
    }

    static func negotiate(_ fields: [String]) -> Self? {
        for field in fields {
            // A comma in another extension's quoted parameter is not an offer boundary.
            var quoted = false
            var escaped = false
            var start = field.startIndex
            for index in field.indices {
                let c = field[index]
                if escaped {
                    escaped = false
                } else if quoted && c == "\\" {
                    escaped = true
                } else if c == "\"" {
                    quoted.toggle()
                } else if !quoted && c == "," {
                    if let offer = Self(field[start..<index]) { return offer }
                    start = field.index(after: index)
                }
            }
            if !quoted, let offer = Self(field[start...]) { return offer }
        }
        return nil
    }

    private init?(_ offer: Substring) {
        let parts = offer.split(separator: ";", omittingEmptySubsequences: false)
        guard parts.first?.trimOWS == "permessage-deflate" else { return nil }
        var seen: Set<Substring> = []
        var window: Int?
        for part in parts.dropFirst() {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = pair[0].trimOWS
            guard seen.insert(key).inserted else { return nil }
            switch key {
            case "server_no_context_takeover", "client_no_context_takeover":
                guard pair.count == 1 else { return nil }
            case "client_max_window_bits" where pair.count == 1:
                continue
            case "server_max_window_bits", "client_max_window_bits":
                guard pair.count == 2 else { return nil }
                var value = pair[1].trimOWS
                if value.first == "\"", value.last == "\"" { value = value.dropFirst().dropLast() }
                guard let bits = Int(value), (8...15).contains(bits), String(bits) == value else { return nil }
                // We do not constrain the client's window. zlib's raw encoder requires at least 9.
                if key == "server_max_window_bits" {
                    guard bits >= 9 else { return nil }
                    window = bits
                }
            default:
                return nil
            }
        }
        self.serverWindow = window
    }
}

extension Substring {
    fileprivate var trimOWS: Substring {
        var result = self
        while result.first == " " || result.first == "\t" { result.removeFirst() }
        while result.last == " " || result.last == "\t" { result.removeLast() }
        return result
    }
}
