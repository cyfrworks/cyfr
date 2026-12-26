// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The operations of paired chats.

use arca::Lane;
use prima::Refusal;
use prima::chat::Platform;
use prima::task::BoxFuture;

use crate::channels;
use crate::ops::{
    ChannelHandlers, ChannelPair, ChannelPairAnswer, ChannelRevoke, ChannelRevokeAnswer,
    ChannelUpdate, ChannelUpdateAnswer,
};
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

    fn update(
        &self,
        call: Admitted<ChannelUpdate>,
    ) -> BoxFuture<'_, Result<ChannelUpdateAnswer, Refusal>> {
        let (id, allow_once, paused) = {
            let args = call.args();
            (args.channel, args.allow_once, args.paused)
        };
        // Pausing a chat and having it allow nothing only take away what it
        // does, and a home whose storage is depleted still takes them.
        let lane = if allow_once == Some(true) || paused == Some(false) {
            Lane::Normal
        } else {
            Lane::Control
        };
        let core = self.core.clone();
        Box::pin(self.core.store.write(lane, move |tx| {
            let athanor = call.enter(tx)?.athanor();
            let kept = channels::update(&core, tx, athanor, id, allow_once, paused)?;
            Ok(ChannelUpdateAnswer::Updated {
                allow_once: kept.allow_once,
                channel: id,
                paused: kept.paused,
            })
        }))
    }

    fn revoke(
        &self,
        call: Admitted<ChannelRevoke>,
    ) -> BoxFuture<'_, Result<ChannelRevokeAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(Lane::Control, move |tx| {
            let (athanor, channel) = (call.enter(tx)?.athanor(), call.args().channel);
            channels::revoke(&core, tx, athanor, channel)?;
            Ok(ChannelRevokeAnswer::Revoked { channel })
        }))
    }
}
