// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The operations of paired chats.

use arca::{Lane, StoreError};
use prima::Refusal;
use prima::chat::Platform;
use prima::task::BoxFuture;

use crate::ops::channel::{Channel, ChannelReason, ChannelState};
use crate::ops::{
    ChannelHandlers, ChannelList, ChannelListAnswer, ChannelPair, ChannelPairAnswer, ChannelRevoke,
    ChannelRevokeAnswer, ChannelUpdate, ChannelUpdateAnswer,
};
use crate::rows::{ChannelRow, StandingRow, StandingState};
use crate::standings::{ATHANOR_ARCHIVED, PAUSED, PERSON_DENIED, RESTORE, UNPAIRED};
use crate::{Admitted, Sanctum, channels, deck, ops, room};

/// The most chats one listing holds.
const MAX_LISTED: usize = 256;
/// The most of a chat app's name for a chat that a listing says.
const MAX_CHAT_CHARS: usize = 64;

/// A chat as its person is told of it: where it stands, and nothing of the
/// code it waits for or of who writes there.
fn listed(channel: ChannelRow, standing: &StandingRow) -> Result<Channel, Refusal> {
    let unread = StoreError::Corrupt {
        statement: "STANDING",
    };
    let (state, reason) = match &standing.state {
        StandingState::Active => (ChannelState::Active, None),
        StandingState::Revoked => (ChannelState::Revoked, None),
        StandingState::Suspended(reason) => {
            let reason = match reason.as_str() {
                UNPAIRED => ChannelReason::Unpaired,
                PAUSED => ChannelReason::Paused,
                RESTORE => ChannelReason::Restore,
                PERSON_DENIED => ChannelReason::PersonDenied,
                ATHANOR_ARCHIVED => ChannelReason::AthanorArchived,
                _ => return Err(unread.into()),
            };
            (ChannelState::Suspended, Some(reason))
        }
    };
    // The chat app chose its name for the chat.
    let chat = channel.chat.map(|chat| deck::inert(&chat));
    let chat = chat.filter(|chat| !chat.is_empty());
    Ok(Channel {
        allow_once: channel.allow_once,
        bot: channel.bot,
        channel: channel.standing,
        chat: chat.map(|chat| deck::shortened(&chat, MAX_CHAT_CHARS)),
        made_at: standing.made_at,
        platform: match channel.platform {
            Platform::Telegram => ops::channel::Platform::Telegram,
        },
        reason,
        state,
    })
}

impl ChannelHandlers for Sanctum {
    /// Every chat of the caller's own that has not ended, and of those that
    /// have the ones asked for last, as far as one listing goes: in the
    /// order they were asked for.
    fn list(
        &self,
        call: Admitted<ChannelList>,
    ) -> BoxFuture<'_, Result<ChannelListAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            let athanor = call.enter(tx)?.athanor();
            let rows = core.rows(tx);
            let mut channels = Vec::new();
            for channel in rows.channels_of(athanor)? {
                let standing = rows.standing(channel.standing)?;
                let standing = standing.ok_or(StoreError::Corrupt {
                    statement: "CHANNELS_OF",
                })?;
                channels.push(listed(channel, &standing)?);
            }
            let mut over = channels.len().saturating_sub(MAX_LISTED);
            channels.retain(|channel| {
                let left_out = over > 0 && channel.state == ChannelState::Revoked;
                over -= usize::from(left_out);
                !left_out
            });
            let over = channels.len().saturating_sub(MAX_LISTED);
            Ok(ChannelListAnswer::Channels {
                channels: channels.split_off(over),
            })
        }))
    }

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
        let core = self.core.clone();
        // Pausing a chat, and taking back that it may allow once, only take
        // away. Having it go on and letting it allow once give.
        let only_takes_away = paused != Some(false) && allow_once != Some(true);
        Box::pin(async move {
            let lane = room::lane(&core, only_takes_away)?;
            let updated = self.core.store.write(lane, move |tx| {
                let athanor = call.enter(tx)?.athanor();
                let kept = channels::update(&core, tx, athanor, id, allow_once, paused)?;
                Ok(ChannelUpdateAnswer::Updated {
                    allow_once: kept.allow_once,
                    channel: id,
                    paused: kept.paused,
                })
            });
            updated.await
        })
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
