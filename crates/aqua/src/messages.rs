// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Messages in a person's own threads.

use aqua_core::NewMessage;
use arca::AthanorTx;
use prima::{MessageId, Refusal};
use sanctum::Admitted;

use crate::ops::MessageSend;

pub struct Messages;

impl Messages {
    /// Posts what the call says in the thread it names, or in today's Daily
    /// one. The same call twice posts once: its key names the message.
    pub fn post(
        tx: &AthanorTx<'_, '_>,
        op: &Admitted<MessageSend>,
        message: NewMessage,
    ) -> Result<MessageId, Refusal> {
        todo!()
    }
}
