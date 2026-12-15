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

import BasicContainers
import Crypto
import ExampleSupport
import Foundation
import Instrumentation
import Logging
import NIOHTTPServer
import X509

@main
@available(anyAppleOS 27.0, *)
struct ConnectionHandlerExample {
    static func main() async throws {
        try await serve()
    }

    @concurrent
    static func serve() async throws {
        InstrumentationSystem.bootstrap(LogTracer())

        var rootLogger = Logger(label: "ConnectionHandlerExample")
        rootLogger.logLevel = .trace
        try await withLogger(rootLogger) { rootLogger in
            let privateKey = P256.Signing.PrivateKey()
            let server = NIOHTTPServer(
                logger: rootLogger,
                configuration: try .init(
                    bindTarget: .hostAndPort(host: "127.0.0.1", port: 12346),
                    supportedHTTPVersions: [.http1_1, .http2(config: .init())],
                    transportSecurity: .tls(
                        credentials: .x509(
                            .certificates(
                                chain: [
                                    try Certificate(
                                        version: .v3,
                                        serialNumber: .init(bytes: [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]),
                                        publicKey: .init(privateKey.publicKey),
                                        notValidBefore: Date.now.addingTimeInterval(-60),
                                        notValidAfter: Date.now.addingTimeInterval(60 * 60),
                                        issuer: DistinguishedName(),
                                        subject: DistinguishedName(),
                                        signatureAlgorithm: .ecdsaWithSHA256,
                                        extensions: .init(),
                                        issuerPrivateKey: Certificate.PrivateKey(privateKey)
                                    )
                                ],
                                privateKey: Certificate.PrivateKey(privateKey)
                            )
                        )
                    )
                )
            )

            // A connection handler runs once per accepted connection and drives the
            // request loop via `connection.handleRequests`. Both the connection
            // handler and the request handler are inline closures.
            //
            // This example also shows how a request handler can ask its connection to shut down
            // gracefully: `/shutdown` makes the server shut that connection down, and only that
            // connection. In-flight requests get five seconds to finish before the connection is
            // closed outright.
            try await server.serve { connection, context in
                var connection = Optional(connection)

                let lifecycle = connection?.lifecycle
                let (shutdownRequests, requestShutdown) = AsyncStream.makeStream(of: Duration.self)
                async let shutdownDriver: Void = {
                    for await gracePeriod in shutdownRequests {
                        // Let in-flight requests finish, and close the connection outright if they are still not
                        // done after `gracePeriod`. Use `triggerGracefulShutdown()` to wait indefinitely, or
                        // `close()` to close straight away.
                        lifecycle?.triggerGracefulShutdown(forceCloseAfter: gracePeriod)
                    }
                }()

                await withLogger(mergingMetadata: [
                    "peer": .string(context.remoteAddress.map { "\($0)" } ?? "unknown"),
                    "http": .string(context.httpVersion.rawValue),
                ]) { connectionLogger in
                    connectionLogger.info("connection accepted")
                    defer { connectionLogger.info("connection closed") }

                    await connection.take()!.handleRequests { request, _, _, responseSender in
                        var responseSender = Optional(responseSender)
                        try await withLogger(mergingMetadata: [
                            "path": .string(request.path ?? "")
                        ]) { requestLogger in
                            requestLogger.info("request received")
                            defer { requestLogger.info("request completed") }

                            if request.path == "/shutdown" {
                                requestLogger.info("shutting the connection down gracefully")
                                // The shutdown is applied asynchronously, so over HTTP/1.1 the response may or may
                                // not carry `Connection: close`. To guarantee it, wait until the shutdown has been
                                // applied before responding.
                                requestShutdown.yield(.seconds(5))
                            }

                            var body = UniqueArray<UInt8>(copying: "Well, hello!".utf8)
                            try await responseSender.take()!.sendAndFinish(
                                HTTPResponse(status: .ok),
                                buffer: &body
                            )
                        }
                    }
                }

                // The request loop has ended, so stop the task that applies shutdown requests.
                requestShutdown.finish()
                await shutdownDriver
            }
        }
    }
}
