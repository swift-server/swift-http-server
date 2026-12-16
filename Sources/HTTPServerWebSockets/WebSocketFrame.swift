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

/// The opcode of a WebSocket frame (RFC 6455 § 5.2).
enum WebSocketOpcode: UInt8, Sendable {
    case continuation = 0x0
    case text = 0x1
    case binary = 0x2
    case close = 0x8
    case ping = 0x9
    case pong = 0xA

    /// Control frames are never fragmented and carry at most 125 bytes.
    var isControl: Bool {
        self.rawValue & 0x8 != 0
    }
}

/// An unmasked frame or part of a data frame, represented using continuation semantics.
struct WebSocketFrame: Sendable {
    var isFinal: Bool
    var compressed: Bool
    var opcode: WebSocketOpcode
    var payload: [UInt8]
}

/// Why a peer's frames could not be accepted, and so which Close code to answer them with.
enum WebSocketFrameViolation: Error, Sendable {
    /// The frame breaks the framing rules. Answered with `1002`.
    case protocolError
    /// The frame, or the message it belongs to, is larger than this endpoint accepts. Answered with `1009`.
    case tooLarge
}

/// Decodes the frames a client sends.
///
/// The decoder is a plain value that is fed bytes and asked for frames, so it knows nothing about where the bytes come
/// from. It decodes as a server: every frame has to be masked (RFC 6455 § 5.1).
@available(anyAppleOS 27.0, *)
struct WebSocketFrameDecoder: Sendable {
    private struct Payload: Sendable {
        let isFinal: Bool
        let compressed: Bool
        let opcode: WebSocketOpcode
        let length: Int
        let mask: (UInt8, UInt8, UInt8, UInt8)
        var offset = 0
    }

    private var pending: Payload?

    /// Bytes received but not yet returned as part of a frame, starting at `readIndex`.
    private var buffer: [UInt8] = []
    private var readIndex = 0

    /// The largest payload a single frame may carry.
    private let maxPayloadSize: Int

    private let allowCompression: Bool

    init(maxPayloadSize: Int, allowCompression: Bool = false) {
        self.maxPayloadSize = maxPayloadSize
        self.allowCompression = allowCompression
    }

    /// Adds bytes read from the peer.
    mutating func append(_ bytes: borrowing Span<UInt8>) {
        // Keep only the undecoded part of a header or control frame.
        if self.readIndex == self.buffer.count {
            self.buffer.removeAll(keepingCapacity: true)
            self.readIndex = 0
        } else if self.readIndex > 0 {
            self.buffer.removeFirst(self.readIndex)
            self.readIndex = 0
        }
        bytes.withUnsafeBufferPointer { pointer in
            unsafe self.buffer.append(contentsOf: pointer)
        }
    }

    /// Returns data as it arrives so invalid text can be rejected before the end of a frame.
    /// Control frames are always returned whole.
    mutating func nextFrame() throws(WebSocketFrameViolation) -> WebSocketFrame? {
        if let pending = self.pending { return self.takePayload(pending) }
        let available = self.buffer.count - self.readIndex
        guard available >= 2 else { return nil }

        let first = self.buffer[self.readIndex]
        let second = self.buffer[self.readIndex + 1]

        // RFC 7692 reserves RSV1 only on the first frame of a compressed data message.
        let compressed = first & 0x40 != 0
        guard first & 0x30 == 0, let opcode = WebSocketOpcode(rawValue: first & 0x0F),
            !compressed || (self.allowCompression && (opcode == .text || opcode == .binary))
        else {
            throw .protocolError
        }
        let isFinal = first & 0x80 != 0

        // A client must mask everything it sends.
        guard second & 0x80 != 0 else { throw .protocolError }

        var headerSize = 2
        var length = Int(second & 0x7F)
        switch length {
        case 126:
            guard available >= 4 else { return nil }
            length = Int(self.buffer[self.readIndex + 2]) << 8 | Int(self.buffer[self.readIndex + 3])
            headerSize = 4
            // The shortest encoding of the length is the only valid one.
            guard length >= 126 else { throw .protocolError }

        case 127:
            guard available >= 10 else { return nil }
            var wide: UInt64 = 0
            for offset in 2..<10 {
                wide = wide << 8 | UInt64(self.buffer[self.readIndex + offset])
            }
            headerSize = 10
            guard wide > 0xFFFF, wide >> 63 == 0 else { throw .protocolError }
            // Anything this large is over every limit there is; checking here keeps the conversion below safe.
            guard !opcode.isControl else { throw .protocolError }
            guard wide <= UInt64(max(0, self.maxPayloadSize)) else { throw .tooLarge }
            length = Int(wide)

        default:
            ()
        }

        if opcode.isControl {
            guard isFinal, length <= 125 else { throw .protocolError }
        } else {
            guard length <= self.maxPayloadSize else { throw .tooLarge }
        }

        let maskSize = 4
        guard available >= headerSize + maskSize else { return nil }
        if opcode.isControl && length > available - headerSize - maskSize { return nil }

        let maskStart = self.readIndex + headerSize
        let mask = (
            self.buffer[maskStart], self.buffer[maskStart + 1], self.buffer[maskStart + 2], self.buffer[maskStart + 3]
        )
        self.readIndex = maskStart + maskSize
        return self.takePayload(
            Payload(isFinal: isFinal, compressed: compressed, opcode: opcode, length: length, mask: mask)
        )
    }

    private mutating func takePayload(_ frame: Payload) -> WebSocketFrame? {
        let remaining = frame.length - frame.offset
        let count = min(remaining, self.buffer.count - self.readIndex)
        guard count > 0 || remaining == 0 else {
            self.pending = frame
            return nil
        }

        let mask = frame.mask
        var payload = [UInt8]()
        payload.reserveCapacity(count)
        for offset in 0..<count {
            let key: UInt8
            switch (frame.offset + offset) & 3 {
            case 0: key = mask.0
            case 1: key = mask.1
            case 2: key = mask.2
            default: key = mask.3
            }
            payload.append(self.buffer[self.readIndex + offset] ^ key)
        }

        self.readIndex += count
        let complete = count == remaining
        if complete {
            self.pending = nil
        } else {
            var rest = frame
            rest.offset += count
            self.pending = rest
        }
        return WebSocketFrame(
            isFinal: complete && frame.isFinal,
            compressed: frame.offset == 0 && frame.compressed,
            opcode: frame.offset == 0 ? frame.opcode : .continuation,
            payload: payload
        )
    }
}

/// Encodes the frames a server sends: unmasked, and never fragmented.
enum WebSocketFrameEncoder {
    static func headerSize(for length: Int) -> Int {
        if length <= 125 { return 2 }
        if length <= 0xFFFF { return 4 }
        return 10
    }

    static func frame(_ opcode: WebSocketOpcode, payload: some Collection<UInt8>, compressed: Bool = false) -> [UInt8] {
        let length = payload.count
        let headerSize = self.headerSize(for: length)
        var bytes = [UInt8]()
        bytes.reserveCapacity(length + headerSize)

        bytes.append((compressed ? 0xC0 : 0x80) | opcode.rawValue)
        if headerSize == 2 {
            bytes.append(UInt8(length))
        } else if headerSize == 4 {
            bytes.append(126)
            bytes.append(UInt8(truncatingIfNeeded: length >> 8))
            bytes.append(UInt8(truncatingIfNeeded: length))
        } else {
            bytes.append(127)
            for shift in stride(from: 56, through: 0, by: -8) {
                bytes.append(UInt8(truncatingIfNeeded: UInt64(length) >> UInt64(shift)))
            }
        }
        bytes.append(contentsOf: payload)
        return bytes
    }

    /// A Close frame carrying `code`, and as much of `reason` as the 125 byte limit on control frames leaves room for.
    static func closeFrame(code: UInt16, reason: String) -> [UInt8] {
        var payload: [UInt8] = [UInt8(truncatingIfNeeded: code >> 8), UInt8(truncatingIfNeeded: code)]
        // Cut on a character boundary so the reason stays valid UTF-8.
        var remaining = 123
        for character in reason {
            let encoded = character.utf8
            guard encoded.count <= remaining else { break }
            payload.append(contentsOf: encoded)
            remaining -= encoded.count
        }
        return self.frame(.close, payload: payload)
    }
}
