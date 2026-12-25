// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The chat gateway: one contract with every chat platform.

use std::sync::Arc;

use prima::StandingId;
use prima::chat::{BridgeError, BridgeRequest, BridgeResponse, ChatBridge, Inbound, Sender, Sink};
use prima::task::BoxFuture;
use sanctum::Sanctum;

pub(crate) struct Gateway {
    sanctum: Arc<Sanctum>,
    bridges: Vec<Box<dyn ChatBridge>>,
}

impl Gateway {
    pub(crate) fn new(sanctum: Arc<Sanctum>, bridges: Vec<Box<dyn ChatBridge>>) -> Self {
        Self { sanctum, bridges }
    }
}

/// Sends a bridge's requests with its channel's token, which neither of
/// them sees.
struct Attached {
    sanctum: Arc<Sanctum>,
}

impl Sender for Attached {
    fn send(
        &self,
        channel: StandingId,
        request: BridgeRequest,
    ) -> BoxFuture<'_, Result<BridgeResponse, BridgeError>> {
        todo!()
    }
}

/// Takes one channel's messages: a paired person's to their Aqua, and
/// anyone else's to be a pairing code or nothing.
struct Received {
    sanctum: Arc<Sanctum>,
    channel: StandingId,
}

impl Sink for Received {
    fn take(&self, message: Inbound, offset: String) -> BoxFuture<'_, Result<(), BridgeError>> {
        todo!()
    }
}
