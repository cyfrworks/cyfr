// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Pairing a chat with a person, and knowing them by it afterwards.
//!
//! A chat is carried by a bridge of this home's, which brings its messages
//! here, or by whoever holds the token its person was given for it. The
//! second calls as anyone does, by that token and nothing else, and is the
//! same chat to the Gate: it reaches its person's Aqua and no more.

use std::sync::Arc;

use arca::{Head, Lane, WriteTx};
use prima::chat::Platform;
use prima::digest::Digest;
use prima::secret::{Secret, eq_ct};
use prima::teller::CredentialKind;
use prima::{AthanorId, Class, EntryId, Ingress, Reason, Refusal, StandingId, b64};

use crate::Core;
use crate::authority::StandingKind;
use crate::entropy;
use crate::gate::{Caller, NOBODY, StandingCaller};
use crate::live::whose;
use crate::ops::channel::ChannelUpdateArgs;
use crate::people::known_by;
use crate::rates::{Client, Kind, Tried};
use crate::rows::{Bridged, Carried, ChannelRow, PendingCode, StandingRow, StandingState};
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
    /// Whether `it` is a channel of the bot this was written to.
    fn is_to(&self, it: &Bridged) -> bool {
        it.platform == self.platform && it.bot == self.bot
    }

    /// Whether `it` is that of the chat this was written in, by whom it was
    /// paired there.
    fn is_from(&self, it: &Bridged) -> bool {
        self.is_to(it)
            && it.chat.as_ref() == Some(&self.chat)
            && it.user.as_ref() == Some(&self.user)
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

/// How many random bytes a chat's token is.
const TOKEN_BYTES: usize = 32;
/// The most chats of one person's that call with a token.
const MAX_TOKENS: usize = 64;

const TOO_MANY: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("too_many_channels"),
    "You have as many chat apps as you can connect so. End one first.",
);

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
    if let Carried::Bridge(bridged) = &mut channel.by
        && bridged.code.take().is_some()
    {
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
    let has_code = channel.bridged().is_some_and(|it| it.code.is_some());
    Ok(has_code && waits.is_some_and(|row| row.state == unpaired))
}

/// The chat `channel` is paired with, and whoever is spoken to there. None
/// while it waits for its code, and once its standing acts no more.
fn paired(rows: &Rows<'_, '_>, channel: &ChannelRow) -> Result<Option<Paired>, Refusal> {
    let chat = channel.bridged().and_then(|it| it.chat.as_ref());
    let (Some(chat), Some(athanor)) = (chat, rows.athanor(channel.athanor)?) else {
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
        let of_bot = |it: &Bridged| (it.platform, it.bot) == (platform, bot);
        let same = earlier.athanor == athanor && earlier.bridged().is_some_and(of_bot);
        if same && pending(&rows, &earlier)? {
            end(core, tx, earlier)?;
        }
    }
    let standing = StandingRow {
        id: StandingId::mint(now, drawn.standing),
        athanor,
        kind: StandingKind::Channel,
        state: StandingState::Suspended(UNPAIRED.to_owned()),
        signing: None,
        rev: 1,
        made_at: now,
    };
    rows.add_standing(&standing)?;
    let expires_at = now + CODE_MS;
    rows.add_channel(&ChannelRow {
        standing: standing.id,
        athanor,
        allow_once: false,
        by: Carried::Bridge(Bridged {
            platform,
            bot,
            chat: None,
            user: None,
            paired_by: None,
            code: Some(PendingCode {
                hash: drawn.code,
                expires_at,
                tries: 0,
            }),
        }),
    })?;
    rows.signal(CHANNELS);
    Ok(Unpaired {
        channel: standing.id,
        expires_at,
    })
}

/// A new token for a chat, for its person alone to see.
pub(crate) fn token() -> Result<String, Refusal> {
    let mut drawn = entropy::bytes::<TOKEN_BYTES>()?;
    let token = b64::encode_url(&drawn);
    drawn.fill(0);
    Ok(token)
}

/// Makes a chat that whoever holds its token carries, which acts from this
/// commit on. Of the token it keeps `hash` alone.
pub(crate) fn create(
    core: &Core,
    tx: &WriteTx<'_>,
    athanor: AthanorId,
    (label, hash): (String, Digest),
    drawn: [u8; 10],
) -> Result<StandingId, Refusal> {
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    if rows.channels_by_token(athanor)? >= MAX_TOKENS {
        return Err(TOO_MANY);
    }
    let standing = StandingRow {
        id: StandingId::mint(now, drawn),
        athanor,
        kind: StandingKind::Channel,
        state: StandingState::Active,
        signing: None,
        rev: 1,
        made_at: now,
    };
    rows.add_standing(&standing)?;
    rows.add_channel(&ChannelRow {
        standing: standing.id,
        athanor,
        allow_once: false,
        by: Carried::Token { label, hash },
    })?;
    Ok(standing.id)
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
    client: Client,
}

impl Channels {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        let client = Client::default();
        Self { core, client }
    }

    /// The same for whoever reaches the home from `client`: the tokens they
    /// present that are none are counted by it.
    pub fn at(self, client: Client) -> Self {
        Self { client, ..self }
    }

    /// The chat whose token `token` is, presented at `ingress`: its person's,
    /// while it acts and the home lets them in. A text that is no token, a
    /// token nobody has, and that of a chat that is suspended or has ended
    /// are refused alike. Whoever presented too many of those is refused
    /// before the next is looked at, whichever it is.
    pub async fn token(&self, token: &Secret<String>, ingress: Ingress) -> Result<Caller, Refusal> {
        let given = known_by(token);
        let (core, tried) = (self.core.clone(), Tried::from(self.client, Kind::Token));
        let found = self.core.store.read(move |tx| {
            let rows = core.rows(tx);
            core.judge.may(&rows, &tried, tx.now())?;
            core.judge.token(&rows, &given).map_err(alike)
        });
        let (standing, person) = match found.await {
            Err(why) if why.class == Class::Unauthenticated => {
                self.core.count(vec![tried]).await?;
                return Err(why);
            }
            found => found?,
        };
        Ok(Caller::Standing(StandingCaller {
            standing,
            person,
            ingress: Some(ingress),
        }))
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
                let Some(bridged) = row.bridged().cloned() else {
                    continue;
                };
                let late = |code: &PendingCode| now >= code.expires_at;
                if waits && bridged.code.as_ref().is_some_and(late) {
                    end(&core, tx, row)?;
                    continue;
                }
                let paired = paired(&rows, &row)?;
                if waits || paired.is_some() {
                    live.push(Channel {
                        channel: row.standing,
                        platform: bridged.platform,
                        bot: bridged.bot,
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
            for row in &rows.channels()? {
                let Some(bridged) = row.bridged().filter(|it| written.is_from(it)) else {
                    continue;
                };
                if let Some(paired) = paired(&rows, row)? {
                    return Ok(if bridged.paired_by.as_ref() == Some(&written.message) {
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
            for row in rows.channels()? {
                let Some(bridged) = row.bridged().filter(|it| written.is_to(it)) else {
                    continue;
                };
                if pending(&rows, &row)? {
                    waiting = Some(row);
                } else if written.is_from(bridged) && !ended(&rows, &row)? {
                    known |= paired(&rows, &row)?.is_some();
                    theirs.push(row);
                }
            }
            // One code of a bot is live at most.
            let waiting = waiting.and_then(|row| {
                let bridged = row.bridged()?.clone();
                let code = bridged.code.clone()?;
                Some((row, bridged, code))
            });
            let Some((mut row, mut bridged, mut code)) = waiting else {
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
                        bridged.code = Some(code);
                        row.by = Carried::Bridge(bridged);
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
            row.by = Carried::Bridge(Bridged {
                chat: Some(chat),
                user: Some(user),
                paired_by: Some(message),
                code: None,
                ..bridged
            });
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

/// Everyone who is nobody by the token they present, said alike. Trouble of
/// the home's own says nothing of the token.
fn alike(why: Refusal) -> Refusal {
    if why.class == Class::Unauthenticated {
        NOBODY
    } else {
        why
    }
}

/// A new pairing code, for its person alone to see.
pub(crate) fn code() -> Result<String, Refusal> {
    entropy::code()
}
