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

import ServiceLifecycle

@available(anyAppleOS 27.0, *)
extension NIOHTTPServerConfiguration.TransportSecurity {
    /// The configured certificate reloader, if it has work that the server needs to run for it to reload credentials.
    ///
    /// Reloaders such as `TimedCertificateReloader` conform to `Service` and only refresh their credentials while their
    /// `run()` method is executing. Other reloaders may refresh credentials on their own, and `nil` is returned for
    /// those.
    var certificateReloaderService: (any Service)? {
        let credentials: TLSCredentials
        switch self.backing {
        case .plaintext:
            return nil

        case .tls(let tlsCredentials), .mTLS(let tlsCredentials, _):
            credentials = tlsCredentials
        }

        guard case .x509(let x509Credentials) = credentials.backing,
            case .reloading(let reloader) = x509Credentials.backing
        else {
            return nil
        }

        return reloader as? any Service
    }
}

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer {
    /// Adds the configured certificate reloader's work to `group`, if the configured reloader is a `Service`.
    ///
    /// The reloader is shared by every listener, so it is added once per `serve(connectionHandler:)` call and not once
    /// per bind target. The child task is cancelled when serving ends, which stops the reloader.
    func addCertificateReloader(to group: inout ThrowingDiscardingTaskGroup<any Error>) {
        guard let reloader = self.configuration.transportSecurity.certificateReloaderService else {
            return
        }

        group.addTask(name: "Certificate reloader") {
            try await reloader.run()
        }
    }
}
