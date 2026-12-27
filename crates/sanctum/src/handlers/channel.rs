// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The operations of chats.

use arca::{Lane, StoreError};
use prima::Refusal;
use prima::chat::Platform;
use prima::digest::Digest;
use prima::task::BoxFuture;

use crate::ops::channel::{Channel, ChannelPlatform, ChannelReason, ChannelState};
use crate::ops::{
    ChannelCreate, ChannelCreateAnswer, ChannelHandlers, ChannelList, ChannelListAnswer,
    ChannelPair, ChannelPairAnswer, ChannelRevoke, ChannelRevokeAnswer, ChannelUpdate,
    ChannelUpdateAnswer,
};
use crate::rows::{Carried, ChannelRow, StandingRow, StandingState};
use crate::standings::{ATHANOR_ARCHIVED, PAUSED, PERSON_DENIED, RESTORE, UNPAIRED};
use crate::{Admitted, Sanctum, channels, deck, ops};

/// The most chats one page of a listing holds.
const PAGE: usize = 100;
/// The most of a chat app's identifier for a chat that a listing says.
const MAX_CHAT_CHARS: usize = 64;

/// A chat as its person is told of it: where it stands, and what they call it
/// or the chat app's identifier for the chat that was paired. Where a chat is
/// between one person and the bot, that identifies the person's account at
/// the chat app. Nothing is told of the code it waits for or of the token it
/// calls with, of the hash of either or of any secret.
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
    let (platform, label, bot, chat) = match channel.by {
        Carried::Token { label, .. } => (ChannelPlatform::External, Some(label), None, None),
        Carried::Bridge(bridged) => {
            // The chat app chose its identifier for the chat.
            let chat = bridged.chat.map(|chat| deck::inert(&chat));
            let chat = chat.filter(|chat| !chat.is_empty());
            let platform = match bridged.platform {
                Platform::Telegram => ChannelPlatform::Telegram,
                Platform::Slack => ChannelPlatform::Slack,
                Platform::Discord => ChannelPlatform::Discord,
                Platform::WhatsApp => ChannelPlatform::Whatsapp,
            };
            (platform, None, Some(bridged.bot), chat)
        }
    };
    Ok(Channel {
        allow_once: channel.allow_once,
        bot,
        channel: channel.standing,
        chat: chat.map(|chat| deck::shortened(&chat, MAX_CHAT_CHARS)),
        label,
        made_at: standing.made_at,
        platform,
        reason,
        state,
    })
}

impl ChannelHandlers for Sanctum {
    fn create(
        &self,
        call: Admitted<ChannelCreate>,
    ) -> BoxFuture<'_, Result<ChannelCreateAnswer, Refusal>> {
        Box::pin(async move {
            let token = channels::token()?;
            // What is kept of the token. It is said in the answer, and
            // nowhere else ever.
            let hash = Digest::of(token.as_bytes());
            let drawn = crate::entropy::bytes()?;
            let core = self.core.clone();
            let made = self.core.store.write(Lane::Normal, move |tx| {
                let athanor = call.enter(tx)?.athanor();
                let of = (call.args().label.clone(), hash);
                let made = channels::create(&core, tx, athanor, of, drawn)?;
                // Everything that could refuse it has. The signature is used
                // up in the commit that makes it.
                drop(call.consume_confirmation(tx)?);
                Ok::<_, Refusal>(made)
            });
            Ok(ChannelCreateAnswer::Created {
                channel: made.await?,
                token,
            })
        })
    }

    /// The caller's own chats after the one they name, a page of them in
    /// the order they were asked for, and whether there are more. None is
    /// left out, however it stands.
    fn list(
        &self,
        call: Admitted<ChannelList>,
    ) -> BoxFuture<'_, Result<ChannelListAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            let athanor = call.enter(tx)?.athanor();
            let rows = core.rows(tx);
            let after = call.args().after.map(|after| after.to_string());
            let mut page = rows.channels_after(athanor, after.as_deref().unwrap_or_default())?;
            let more = page.len() > PAGE;
            page.truncate(PAGE);
            let mut channels = Vec::with_capacity(page.len());
            for channel in page {
                let standing = rows.standing(channel.standing)?;
                let standing = standing.ok_or(StoreError::Corrupt {
                    statement: "CHANNELS_AFTER",
                })?;
                channels.push(listed(channel, &standing)?);
            }
            Ok(ChannelListAnswer::Channels { channels, more })
        }))
    }

    fn pair(
        &self,
        call: Admitted<ChannelPair>,
    ) -> BoxFuture<'_, Result<ChannelPairAnswer, Refusal>> {
        Box::pin(async move {
            let through = {
                let args = call.args();
                channels::Through {
                    platform: match args.platform {
                        ops::channel::Platform::Telegram => Platform::Telegram,
                        ops::channel::Platform::Slack => Platform::Slack,
                        ops::channel::Platform::Discord => Platform::Discord,
                        ops::channel::Platform::Whatsapp => Platform::WhatsApp,
                    },
                    bot: args.bot,
                    opener: args.opened_with,
                    signer: args.signed_with,
                }
            };
            let code = channels::code()?;
            // What is kept of either is its hash. Each is said in the
            // answer, and nowhere else ever.
            let posts = channels::posts(through.platform);
            let verify = posts.then(channels::token).transpose()?;
            let drawn = channels::Drawn {
                standing: crate::entropy::bytes()?,
                code: channels::hashed(&code),
                verify: verify.as_ref().map(|it| Digest::of(it.as_bytes())),
            };
            let core = self.core.clone();
            let paired = self.core.store.write(Lane::Normal, move |tx| {
                let grant = call.enter(tx)?;
                through.is_theirs(&core.rows(tx), grant.athanor())?;
                // Everything that could refuse the pairing has. The
                // signature is used up in the commit that makes it.
                drop(call.consume_confirmation(tx)?);
                channels::pair(&core, tx, grant.athanor(), through, &drawn)
            });
            let paired = paired.await?;
            Ok(ChannelPairAnswer::Unpaired {
                channel: paired.channel,
                code,
                expires_at: paired.expires_at,
                verify_token: verify,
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
        Box::pin(self.core.store.write(call.lane(), move |tx| {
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
