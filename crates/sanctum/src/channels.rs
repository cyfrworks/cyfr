// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Pairing a chat with a person, and knowing them by it afterwards.

use std::sync::Arc;

use prima::chat::Platform;
use prima::secret::Secret;
use prima::{Refusal, StandingId};

use crate::Core;
use crate::gate::Caller;

/// A verified message from someone who is paired with nobody, whose text may
/// be a pairing code.
pub struct Pairing<'a> {
    pub channel: StandingId,
    pub platform: Platform,
    /// The platform's own ids for the chat and the person writing.
    pub chat: &'a str,
    pub user: &'a str,
    pub code: Secret<String>,
}

pub struct Channels {
    core: Arc<Core>,
}

impl Channels {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// Every channel a bridge should be carrying now, paired or waiting for
    /// its code.
    pub async fn live(&self) -> Result<Vec<(StandingId, Platform)>, Refusal> {
        todo!()
    }

    /// Binds the chat to whoever asked for the code. A code works once.
    pub async fn redeem(&self, pairing: Pairing<'_>) -> Result<Caller, Refusal> {
        todo!()
    }

    /// The person a verified message is from, or a refusal when the chat is
    /// paired with nobody or its standing has ended.
    pub async fn caller(
        &self,
        channel: StandingId,
        chat: &str,
        user: &str,
    ) -> Result<Caller, Refusal> {
        todo!()
    }
}
