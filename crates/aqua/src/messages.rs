// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Messages in a person's own threads.

use aqua_core::NewMessage;
use arca::AthanorTx;
use prima::{MessageId, Refusal, ThreadId};
use sanctum::Admitted;

use crate::ops::MessageSend;

pub struct Messages;

impl Messages {
    /// Posts what the call says. The same call twice posts once: its key
    /// names the message.
    pub fn post(
        tx: &AthanorTx<'_, '_>,
        op: &Admitted<MessageSend>,
        thread: ThreadId,
        message: NewMessage,
    ) -> Result<MessageId, Refusal> {
        todo!()
    }
}
