//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift HTTP Server open source project
//
// Copyright (c) 2025 Apple Inc. and the Swift HTTP Server project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of Swift HTTP Server project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import BasicContainers
import NIOCore
import NIOHTTPTypes
import Testing

@testable import NIOHTTPServer

@Suite
struct NIOHTTPServerResponseSenderTests {
    @Test("Informational header without informational status code")
    @available(anyAppleOS 27.0, *)
    func testInformationalResponseStatusCodePrecondition() async throws {
        // Sending an informational header with a non-1xx status code shouldn't be allowed
        try await #require(processExitsWith: .failure) {
            let (outboundWriter, _) = NIOAsyncChannelOutboundWriter<HTTPResponsePart>.makeTestingWriter()
            var sender = NIOHTTPServer.ResponseSender(
                writer: outboundWriter,
                exchangeState: .init(state: .init())
            )

            try await sender.sendInformational(.init(status: .ok, headerFields: [.contentType: "application/json"]))
        }
    }

    @Test("Multiple informational responses before final response")
    @available(anyAppleOS 27.0, *)
    func testSendMultipleInformationalResponses() async throws {
        let (outboundWriter, sink) = NIOAsyncChannelOutboundWriter<HTTPResponsePart>.makeTestingWriter()
        var sender = NIOHTTPServer.ResponseSender(writer: outboundWriter, exchangeState: .init(state: .init()))

        // Send two informational responses
        let firstInfoHead = HTTPResponse(status: .continue, headerFields: [.contentType: "application/json"])
        let secondInfoHead = HTTPResponse(status: .earlyHints, headerFields: [.contentType: "application/json"])
        try await sender.sendInformational(firstInfoHead)
        try await sender.sendInformational(secondInfoHead)

        // Then send the final response
        let finalResponseHead = HTTPResponse(status: .ok)
        let finalResponseBody = [UInt8]([1, 2])
        let finalResponseTrailer: HTTPFields = [.cookie: "cookie"]

        var buffer = UniqueArray(copying: finalResponseBody)
        try await sender.sendAndFinish(finalResponseHead, buffer: &buffer, trailer: finalResponseTrailer)

        var responseIterator = sink.makeAsyncIterator()
        let firstHead = try #require(await responseIterator.next())
        let secondHead = try #require(await responseIterator.next())
        let finalHead = try #require(await responseIterator.next())
        let body = try #require(await responseIterator.next())
        let trailer = try #require(await responseIterator.next())

        #expect(firstHead == .head(firstInfoHead))
        #expect(secondHead == .head(secondInfoHead))
        #expect(finalHead == .head(finalResponseHead))
        #expect(body == .body(ByteBuffer(bytes: finalResponseBody)))
        #expect(trailer == .end(finalResponseTrailer))
    }

    @Test("Buffered response drains its input and concludes the writer", arguments: [0, 2, 65536], [false, true])
    @available(anyAppleOS 27.0, *)
    func testBufferedResponse(byteCount: Int, includeTrailers: Bool) async throws {
        let (outboundWriter, sink) = NIOAsyncChannelOutboundWriter<HTTPResponsePart>.makeTestingWriter()
        let state = NIOHTTPServer.ExchangeState()
        let sender = NIOHTTPServer.ResponseSender(writer: outboundWriter, exchangeState: .init(state: state))
        let response = HTTPResponse(status: .ok)
        let trailers: HTTPFields? = includeTrailers ? [.serverTiming: "test"] : nil
        var buffer = UniqueArray<UInt8>(copying: [UInt8](repeating: 97, count: byteCount))

        #expect(!state.finishedWriting)
        try await sender.sendAndFinish(response, buffer: &buffer, trailer: trailers)
        let drained = buffer.isEmpty
        #expect(drained)
        #expect(state.finishedWriting)

        var iterator = sink.makeAsyncIterator()
        #expect(await iterator.next() == .head(response))
        if byteCount > 0 {
            #expect(await iterator.next() == .body(ByteBuffer(repeating: 97, count: byteCount)))
        }
        #expect(await iterator.next() == .end(trailers))
    }

    @Test("Buffered response through the protocol requirement")
    @available(anyAppleOS 27.0, *)
    func testBufferedResponseThroughProtocol() async throws {
        func send<Sender: HTTPResponseSender & ~Copyable>(_ sender: consuming Sender) async throws
        where Sender.Writer: ~Copyable {
            var buffer = UniqueArray<UInt8>(copying: [1, 2, 3])
            try await sender.sendAndFinish(.init(status: .ok), buffer: &buffer, trailer: nil)
            let drained = buffer.isEmpty
            #expect(drained)
        }
        let (outboundWriter, sink) = NIOAsyncChannelOutboundWriter<HTTPResponsePart>.makeTestingWriter()
        let state = NIOHTTPServer.ExchangeState()
        try await send(NIOHTTPServer.ResponseSender(writer: outboundWriter, exchangeState: .init(state: state)))
        #expect(state.finishedWriting)
        var iterator = sink.makeAsyncIterator()
        #expect(await iterator.next() == .head(.init(status: .ok)))
        #expect(await iterator.next() == .body(ByteBuffer(bytes: [1, 2, 3])))
        #expect(await iterator.next() == .end(nil))
    }

    @Test("Buffered response rejects informational status")
    @available(anyAppleOS 27.0, *)
    func testBufferedResponseStatusPrecondition() async throws {
        await #expect(processExitsWith: .failure) {
            let (writer, _) = NIOAsyncChannelOutboundWriter<HTTPResponsePart>.makeTestingWriter()
            let sender = NIOHTTPServer.ResponseSender(writer: writer, exchangeState: .init(state: .init()))
            var buffer = UniqueArray<UInt8>()
            try await sender.sendAndFinish(.init(status: .continue), buffer: &buffer)
        }
    }

    @Test("Buffered response rejects body for 204 No Content")
    @available(anyAppleOS 27.0, *)
    func testBufferedResponseRejectsBodyForNoContent() async throws {
        await #expect(processExitsWith: .failure) {
            let (writer, _) = NIOAsyncChannelOutboundWriter<HTTPResponsePart>.makeTestingWriter()
            let sender = NIOHTTPServer.ResponseSender(writer: writer, exchangeState: .init(state: .init()))
            var buffer = UniqueArray<UInt8>(copying: [1])
            try await sender.sendAndFinish(.init(status: .noContent), buffer: &buffer)
        }
    }

    @Test("Buffered response rejects body for 304 Not Modified")
    @available(anyAppleOS 27.0, *)
    func testBufferedResponseRejectsBodyForNotModified() async throws {
        await #expect(processExitsWith: .failure) {
            let (writer, _) = NIOAsyncChannelOutboundWriter<HTTPResponsePart>.makeTestingWriter()
            let sender = NIOHTTPServer.ResponseSender(writer: writer, exchangeState: .init(state: .init()))
            var buffer = UniqueArray<UInt8>(copying: [1])
            try await sender.sendAndFinish(.init(status: .notModified), buffer: &buffer)
        }
    }

    @Test("Buffered response rejects body for informational status")
    @available(anyAppleOS 27.0, *)
    func testBufferedResponseRejectsBodyForInformationalStatus() async throws {
        await #expect(processExitsWith: .failure) {
            let (writer, _) = NIOAsyncChannelOutboundWriter<HTTPResponsePart>.makeTestingWriter()
            let sender = NIOHTTPServer.ResponseSender(writer: writer, exchangeState: .init(state: .init()))
            var buffer = UniqueArray<UInt8>(copying: [1])
            try await sender.sendAndFinish(.init(status: .continue), buffer: &buffer)
        }
    }

    @Test("Response writer rejects body for 204 No Content")
    @available(anyAppleOS 27.0, *)
    func testResponseWriterRejectsBodyForNoContent() async throws {
        await #expect(processExitsWith: .failure) {
            let (outboundWriter, _) = NIOAsyncChannelOutboundWriter<HTTPResponsePart>.makeTestingWriter()
            var sender = NIOHTTPServer.ResponseSender(writer: outboundWriter, exchangeState: .init(state: .init()))
            var responseWriter = try await sender.send(.init(status: .noContent))
            var buffer = UniqueArray<UInt8>(copying: [1])
            try await responseWriter.write(buffer: &buffer)
        }
    }

    @Test("Response writer rejects body for 304 Not Modified")
    @available(anyAppleOS 27.0, *)
    func testResponseWriterRejectsBodyForNotModified() async throws {
        await #expect(processExitsWith: .failure) {
            let (outboundWriter, _) = NIOAsyncChannelOutboundWriter<HTTPResponsePart>.makeTestingWriter()
            var sender = NIOHTTPServer.ResponseSender(writer: outboundWriter, exchangeState: .init(state: .init()))
            var responseWriter = try await sender.send(.init(status: .notModified))
            var buffer = UniqueArray<UInt8>(copying: [1])
            try await responseWriter.write(buffer: &buffer)
        }
    }

    @Test("Response writer rejects body for informational status")
    @available(anyAppleOS 27.0, *)
    func testResponseWriterRejectsBodyForInformationalStatus() async throws {
        await #expect(processExitsWith: .failure) {
            let (outboundWriter, _) = NIOAsyncChannelOutboundWriter<HTTPResponsePart>.makeTestingWriter()
            var responseWriter = NIOHTTPServer.ResponseSender.Writer(
                writer: outboundWriter,
                exchangeState: .init(state: .init()),
                status: .continue
            )
            var buffer = UniqueArray<UInt8>(copying: [1])
            try await responseWriter.write(buffer: &buffer)
        }
    }

    @Test("204 No Content may finish without a body")
    @available(anyAppleOS 27.0, *)
    func testNoContentMayFinishWithoutBody() async throws {
        let (outboundWriter, sink) = NIOAsyncChannelOutboundWriter<HTTPResponsePart>.makeTestingWriter()
        let sender = NIOHTTPServer.ResponseSender(writer: outboundWriter, exchangeState: .init(state: .init()))
        let responseWriter = try await sender.send(.init(status: .noContent))
        try await responseWriter.finish(trailer: nil)

        var iterator = sink.makeAsyncIterator()
        #expect(await iterator.next() == .head(.init(status: .noContent)))
        #expect(await iterator.next() == .end(nil))
    }
}
