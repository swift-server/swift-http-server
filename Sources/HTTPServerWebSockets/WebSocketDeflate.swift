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

    /// RFC 6455 §9.1 requires valid syntax for the entire list, including unsupported extensions
    /// and offers following the first usable one. Only a well-formed offer can be declined individually.
    static func negotiate(_ fields: [String]) throws -> Self? {
        var selected: Self?
        var foundExtension = false
        for field in fields {
            // Even a quoted value must unescape to a token. A comma or semicolon inside the quotes
            // would violate that rule and leave an unterminated value when split here.
            for item in field.split(separator: ",") where !item.trimOWS.isEmpty {
                var parts = item.split(separator: ";", omittingEmptySubsequences: false).makeIterator()
                guard let name = parts.next()?.trimOWS, HTTPField.Name(String(name)) != nil else {
                    throw ProtocolSwitchError.invalidHandshake
                }
                foundExtension = true
                var parameters: [(Substring, String?)] = []
                while let part = parts.next() {
                    let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                    let key = pair[0].trimOWS
                    guard HTTPField.Name(String(key)) != nil else { throw ProtocolSwitchError.invalidHandshake }
                    let value = pair.count == 2 ? try Self.parameterValue(pair[1].trimOWS) : nil
                    parameters.append((key, value))
                }
                if selected == nil, name == "permessage-deflate" {
                    selected = Self(parameters)
                }
            }
        }
        guard fields.isEmpty || foundExtension else { throw ProtocolSwitchError.invalidHandshake }
        return selected
    }

    private static func parameterValue(_ raw: Substring) throws -> String {
        let token: String
        if raw.first == "\"" {
            guard raw.count >= 2, raw.last == "\"" else { throw ProtocolSwitchError.invalidHandshake }
            var chars = raw.dropFirst().dropLast().makeIterator()
            var value = ""
            while let c = chars.next() {
                if c == "\\" {
                    guard let escaped = chars.next() else { throw ProtocolSwitchError.invalidHandshake }
                    value.append(escaped)
                } else {
                    value.append(c)
                }
            }
            token = value
        } else {
            token = String(raw)
        }
        guard HTTPField.Name(token) != nil else { throw ProtocolSwitchError.invalidHandshake }
        return token
    }

    private init?(_ parameters: [(Substring, String?)]) {
        var seen: Set<Substring> = []
        var window: Int?
        for (key, value) in parameters {
            guard seen.insert(key).inserted else { return nil }
            switch key {
            case "server_no_context_takeover", "client_no_context_takeover":
                guard value == nil else { return nil }
            case "client_max_window_bits" where value == nil:
                continue
            case "server_max_window_bits", "client_max_window_bits":
                guard let value, let bits = Int(value), (8...15).contains(bits), String(bits) == value else {
                    return nil
                }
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
