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

import Testing

@testable import HTTPServerWebSockets

@Suite
struct WebSocketFrameDecoderTests {
    @available(anyAppleOS 27.0, *)
    @Test("A partial data frame preserves its mask offset and only sets RSV1 once")
    func partialPayload() throws {
        var decoder = WebSocketFrameDecoder(maxPayloadSize: 6, allowCompression: true)
        let header: [UInt8] = [0xc2, 0x86, 1, 2, 3, 4]
        decoder.append(header.span)
        #expect(try decoder.nextFrame() == nil)

        let start: [UInt8] = [1, 3, 1]
        decoder.append(start.span)
        let first = try #require(try decoder.nextFrame())
        #expect(first.opcode == .binary)
        #expect(first.compressed)
        #expect(!first.isFinal)
        #expect(first.payload == [0, 1, 2])
        #expect(try decoder.nextFrame() == nil)

        // The remaining bytes cross the mask boundary and are followed by an empty text frame.
        let end: [UInt8] = [7, 5, 7, 0x81, 0x80, 0, 0, 0, 0]
        decoder.append(end.span)
        let last = try #require(try decoder.nextFrame())
        #expect(last.opcode == .continuation)
        #expect(!last.compressed)
        #expect(last.isFinal)
        #expect(last.payload == [3, 4, 5])
        let empty = try #require(try decoder.nextFrame())
        #expect(empty.opcode == .text)
        #expect(empty.isFinal)
        #expect(empty.payload.isEmpty)
        #expect(try decoder.nextFrame() == nil)
    }

    @available(anyAppleOS 27.0, *)
    @Test("Control frames wait for their entire payload")
    func partialControlFrame() throws {
        var decoder = WebSocketFrameDecoder(maxPayloadSize: 1)
        let ping: [UInt8] = [0x89, 0x82, 1, 2, 3, 4, 43, 41]
        for byte in ping.dropLast() {
            decoder.append([byte].span)
            #expect(try decoder.nextFrame() == nil)
        }
        decoder.append([UInt8(41)].span)
        let frame = try #require(try decoder.nextFrame())
        #expect(frame.opcode == .ping)
        #expect(frame.payload == [42, 43])
    }
}
