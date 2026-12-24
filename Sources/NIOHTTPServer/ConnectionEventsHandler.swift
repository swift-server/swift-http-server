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

import NIOCore

#if HTTP3
import NIOQUICHelpers
#endif

/// This channel handler keeps a connection's ``NIOHTTPServer/ConnectionContext`` current with the events the QUIC stack
/// fires into the connection channel's pipeline, and passes them on to the handlers registered with
/// ``NIOHTTPServer/ConnectionContext/withConnectionEventHandler(operation:onEvent:)``.
///
/// Only HTTP/3 connection channels have one: a QUIC connection can migrate to a new network path, whereas a TCP
/// connection's path is fixed for its lifetime.
@available(anyAppleOS 27.0, *)
final class ConnectionEventsHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = NIOAny
    typealias InboundOut = NIOAny

    private let connectionContext: NIOHTTPServer.ConnectionContext

    init(connectionContext: NIOHTTPServer.ConnectionContext) {
        self.connectionContext = connectionContext
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let connectionEvent = NIOHTTPServer.ConnectionEvent(pipelineEvent: event) {
            self.connectionContext.connectionEventReceived(connectionEvent)
        }

        context.fireUserInboundEventTriggered(event)
    }
}

@available(anyAppleOS 27.0, *)
extension NIOHTTPServer.ConnectionEvent {
    /// Creates the event that reports `pipelineEvent`, an event fired into a connection channel's pipeline, or returns
    /// `nil` if it isn't one that is reported.
    init?(pipelineEvent: Any) {
        #if HTTP3
        // The QUIC stack reports the active path changing, whether the peer migrated the connection to a new path or a
        // new path was validated.
        if let update = pipelineEvent as? QUICPathUpdateEvent,
            let path = NIOHTTPServer.RemotePath(
                update.remoteAddress,
                validation: update.isValidated ? .validated : .unvalidated
            )
        {
            self = .networkPathChange(path)
            return
        }
        #endif

        return nil
    }
}
