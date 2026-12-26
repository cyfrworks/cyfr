// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The operations of paired chats.

use arca::Lane;
use prima::Refusal;
use prima::chat::Platform;
use prima::task::BoxFuture;

use crate::channels;
use crate::ops::{ChannelHandlers, ChannelPair, ChannelPairAnswer};
use crate::{Admitted, Sanctum, ops};

/// Those of them this home does not answer.
pub(super) const AWAITED: &[&str] = &[];

impl ChannelHandlers for Sanctum {
    fn pair(
        &self,
        call: Admitted<ChannelPair>,
    ) -> BoxFuture<'_, Result<ChannelPairAnswer, Refusal>> {
        Box::pin(async move {
            let code = channels::code()?;
            let drawn = channels::Drawn {
                standing: crate::entropy::bytes()?,
                code: channels::hashed(&code),
            };
            let core = self.core.clone();
            let paired = self.core.store.write(Lane::Normal, move |tx| {
                let grant = call.enter(tx)?;
                let of = match call.args().platform {
                    ops::channel::Platform::Telegram => Platform::Telegram,
                };
                let bot = call.args().bot;
                channels::bot(&core.rows(tx), grant.athanor(), bot)?;
                // Everything that could refuse the pairing has. The
                // signature is used up in the commit that makes it.
                drop(call.consume_confirmation(tx)?);
                channels::pair(&core, tx, grant.athanor(), (of, bot), &drawn)
            });
            let paired = paired.await?;
            Ok(ChannelPairAnswer::Unpaired {
                channel: paired.channel,
                code,
                expires_at: paired.expires_at,
            })
        })
    }
}
