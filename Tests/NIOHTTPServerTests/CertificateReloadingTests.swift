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

import Foundation
import Logging
import NIOCertificateReloading
import NIOConcurrencyHelpers
import NIOSSL
import ServiceLifecycle
import ServiceLifecycleTestKit
import Testing

@testable import NIOHTTPServer

#if Configuration
import Configuration
#endif

@available(anyAppleOS 27.0, *)
final class CountingCertificateReloader: CertificateReloader, Service, Sendable {
    let override: NIOSSLContextConfigurationOverride
    let runCount = NIOLockedValueBox(0)
    let activeCount = NIOLockedValueBox(0)

    init(override: NIOSSLContextConfigurationOverride) {
        self.override = override
    }

    var sslContextConfigurationOverride: NIOSSLContextConfigurationOverride {
        self.override
    }

    func run() async throws {
        self.runCount.withLockedValue { $0 += 1 }
        self.activeCount.withLockedValue { $0 += 1 }
        defer { self.activeCount.withLockedValue { $0 -= 1 } }

        while !Task.isCancelled && !Task.isShuttingDownGracefully {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

@available(anyAppleOS 27.0, *)
private func makeReloaderOverride() throws -> NIOSSLContextConfigurationOverride {
    let (leafPath, _, keyPath) = try TestCA.makeSelfSignedChainWithSAN().writeToDisk()
    let reloader = try TimedCertificateReloader.makeReloaderValidatingSources(
        configuration: .init(
            refreshInterval: .seconds(60),
            certificateSource: .init(location: .file(path: leafPath), format: .pem),
            privateKeySource: .init(location: .file(path: keyPath), format: .pem)
        )
    )
    return reloader.sslContextConfigurationOverride
}

@Suite
struct CertificateReloadingTests {
    let logger = Logger(label: "CertificateReloadingTests")

    private static func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("The condition was not met within 10 seconds.")
    }

    @available(anyAppleOS 27.0, *)
    @Test("A certificate reloader service is started once for all bind targets and stopped when serving ends")
    func startsReloaderOnceForAllBindTargets() async throws {
        let reloader = CountingCertificateReloader(override: try makeReloaderOverride())
        let server = NIOHTTPServer(
            logger: self.logger,
            configuration: try .init(
                bindTargets: [
                    .hostAndPort(host: "127.0.0.1", port: 0),
                    .hostAndPort(host: "127.0.0.1", port: 0),
                ],
                supportedHTTPVersions: [.http1_1],
                transportSecurity: .tls(credentials: .x509(.reloading(reloader)))
            )
        )

        try await withThrowingTaskGroup { group in
            group.addTask {
                do {
                    try await server.serve { _, _ in }
                } catch is CancellationError {
                    // Expected: the test cancels the server task when it is done.
                }
            }

            let addresses = try await server.listeningAddresses
            #expect(addresses.count == 2)

            try await Self.waitFor { reloader.runCount.withLockedValue { $0 } == 1 }

            // Give a duplicate run a chance to start if the server had started the reloader once per bind target.
            try await Task.sleep(for: .milliseconds(100))
            #expect(reloader.runCount.withLockedValue { $0 } == 1)

            group.cancelAll()
            try await group.waitForAll()
        }

        #expect(reloader.activeCount.withLockedValue { $0 } == 0)
    }

    @available(anyAppleOS 27.0, *)
    @Test("Graceful shutdown stops the certificate reloader")
    func gracefulShutdownStopsReloader() async throws {
        let reloader = CountingCertificateReloader(override: try makeReloaderOverride())
        let server = NIOHTTPServer(
            logger: self.logger,
            configuration: try .init(
                bindTarget: .hostAndPort(host: "127.0.0.1", port: 0),
                supportedHTTPVersions: [.http1_1],
                transportSecurity: .tls(credentials: .x509(.reloading(reloader)))
            )
        )
        let serverService = ClosureService {
            try await server.serve { _, _ in }
        }

        try await testGracefulShutdown { trigger in
            try await withThrowingTaskGroup { group in
                let serviceGroup = ServiceGroup(
                    services: [serverService],
                    logger: Logger(label: "CertificateReloadingTests.ServiceGroup")
                )
                group.addTask {
                    try await serviceGroup.run()
                }

                _ = try await server.listeningAddresses
                try await Self.waitFor { reloader.runCount.withLockedValue { $0 } == 1 }

                trigger.triggerGracefulShutdown()
                try await group.waitForAll()
            }
        }

        #expect(reloader.activeCount.withLockedValue { $0 } == 0)
    }

    #if Configuration
    @available(anyAppleOS 27.0, *)
    @Test("Reloading credentials configured with swift-configuration reload when their files change")
    func swiftConfigurationReloadsRotatedCredentials() async throws {
        let chain = try TestCA.makeSelfSignedChainWithSAN()
        let (leafPath, caPath, keyPath) = try chain.writeToDisk()

        let provider = InMemoryProvider(values: [
            "bindTarget.host": "127.0.0.1",
            "bindTarget.port": 0,
            "http.versions": .init(.stringArray(["http1_1"]), isSecret: false),
            "transportSecurity.mode": "tls",
            "transportSecurity.credentialSource": "file",
            "transportSecurity.certificateChainPEMPath": .init(.string(leafPath), isSecret: false),
            "transportSecurity.privateKeyPEMPath": .init(.string(keyPath), isSecret: true),
            "transportSecurity.refreshInterval": 1,
        ])
        let configuration = try NIOHTTPServerConfiguration(config: ConfigReader(provider: provider))
        let server = NIOHTTPServer(logger: self.logger, configuration: configuration)

        try await withThrowingTaskGroup { group in
            group.addTask {
                do {
                    try await server.serve { _, _ in }
                } catch is CancellationError {
                    // Expected: the test cancels the server task when it is done.
                }
            }

            let addresses = try await server.listeningAddresses
            let address = try #require(addresses.first)

            // The server initially presents the certificate loaded from the configured files.
            let originalClient = TestClientConnection.Configuration(
                logger: self.logger,
                httpVersion: .http1_1,
                trustRootsPEMPath: caPath
            )
            try await TestClientConnection.withConnection(
                configuration: originalClient,
                serverAddress: address
            ) { _ in }

            // Rotate the certificate chain and private key to an independently trusted chain.
            let rotatedChain = try TestCA.makeSelfSignedChainWithSAN()
            let (rotatedLeafPath, rotatedCAPath, rotatedKeyPath) = try rotatedChain.writeToDisk()
            try Data(contentsOf: URL(fileURLWithPath: rotatedLeafPath))
                .write(to: URL(fileURLWithPath: leafPath), options: .atomic)
            try Data(contentsOf: URL(fileURLWithPath: rotatedKeyPath))
                .write(to: URL(fileURLWithPath: keyPath), options: .atomic)

            // Wait for the server's reloader to pick up the new credentials.
            let rotatedClient = TestClientConnection.Configuration(
                logger: self.logger,
                httpVersion: .http1_1,
                trustRootsPEMPath: rotatedCAPath
            )
            var reloaded = false
            for _ in 0..<100 {
                do {
                    try await TestClientConnection.withConnection(
                        configuration: rotatedClient,
                        serverAddress: address
                    ) { _ in }
                    reloaded = true
                    break
                } catch {
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
            #expect(reloaded)

            group.cancelAll()
            try await group.waitForAll()
        }
    }
    #endif
}
