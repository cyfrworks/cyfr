// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Telegram, by its Bot API: it asks for new messages and holds the request
//! open until there are some.
//!
//! The bot's token goes in the path of every request, and this crate never
//! holds it: it says where, and the gateway has it put there.
#![forbid(unsafe_code)]
#![expect(
    unused_variables,
    reason = "a signature whose body is `todo!()` uses none of them"
)]

use prima::chat::{
    BridgeCx, BridgeError, ChatBridge, Delivered, Inbound, InboundSink, Outbound, Platform,
    RawPush, Transport,
};
use prima::task::BoxFuture;

pub struct Telegram;

impl ChatBridge for Telegram {
    fn platform(&self) -> Platform {
        Platform::Telegram
    }

    fn transport(&self) -> Transport {
        Transport::Poll
    }

    fn run<'a>(
        &'a self,
        cx: &'a BridgeCx,
        sink: InboundSink,
    ) -> BoxFuture<'a, Result<(), BridgeError>> {
        todo!()
    }

    /// Telegram posts nothing here: it is asked.
    fn parse_push(&self, raw: &RawPush) -> Result<Vec<Inbound>, BridgeError> {
        Err(BridgeError::Malformed)
    }

    fn send<'a>(
        &'a self,
        cx: &'a BridgeCx,
        out: Outbound,
    ) -> BoxFuture<'a, Result<Delivered, BridgeError>> {
        todo!()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn it_is_a_bridge_the_gateway_can_hold() {
        let bridge: Box<dyn ChatBridge> = Box::new(Telegram);
        assert_eq!(bridge.platform(), Platform::Telegram);
        assert_eq!(bridge.transport(), Transport::Poll);
        assert_eq!(
            bridge.parse_push(&RawPush { body: vec![] }),
            Err(BridgeError::Malformed)
        );
    }
}
