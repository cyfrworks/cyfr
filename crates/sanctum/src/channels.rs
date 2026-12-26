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
use crate::authority::StandingKind;
use crate::entropy;
use crate::gate::{Caller, StandingCaller};
use crate::live::whose;
use crate::ops::channel::ChannelUpdateArgs;
use crate::rates::Tried;
use crate::rows::{ChannelRow, PendingCode, StandingRow, StandingState};
use crate::standings::{self, By, PAUSED, Turn, UNPAIRED};
use crate::tables::Rows;

/// Rises when a channel begins to wait for its code, is paired, acts no more
/// or acts again: whoever carries chats looks again at which there are
/// (`Channels::live`).
pub const CHANNELS: Head = Head::new("sanctum.channel.changed");

/// How long a pairing code can be sent after it is made.
const CODE_MS: u64 = 600_000;
/// How often a wrong code is sent before the pairing ends.
const MAX_TRIES: u32 = 5;

/// Every reason a code pairs nothing, said alike.
const NOT_PAIRED: Refusal = Refusal::new(
    Class::Unauthenticated,
    Reason::new("not_paired"),
    "This chat is not paired with anyone here.",
);
const NO_CHAT: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("channel_not_found"),
    "There is no such chat of yours.",
);
const CHAT_ENDED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("channel_ended"),
    "This chat is not paired any more.",
);
const NO_BOT: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("bot_not_found"),
    "There is no such bot in your vault.",
);

/// A verified message to a bot: where it was written and by whom, in the
/// platform's own ids, and never what it says.
#[derive(Clone)]
pub struct Written {
    pub platform: Platform,
    /// The credential the bot is spoken to with.
    pub bot: EntryId,
    pub chat: String,
    pub user: String,
    pub message: String,
}

impl Written {
    /// Whether `row` is a channel of the bot this was written to.
    fn is_to(&self, row: &ChannelRow) -> bool {
        row.platform == self.platform && row.bot == self.bot
    }

    /// Whether `row` is that of the chat this was written in, by whom it
    /// was paired there.
    fn is_from(&self, row: &ChannelRow) -> bool {
        self.is_to(row)
            && row.chat.as_ref() == Some(&self.chat)
            && row.user.as_ref() == Some(&self.user)
    }
}

/// A chat that is paired, and whoever is spoken to there.
#[derive(Clone)]
pub struct Paired {
    pub channel: StandingId,
    /// The platform's own id of the chat.
    pub chat: String,
    pub caller: Caller,
}

/// Who wrote a message to a bot.
pub enum Writer {
    /// The person the chat is paired with.
    Theirs(Paired),
    /// The same, in the message that held the code: the platform delivers it
    /// again, and it says nothing to anyone's Aqua.
    TheirCode(Paired),
    /// Someone who is paired with nobody.
    Stranger,
}

/// A channel a bridge should be carrying.
pub struct Channel {
    pub channel: StandingId,
    pub platform: Platform,
    /// The credential its bot is spoken to with. Every channel of one bot
    /// has its messages from the one queue the platform keeps for it.
    pub bot: EntryId,
    /// None while it waits for its code.
    pub paired: Option<Paired>,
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

/// Ends a chat for good, and forgets the code it may have waited for. One
/// that has ended stays so.
fn end(core: &Core, tx: &WriteTx<'_>, mut channel: ChannelRow) -> Result<(), Refusal> {
    let rows = core.rows_mut(tx);
    if channel.code.take().is_some() {
        rows.set_channel(&channel)?;
    }
    match rows.standing(channel.standing)? {
        Some(standing) => standings::change(core, tx, standing, Turn::Revoke),
        None => Ok(()),
    }
}

/// Whether the standing of a channel has ended for good.
fn ended(rows: &Rows<'_, '_>, channel: &ChannelRow) -> Result<bool, Refusal> {
    let standing = rows.standing(channel.standing)?;
    Ok(standing.is_none_or(|row| row.state == StandingState::Revoked))
}

/// Whether a channel still waits for its code.
fn pending(rows: &Rows<'_, '_>, channel: &ChannelRow) -> Result<bool, Refusal> {
    let unpaired = StandingState::Suspended(UNPAIRED.to_owned());
    let waits = rows.standing(channel.standing)?;
    Ok(channel.code.is_some() && waits.is_some_and(|row| row.state == unpaired))
}

/// The chat `channel` is paired with, and whoever is spoken to there. None
/// while it waits for its code, and once its standing acts no more.
fn paired(rows: &Rows<'_, '_>, channel: &ChannelRow) -> Result<Option<Paired>, Refusal> {
    let (Some(chat), Some(athanor)) = (&channel.chat, rows.athanor(channel.athanor)?) else {
        return Ok(None);
    };
    let (standing, person) = (channel.standing, athanor.person);
    match whose(rows, person, Some(standing)) {
        Ok(_) => Ok(Some(Paired {
            channel: standing,
            chat: chat.clone(),
            caller: Caller::Standing(StandingCaller {
                standing,
                person,
                ingress: None,
            }),
        })),
        Err(why) if why.class == Class::Unauthenticated => Ok(None),
        // Trouble of the home's own says nothing of the chat.
        Err(why) => Err(why),
    }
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
        kind: StandingKind::Channel,
        state: StandingState::Suspended(UNPAIRED.to_owned()),
        effects: crate::authority::tables().effects(StandingKind::Channel),
        signing: None,
        rev: 1,
        made_at: now,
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
        paired_by: None,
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
        entry.athanor == athanor && entry.live() && entry.kind == CredentialKind::Chat
    });
    entry.map(drop).ok_or(NO_BOT)
}

/// The chat of `athanor`'s person whose standing is `id`. Anyone else's is
/// not found, as one that never was.
fn theirs(rows: &Rows<'_, '_>, athanor: AthanorId, id: StandingId) -> Result<ChannelRow, Refusal> {
    let row = rows.channel(id)?.filter(|row| row.athanor == athanor);
    row.ok_or(NO_CHAT)
}

/// How its person has a chat, once they changed it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Kept {
    pub(crate) allow_once: bool,
    /// Whether it does nothing until its person has it go on.
    pub(crate) paused: bool,
}

/// Whether what `said` asks of a chat only takes authority away from it as
/// it stands: it has nothing go on and lets nothing be allowed once, and it
/// pauses a chat of `athanor`'s that acts, or takes back that one of theirs
/// which has not ended may allow once. Of anyone else's chat, of one that
/// never was and of one it would leave as it is, it takes nothing away. Nor
/// does it where it asks beside for a pause the chat does not take, one
/// that is suspended for anything else: all of that call is refused
/// (`update`).
pub(crate) fn only_takes_away(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    said: &ChannelUpdateArgs,
) -> Result<bool, Refusal> {
    if said.paused == Some(false) || said.allow_once == Some(true) {
        return Ok(false);
    }
    let channel = rows.channel(said.channel)?;
    let (Some(channel), Some(standing)) = (channel, rows.standing(said.channel)?) else {
        return Ok(false);
    };
    if channel.athanor != athanor {
        return Ok(false);
    }
    let acts = standing.state == StandingState::Active;
    let is_paused = standing.state == StandingState::Suspended(PAUSED.to_owned());
    let pauses = said.paused == Some(true) && acts;
    let takes_back = said.allow_once == Some(false)
        && channel.allow_once
        && standing.state != StandingState::Revoked;
    let pause_is_taken = said.paused.is_none() || acts || is_paused;
    Ok((pauses || takes_back) && pause_is_taken)
}

/// Has the chat `id` allow once or not, and pauses it or has it go on. What
/// is not said stays as it is.
pub(crate) fn update(
    core: &Core,
    tx: &WriteTx<'_>,
    athanor: AthanorId,
    id: StandingId,
    allow_once: Option<bool>,
    paused: Option<bool>,
) -> Result<Kept, Refusal> {
    let rows = core.rows_mut(tx);
    let mut row = theirs(&rows, athanor, id)?;
    if ended(&rows, &row)? {
        return Err(CHAT_ENDED);
    }
    if let Some(allow_once) = allow_once {
        row.allow_once = allow_once;
        rows.set_channel(&row)?;
    }
    if let Some(paused) = paused {
        let turn = if paused {
            Turn::Suspend(PAUSED)
        } else {
            Turn::GiveBack(By::Person)
        };
        let standing = rows.standing(id)?.ok_or(NO_CHAT)?;
        standings::change(core, tx, standing, turn)?;
    }
    let stands = rows.standing(id)?.ok_or(NO_CHAT)?.state;
    Ok(Kept {
        allow_once: row.allow_once,
        paused: stands == StandingState::Suspended(PAUSED.to_owned()),
    })
}

/// Ends the chat `id` for good.
pub(crate) fn revoke(
    core: &Core,
    tx: &WriteTx<'_>,
    athanor: AthanorId,
    id: StandingId,
) -> Result<(), Refusal> {
    let row = theirs(&core.rows(tx), athanor, id)?;
    end(core, tx, row)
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
    pub async fn live(&self) -> Result<Vec<Channel>, Refusal> {
        let core = self.core.clone();
        let carried = self.core.store.write(Lane::Normal, move |tx| {
            let (rows, now) = (core.rows_mut(tx), tx.now().0);
            let mut live = Vec::new();
            for row in rows.channels()? {
                let waits = pending(&rows, &row)?;
                let late = |code: &PendingCode| now >= code.expires_at;
                if waits && row.code.as_ref().is_some_and(late) {
                    end(&core, tx, row)?;
                    continue;
                }
                let paired = paired(&rows, &row)?;
                if waits || paired.is_some() {
                    live.push(Channel {
                        channel: row.standing,
                        platform: row.platform,
                        bot: row.bot,
                        paired,
                    });
                }
            }
            Ok::<_, Refusal>(live)
        });
        carried.await
    }

    /// Who wrote `written`, as the rows have it now.
    pub async fn writer(&self, written: &Written) -> Result<Writer, Refusal> {
        let (core, written) = (self.core.clone(), written.clone());
        let found = self.core.store.read(move |tx| {
            let rows = core.rows(tx);
            for row in rows.channels()?.iter().filter(|row| written.is_from(row)) {
                if let Some(paired) = paired(&rows, row)? {
                    return Ok(if row.paired_by.as_ref() == Some(&written.message) {
                        Writer::TheirCode(paired)
                    } else {
                        Writer::Theirs(paired)
                    });
                }
            }
            Ok::<_, Refusal>(Writer::Stranger)
        });
        found.await
    }

    /// Binds the chat `written` is from to whoever asked for `code`, lets the
    /// standing act and keeps which message paired it, in one commit: that
    /// message is known for what it was, however often it comes. A code works
    /// once, and a wrong one is counted: the pairing ends with the fifth, as
    /// it does when its time is up. A chat that is somebody's already guesses
    /// at nothing by what is written there, and one that is paired anew is
    /// carried by the channel it was paired by before no more, whether that
    /// acts or is suspended: given back, it would carry the chat twice.
    pub async fn redeem(&self, written: &Written, code: Secret<String>) -> Result<Paired, Refusal> {
        let given = hashed(code.expose_secret());
        drop(code);
        let (core, written) = (self.core.clone(), written.clone());
        // A try that pairs nothing is counted, and the count is kept.
        let redeemed = self.core.store.write(Lane::Normal, move |tx| {
            let (rows, now) = (core.rows_mut(tx), tx.now().0);
            let tried = Tried::code(&written);
            if let Err(why) = core.judge.may(&rows, &tried, tx.now()) {
                return Ok(Err(why));
            }
            // Whether or not a code waits, whoever guesses is counted.
            let pairs_nothing = |known: bool| {
                if !known {
                    core.judge.counts(&rows, &tried, tx.now())?;
                }
                Ok(Err(NOT_PAIRED))
            };
            let (mut waiting, mut theirs, mut known) = (None, Vec::new(), false);
            for row in rows
                .channels()?
                .into_iter()
                .filter(|row| written.is_to(row))
            {
                if pending(&rows, &row)? {
                    waiting = Some(row);
                } else if written.is_from(&row) && !ended(&rows, &row)? {
                    known |= paired(&rows, &row)?.is_some();
                    theirs.push(row);
                }
            }
            // One code of a bot is live at most.
            let waiting = waiting.and_then(|row| row.code.clone().map(|code| (row, code)));
            let Some((mut row, mut code)) = waiting else {
                return pairs_nothing(known);
            };
            if now >= code.expires_at {
                end(&core, tx, row)?;
                return pairs_nothing(known);
            }
            if !eq_ct(given.as_bytes(), code.hash.as_bytes()) {
                if !known {
                    code.tries += 1;
                    if code.tries >= MAX_TRIES {
                        end(&core, tx, row)?;
                    } else {
                        row.code = Some(code);
                        rows.set_channel(&row)?;
                    }
                }
                return pairs_nothing(known);
            }
            let Some(standing) = rows.standing(row.standing)? else {
                return pairs_nothing(known);
            };
            let Written {
                chat,
                user,
                message,
                ..
            } = written;
            (row.chat, row.user, row.code) = (Some(chat), Some(user), None);
            row.paired_by = Some(message);
            standings::change(&core, tx, standing, Turn::GiveBack(By::Chat))?;
            // Whoever asked for the code still stands in the home.
            let Some(paired) = paired(&rows, &row)? else {
                return Err(NOT_PAIRED);
            };
            rows.set_channel(&row)?;
            for earlier in theirs {
                end(&core, tx, earlier)?;
            }
            rows.signal(CHANNELS);
            Ok::<_, Refusal>(Ok(paired))
        });
        redeemed.await?
    }
}

/// A new pairing code, for its person alone to see.
pub(crate) fn code() -> Result<String, Refusal> {
    entropy::code()
}
