// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Pairing a chat with a person, and knowing them by it afterwards.

use std::sync::Arc;

use arca::{Head, Lane, WriteTx};
use prima::chat::Platform;
use prima::digest::Digest;
use prima::secret::{Secret, eq_ct};
use prima::teller::CredentialKind;
use prima::{AthanorId, Class, EntryId, Reason, Refusal, StandingId};

use crate::Core;
use crate::entropy;
use crate::gate::{Caller, StandingCaller};
use crate::live::whose;
use crate::rows::{ChannelRow, PendingCode, StandingRow, StandingState};
use crate::tables::Rows;

/// Rises when a channel begins to wait for its code, is paired, or acts no
/// more: whoever carries chats looks again at which there are
/// (`Channels::live`).
pub const CHANNELS: Head = Head::new("sanctum.channel.changed");

/// How long a pairing code can be sent after it is made.
const CODE_MS: u64 = 600_000;
/// How often a wrong code is sent before the pairing ends.
const MAX_TRIES: u32 = 5;
/// Why a standing that was just made does not act yet.
const UNPAIRED: &str = "unpaired";

/// Every reason a code pairs nothing, said alike.
const NOT_PAIRED: Refusal = Refusal::new(
    Class::Unauthenticated,
    Reason::new("not_paired"),
    "This chat is not paired with anyone here.",
);
const NO_BOT: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("bot_not_found"),
    "There is no such bot in your vault.",
);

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

/// A pairing that was just asked for.
pub(crate) struct Unpaired {
    pub(crate) channel: StandingId,
    pub(crate) expires_at: u64,
}

/// What is drawn for a pairing before the transaction that makes it. The
/// code itself stays with whoever shows it to its person.
pub(crate) struct Drawn {
    pub(crate) standing: [u8; 10],
    pub(crate) code: Digest,
}

/// The hash a code is kept and compared by.
pub(crate) fn hashed(code: &str) -> Digest {
    Digest::of(code.trim().to_ascii_uppercase().as_bytes())
}

/// Ends a standing that waits for a code that will not come, and forgets
/// the code.
fn end(core: &Core, tx: &WriteTx<'_>, mut channel: ChannelRow) -> Result<(), Refusal> {
    let rows = core.rows_mut(tx);
    if let Some(mut standing) = rows.standing(channel.standing)? {
        standing.state = StandingState::Revoked;
        standing.rev += 1;
        rows.set_standing(&standing)?;
    }
    channel.code = None;
    rows.set_channel(&channel)?;
    core.rights.end_standing(tx, channel.standing);
    Ok(())
}

/// Whether a channel still waits for its code.
fn pending(rows: &Rows<'_, '_>, channel: &ChannelRow) -> Result<bool, Refusal> {
    let unpaired = StandingState::Suspended(UNPAIRED.to_owned());
    let waits = rows.standing(channel.standing)?;
    Ok(channel.code.is_some() && waits.is_some_and(|row| row.state == unpaired))
}

/// Makes a standing that waits for its chat, and the one code that pairs
/// it. A code that still waited for the same person, platform and bot is
/// ended in this commit, so one is live at most. A chat that is paired
/// stays as it is.
pub(crate) fn pair(
    core: &Core,
    tx: &WriteTx<'_>,
    athanor: AthanorId,
    (platform, bot): (Platform, EntryId),
    drawn: &Drawn,
) -> Result<Unpaired, Refusal> {
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    for earlier in rows.channels()? {
        let same = earlier.athanor == athanor && earlier.platform == platform && earlier.bot == bot;
        if same && pending(&rows, &earlier)? {
            end(core, tx, earlier)?;
        }
    }
    let standing = StandingRow {
        id: StandingId::mint(now, drawn.standing),
        athanor,
        state: StandingState::Suspended(UNPAIRED.to_owned()),
        rev: 1,
    };
    rows.add_standing(&standing)?;
    let expires_at = now + CODE_MS;
    rows.add_channel(&ChannelRow {
        standing: standing.id,
        athanor,
        platform,
        bot,
        chat: None,
        user: None,
        allow_once: false,
        code: Some(PendingCode {
            hash: drawn.code,
            expires_at,
            tries: 0,
        }),
    })?;
    rows.signal(CHANNELS);
    Ok(Unpaired {
        channel: standing.id,
        expires_at,
    })
}

/// The bot of `athanor` a chat is paired through: a chat platform's token
/// in that person's own vault.
pub(crate) fn bot(rows: &Rows<'_, '_>, athanor: AthanorId, bot: EntryId) -> Result<(), Refusal> {
    let entry = rows.entry(bot)?.filter(|entry| {
        entry.athanor == athanor && entry.live && entry.kind == CredentialKind::Chat
    });
    entry.map(drop).ok_or(NO_BOT)
}

pub struct Channels {
    core: Arc<Core>,
}

impl Channels {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// Every channel a bridge should be carrying now, paired or waiting for
    /// its code. One whose code's time is up has ended, and is not among
    /// them.
    pub async fn live(&self) -> Result<Vec<(StandingId, Platform)>, Refusal> {
        let core = self.core.clone();
        let carried = self.core.store.write(Lane::Normal, move |tx| {
            let (rows, now) = (core.rows_mut(tx), tx.now().0);
            let mut live = Vec::new();
            for channel in rows.channels()? {
                let late = |code: &PendingCode| now >= code.expires_at;
                if pending(&rows, &channel)? && channel.code.as_ref().is_some_and(late) {
                    end(&core, tx, channel)?;
                    continue;
                }
                let carried = match rows.standing(channel.standing)?.map(|row| row.state) {
                    Some(StandingState::Active) => true,
                    Some(StandingState::Suspended(why)) => why == UNPAIRED,
                    Some(StandingState::Revoked) | None => false,
                };
                if carried {
                    live.push((channel.standing, channel.platform));
                }
            }
            Ok::<_, Refusal>(live)
        });
        carried.await
    }

    /// Binds the chat to whoever asked for the code, and lets the standing
    /// act, in one commit. A code works once, and a wrong one is counted:
    /// the pairing ends with the fifth, as it does when its time is up.
    pub async fn redeem(&self, pairing: Pairing<'_>) -> Result<Caller, Refusal> {
        let Pairing {
            channel,
            platform,
            chat,
            user,
            code,
        } = pairing;
        let given = hashed(code.expose_secret());
        drop(code);
        let (core, chat, user) = (self.core.clone(), chat.to_owned(), user.to_owned());
        // A try that pairs nothing is counted, and the count is kept.
        let redeemed = self.core.store.write(Lane::Normal, move |tx| {
            let (rows, now) = (core.rows_mut(tx), tx.now().0);
            let found = rows.channel(channel)?;
            let Some(mut row) = found.filter(|row| row.platform == platform) else {
                return Ok(Err(NOT_PAIRED));
            };
            let (true, Some(mut code)) = (pending(&rows, &row)?, row.code.clone()) else {
                return Ok(Err(NOT_PAIRED));
            };
            if now >= code.expires_at {
                end(&core, tx, row)?;
                return Ok(Err(NOT_PAIRED));
            }
            if !eq_ct(given.as_bytes(), code.hash.as_bytes()) {
                code.tries += 1;
                if code.tries >= MAX_TRIES {
                    end(&core, tx, row)?;
                } else {
                    row.code = Some(code);
                    rows.set_channel(&row)?;
                }
                return Ok(Err(NOT_PAIRED));
            }
            let (Some(mut standing), Some(athanor)) =
                (rows.standing(channel)?, rows.athanor(row.athanor)?)
            else {
                return Ok(Err(NOT_PAIRED));
            };
            // Whoever asked for the code still stands in the home.
            if whose(&rows, athanor.person, None).is_err() {
                return Ok(Err(NOT_PAIRED));
            }
            (row.chat, row.user, row.code) = (Some(chat), Some(user), None);
            rows.set_channel(&row)?;
            standing.state = StandingState::Active;
            standing.rev += 1;
            rows.set_standing(&standing)?;
            rows.signal(CHANNELS);
            let caller = StandingCaller {
                standing: channel,
                person: athanor.person,
            };
            Ok::<_, Refusal>(Ok(Caller::Standing(caller)))
        });
        redeemed.await?
    }

    /// The chat `channel` is paired with, as its platform names it, and whoever
    /// is spoken to there. None while it waits for its code, and once its
    /// standing acts no more.
    pub async fn paired(&self, channel: StandingId) -> Result<Option<(String, Caller)>, Refusal> {
        let core = self.core.clone();
        let found = self.core.store.read(move |tx| {
            let rows = core.rows(tx);
            let row = rows.channel(channel)?;
            Ok::<_, Refusal>(row.and_then(|row| row.chat.zip(row.user)))
        });
        let Some((chat, user)) = found.await? else {
            return Ok(None);
        };
        match self.caller(channel, &chat, &user).await {
            Ok(caller) => Ok(Some((chat, caller))),
            Err(why) if why == NOT_PAIRED => Ok(None),
            Err(why) => Err(why),
        }
    }

    /// The person a verified message is from, or a refusal when the chat is
    /// paired with nobody or its standing has ended.
    pub async fn caller(
        &self,
        channel: StandingId,
        chat: &str,
        user: &str,
    ) -> Result<Caller, Refusal> {
        let (core, chat, user) = (self.core.clone(), chat.to_owned(), user.to_owned());
        let found = self.core.store.read(move |tx| {
            let rows = core.rows(tx);
            let paired = rows.channel(channel)?.filter(|row| {
                row.chat.as_deref() == Some(chat.as_str())
                    && row.user.as_deref() == Some(user.as_str())
            });
            let row = paired.ok_or(NOT_PAIRED)?;
            let athanor = rows.athanor(row.athanor)?.ok_or(NOT_PAIRED)?;
            whose(&rows, athanor.person, Some(channel)).map_err(|why| {
                // Trouble of the home's own says nothing of the chat.
                if why.class == Class::Unauthenticated {
                    NOT_PAIRED
                } else {
                    why
                }
            })?;
            Ok(StandingCaller {
                standing: channel,
                person: athanor.person,
            })
        });
        found.await.map(Caller::Standing)
    }
}

/// A new pairing code, for its person alone to see.
pub(crate) fn code() -> Result<String, Refusal> {
    entropy::code()
}
