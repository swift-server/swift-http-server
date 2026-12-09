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
import Foundation
import Logging
import NIOCore
import NIOHTTPServer
import NIOPosix
import SystemPackage
import Testing

@Suite
struct HTTPServerTests {
    @Test
    @available(anyAppleOS 27.0, *)
    func testConsumingServe() async throws {
        let server = NIOHTTPServer(
            configuration: try .init(
                bindTarget: .hostAndPort(host: "127.0.0.1", port: 0),
                supportedHTTPVersions: [.http1_1],
                transportSecurity: .plaintext
            )
        )

        try await withThrowingTaskGroup { group in
            group.addTask {
                try await server.serve { request, context, reader, responseSender in
                    var requestBody = UniqueArray<UInt8>()
                    requestBody.reserveCapacity(100)
                    _ = try await reader.collect(into: &requestBody)
                    // Uncommenting this would cause a "reader consumed more than once" error.
                    //            _ = try await reader.collect(into: &requestBody)

                    let responseWriter = try await responseSender.send(HTTPResponse(status: .ok))
                    // Uncommenting this would cause a "responseSender consumed more than once" error.
                    //            let responseWriter2 = try await responseSender.send(HTTPResponse(status: .ok))

                    var buffer = UniqueArray<UInt8>(copying: [1, 2])
                    try await responseWriter.finish(buffer: &buffer, finalElement: nil)

                    // Uncommenting this would cause a "responseWriter consumed more than once" error.
                    //            try await responseWriter.finish(
                    //                buffer: &buffer,
                    //                finalElement: [.acceptEncoding: "Encoding"]
                    //            )
                }
            }

            _ = try await server.listeningAddresses

            group.cancelAll()
        }
    }

    @Test("Unix domain socket file is removed on shutdown")
    @available(anyAppleOS 27.0, *)
    func testUnixDomainSocketFileRemovedOnShutdown() async throws {
        let socketPath = "/tmp/nio-http-server-uds-\(UUID().uuidString).sock"
        defer { try? FileManager.default.removeItem(atPath: socketPath) }
        let filePath = FilePath(socketPath)

        let server = NIOHTTPServer(
            logger: Logger(label: "Test"),
            configuration: try .init(
                bindTarget: .unixDomainSocket(path: filePath),
                supportedHTTPVersions: [.http1_1],
                transportSecurity: .plaintext
            )
        )

        // The socket file must exist while the server is listening.
        try await TestHelpers.withServer(
            server: server,
            serverHandler: HTTPServerClosureRequestHandler { _, _, _, _ in }
        ) { address in
            #expect(address.unixDomainSocketPath == filePath)
            #expect(FileManager.default.fileExists(atPath: socketPath))
        }

        #expect(!FileManager.default.fileExists(atPath: socketPath))
    }

    @Test("Bind fails when the unix domain socket path is already occupied", .timeLimit(.minutes(1)))
    @available(anyAppleOS 27.0, *)
    func testUnixDomainSocketBindFailsWhenPathExists() async throws {
        let socketPath = "/tmp/nio-http-server-uds-\(UUID().uuidString).sock"
        defer { try? FileManager.default.removeItem(atPath: socketPath) }

        // Occupy the path with a live unix domain socket listener.
        let occupyingChannel = try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup)
            .bind(unixDomainSocketPath: socketPath)
            .get()

        let server = NIOHTTPServer(
            logger: Logger(label: "Test"),
            configuration: try .init(
                bindTarget: .unixDomainSocket(path: FilePath(socketPath)),
                supportedHTTPVersions: [.http1_1],
                transportSecurity: .plaintext
            )
        )

        // Binding to an occupied path must fail with EADDRINUSE rather than reusing or removing the socket.
        let error = await #expect(throws: IOError.self) {
            try await server.serve { _, _, _, _ in }
        }
        #expect(error?.errnoCode == EADDRINUSE)

        // The occupying socket must be left untouched: the bind never succeeded.
        #expect(FileManager.default.fileExists(atPath: socketPath))

        try await occupyingChannel.close()
    }
}
