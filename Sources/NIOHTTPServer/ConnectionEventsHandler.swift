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
import NIOCore
import NIOQUICHelpers

/// This channel handler keeps a connection's ``NIOHTTPServer/ConnectionContext`` current with the path updates the QUIC
/// stack fires into the connection channel's pipeline, and passes them on to the handlers registered with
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
        if let event = event as? QUICPathUpdateEvent {
            self.connectionContext.connectionEventReceived(event)
        }

        context.fireUserInboundEventTriggered(event)
    }
}
#endif
