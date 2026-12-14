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

#if HTTP3
import BasicContainers
import Logging
import NIOCore
import NIOPosix
import Testing

@_spi(QUICDatagramSockets) @testable import NIOHTTPServer

@Suite
struct HTTP3VectorReadTests {
    let clientLogger = Logger(label: "HTTP3VectorReadTests.client")
    let serverLogger = Logger(label: "HTTP3VectorReadTests.server")

    @available(anyAppleOS 27.0, *)
    @Test("HTTP/3 sockets apply the configured vector read options", arguments: [0, 1, 64, 1024])
    func socketVectorReadOptions(count: Int) async throws {
        let (server, _) = try self.makeServer(vectorReadMessageCount: count)
        // The server is never served, so its listening-address promise has to be completed by hand or NIO
        // traps on the leak when it deinitialises.
        defer { server.addressesBound([]) }

        let listenerConfiguration: ListenerConfiguration.HTTP3
        switch server.configuration.makeListenerConfiguration() {
        case .http3(let http3), .secureUpgradeAndHTTP3(_, let http3):
            listenerConfiguration = http3
        case .plaintextHTTP1_1, .secureUpgrade:
            Issue.record("Expected a listener configuration with HTTP/3")
            return
        }
        let (_, addressContinuation) = AsyncThrowingStream<NIOCore.SocketAddress, any Error>.makeStream()

        try await server.withHTTP3Channel(
            address: try NIOCore.SocketAddress(ipAddress: "127.0.0.1", port: 0),
            eventLoop: MultiThreadedEventLoopGroup.singleton.next(),
            socket: HTTP3ListenerSocket(index: 0, socketGroup: nil, sharesPort: false),
            configuration: listenerConfiguration,
            addressContinuation: addressContinuation
        ) { channel, _ in
            let messageCount = try await channel.getOption(.datagramVectorReadMessageCount).get()
            let allocator = try #require(
                try await channel.getOption(.recvAllocator).get() as? FixedSizeRecvByteBufferAllocator
            )

            #if os(Linux) || os(FreeBSD) || os(Android)
            let expectedMessageCount = count > 1 ? count : 0
            let expectedCapacity = count > 1 ? count * 2048 : 2048
            #else
            let expectedMessageCount = 0
            let expectedCapacity = 2048
            #endif

            #expect(messageCount == expectedMessageCount)
            #expect(allocator.capacity == expectedCapacity)
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test("HTTP/3 requests succeed with and without vector reads", arguments: [0, 1, 64])
    func requestSucceeds(count: Int) async throws {
        let (server, caPath) = try self.makeServer(vectorReadMessageCount: count)
        let clientConfiguration = TestClientConnection.Configuration(
            logger: self.clientLogger,
            httpVersion: .http3,
            trustRootsPEMPath: caPath
        )

        try await TestHelpers.withClientServerRequestChannel(
            clientConfiguration: clientConfiguration,
            server: server,
            serverHandler: HTTPServerClosureRequestHandler { _, _, _, responseSender in
                var body = UniqueArray<UInt8>(copying: [1, 2])
                try await responseSender.sendAndFinish(.init(status: .ok), buffer: &body)
            }
        ) { _, inbound, outbound in
            try await outbound.write(.testHead(method: .get, for: .http3))
            try await outbound.write(.end(nil))

            try await TestHelpers.validateResponse(
                inbound,
                expectedHead: [.makeResponse(status: .ok, for: .http3)],
                expectedBody: [ByteBuffer(bytes: [1, 2])]
            )
        }
    }

    @available(anyAppleOS 27.0, *)
    private func makeServer(vectorReadMessageCount: Int) throws -> (NIOHTTPServer, String) {
        var http3Configuration = NIOHTTPServerConfiguration.HTTP3.defaults
        http3Configuration.quicConfiguration.vectorReadMessageCount = vectorReadMessageCount

        let (configuration, caPath) = try TestHelpers.makeTLSServerConfiguration(
            supportedHTTPVersions: [.http3(config: http3Configuration)]
        )
        return (NIOHTTPServer(logger: self.serverLogger, configuration: configuration), caPath)
    }
}
#endif  // HTTP3
