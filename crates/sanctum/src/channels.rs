// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Pairing a chat with a person, and knowing them by it afterwards.
//!
//! A chat is carried by a bridge of this home's, which brings its messages
//! here, or by whoever holds the token its person was given for it. The
//! second calls as anyone does, by that token and nothing else, and is the
//! same chat to the Gate: it reaches its person's Aqua and no more.

use std::fmt::Display;
use std::sync::Arc;

use arca::{Head, Lane, WriteTx};
use prima::chat::{Credential, Need, Platform};
use prima::confirm::Unconfirmable;
use prima::dest::{Destination, HostPattern, Method};
use prima::digest::Digest;
use prima::json;
use prima::secret::{Secret, eq_ct};
use prima::teller::CredentialKind;
use prima::{
    AthanorId, Class, EntryId, Ingress, OpDecl, Operation as _, Reason, Refusal, Stage, StandingId,
    b64,
};

use crate::Core;
use crate::authority::StandingKind;
use crate::cards::Arguments;
use crate::custody::{NOT_SIGNED, Verified};
use crate::deck;
use crate::entropy;
use crate::gate::{Caller, NOBODY, StandingCaller};
use crate::live::whose;
use crate::ops::ChannelPair;
use crate::ops::channel::{ChannelPairArgs, ChannelUpdateArgs};
use crate::people::known_by;
use crate::ports::Chats;
use crate::rates::{Client, Kind, Tried};
use crate::rows::{
    Bridged, Carried, ChannelRow, EntryRow, PendingCode, StandingRow, StandingState,
    Through as Place,
};
use crate::standings::{self, By, NO_SIGNING_SECRET, PAUSED, Turn, UNPAIRED};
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
    "This chat isn't connected to anyone on this CYFR.",
);
const NO_CHAT: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("channel_not_found"),
    "You have no such chat.",
);
const CHAT_ENDED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("channel_ended"),
    "This chat is no longer connected.",
);
const NO_BOT: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("bot_not_found"),
    "You have no such bot token under Settings → Credentials.",
);
const NO_OPENER: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("opener_not_found"),
    "You have no such token to connect with under Settings → Credentials.",
);
const NOT_CARRIED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("chat_app_not_carried"),
    "This CYFR can't connect to that chat app.",
);
/// What a chat app does not need is refused as what it lacks is: its person
/// would think that it is in use.
const OTHER_CREDENTIALS: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("channel_credentials_mismatch"),
    "Slack also needs a token to connect with, and WhatsApp a signing secret. Other chat apps \
     need neither.",
);
/// Said to whoever asks whether an address is a chat's, whatever is wrong.
const NOT_ASKED_SO: Refusal = Refusal::new(
    Class::Unauthenticated,
    Reason::new("delivery_refused"),
    "Nothing here accepts this delivery.",
);
/// Said of what a paired chat wrote, delivered to the address of one that
/// still waits for its code: it is taken once that has sent it.
const ONLY_A_CODE: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("channel_unpaired"),
    "This chat is waiting for its code.",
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
    "You have connected as many chat apps this way as you can. Disconnect one first.",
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
/// code itself stays with whoever shows it to its person, and so does the
/// token its platform is to show, where there is one.
pub(crate) struct Drawn {
    pub(crate) standing: [u8; 10],
    pub(crate) code: Digest,
    pub(crate) verify: Option<Digest>,
}

/// What a chat is paired through: its platform, the bot there, and what that
/// platform takes beside.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Through {
    pub(crate) platform: Platform,
    pub(crate) bot: EntryId,
    /// The token the platform is connected to with.
    pub(crate) opener: Option<EntryId>,
    /// The secret the platform signs with.
    pub(crate) signer: Option<EntryId>,
}

/// Whether `platform` posts what is written to a home, once it was shown
/// the home's own token.
pub(crate) const fn posts(platform: Platform) -> bool {
    match platform {
        Platform::WhatsApp => true,
        Platform::Telegram | Platform::Slack | Platform::Discord => false,
    }
}

/// Whether `platform` is connected to with another token than a bot's.
const fn has_opener(platform: Platform) -> bool {
    match platform {
        Platform::Slack => true,
        Platform::Telegram | Platform::Discord | Platform::WhatsApp => false,
    }
}

impl From<&ChannelPairArgs> for Through {
    fn from(args: &ChannelPairArgs) -> Self {
        use crate::ops::channel::Platform as Named;
        Self {
            platform: match args.platform {
                Named::Telegram => Platform::Telegram,
                Named::Slack => Platform::Slack,
                Named::Discord => Platform::Discord,
                Named::Whatsapp => Platform::WhatsApp,
            },
            bot: args.bot,
            opener: args.opened_with,
            signer: args.signed_with,
        }
    }
}

/// Why a credential that may be sent to `held` carries no chat of `platform`,
/// whose bridge has it go as `need` says: it goes elsewhere, or elsewhere in
/// a request. It names all it needs, and of the hosts what is lacking: its
/// person typed where it may go, and types it again.
fn goes_elsewhere(platform: Platform, need: &Need, held: &Destination) -> Refusal {
    let (token, reason) = match need.with {
        Credential::Bot => ("bot's token", "bot_destination_mismatch"),
        Credential::Opener => ("token to connect with", "opener_destination_mismatch"),
    };
    let Destination {
        hosts,
        port,
        methods,
        paths,
        ..
    } = &need.to;
    let is_held = |host: &&HostPattern| held.hosts.iter().any(|it| host.is_within(it));
    let (known, lacking): (Vec<_>, Vec<_>) = hosts.iter().partition(is_held);
    // Where each host is one it may go to, it is how it goes there.
    let hosts = if lacking.is_empty() { known } else { lacking };
    let hosts: Vec<_> = hosts.into_iter().map(|host| at(host, *port)).collect();
    let methods: Vec<_> = methods.iter().map(Method::word).collect();
    let below = paths
        .first()
        .map_or_else(|| "any path".to_owned(), |path| format!("the path {path}"));
    let message = format!(
        "{} needs the {token} sent as {} by {} to {} at {below}, and this credential isn't \
         allowed to. That can't be widened afterwards: replace the token, and allow it then.",
        platform.name(),
        need.placement,
        methods.join(" and "),
        hosts.join(" and "),
    );
    Refusal {
        message: message.into(),
        ..Refusal::new(Class::InvalidArgument, Reason::new(reason), "")
    }
}

/// Fails for a call of `channel.pair` that could pair nothing: nobody is
/// asked to sign for it. Any other operation is none of this.
pub(crate) fn may_be_paired(
    chats: &Chats,
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    decl: &OpDecl,
    asked: Arguments<'_>,
) -> Result<(), Refusal> {
    if decl.name != ChannelPair::NAME {
        return Ok(());
    }
    let written = json::write(&json::Value::Object(asked.0.clone()));
    let args: ChannelPairArgs = serde_json::from_str(&written)
        .map_err(|_| crate::cards::unshowable(&Unconfirmable::PreviewMismatch))?;
    let theirs = Through::from(&args).is_theirs(chats, rows, athanor);
    theirs.map_err(|why| why.at(Stage::Fresh))
}

impl Through {
    /// Fails unless its platform is one of `chats` and it names just what
    /// that takes, each a live credential of `athanor`'s own vault, of the
    /// kind it is used as, and one that may go everywhere the platform's
    /// bridge sends it and goes where in a request the platform reads it.
    /// What a platform signs with goes nowhere.
    pub(crate) fn is_theirs(
        &self,
        chats: &Chats,
        rows: &Rows<'_, '_>,
        athanor: AthanorId,
    ) -> Result<(), Refusal> {
        let needs = chats.get(&self.platform).ok_or(NOT_CARRIED)?;
        let taken = (has_opener(self.platform), posts(self.platform));
        if (self.opener.is_some(), self.signer.is_some()) != taken {
            return Err(OTHER_CREDENTIALS);
        }
        for (named, kind, goes, none) in [
            (
                Some(self.bot),
                CredentialKind::Chat,
                Some(Credential::Bot),
                NO_BOT,
            ),
            (
                self.opener,
                CredentialKind::Chat,
                Some(Credential::Opener),
                NO_OPENER,
            ),
            (
                self.signer,
                CredentialKind::Signing,
                None,
                NO_SIGNING_SECRET,
            ),
        ] {
            let Some(entry) = named else {
                continue;
            };
            let found = credential(rows, athanor, entry, kind)?.ok_or(none)?;
            if let Some(need) = goes.and_then(|with| unmet(needs, with, &found)) {
                return Err(goes_elsewhere(self.platform, need, &found.destination));
            }
        }
        Ok(())
    }
}

/// The first of `needs` of a token `with` that `token` does not meet: it may
/// not go everywhere the bridge sends it, or goes elsewhere in a request than
/// the platform reads it.
fn unmet<'n>(needs: &'n [Need], with: Credential, token: &EntryRow) -> Option<&'n Need> {
    let goes_so = |need: &Need| {
        token.placement.as_ref() == Some(&need.placement) && need.to.is_within(&token.destination)
    };
    let mut needs = needs.iter().filter(|need| need.with == with);
    needs.find(|need| !goes_so(need))
}

/// `host` as a person reads where something is sent: with its port where that is
/// not the usual one.
pub(crate) fn at(host: &impl Display, port: u16) -> String {
    match port {
        443 => host.to_string(),
        port => format!("{host}:{port}"),
    }
}

/// Whether `token` is one that a bridge can use `with` a chat of `platform`.
fn is_fit(chats: &Chats, platform: Platform, with: Credential, token: &EntryRow) -> bool {
    let is_one = token.live() && token.kind == CredentialKind::Chat;
    let needs = chats.get(&platform).filter(|_| is_one);
    needs.is_some_and(|needs| unmet(needs, with, token).is_none())
}

/// Whether `entry` is in use, and what somebody signs with.
pub(crate) fn signs(entry: &EntryRow) -> bool {
    entry.live() && entry.kind == CredentialKind::Signing
}

/// Whether the chat `bridged`, whose platform signs with `signer` if it signs,
/// has all that it goes by once `stands` is what its entry holds. None for one
/// that has no use for that.
pub(crate) fn goes_with(
    chats: &Chats,
    rows: &Rows<'_, '_>,
    (bridged, signer): (&Bridged, Option<EntryId>),
    stands: &EntryRow,
) -> Result<Option<bool>, Refusal> {
    let uses = [
        (Some(bridged.bot), Some(Credential::Bot)),
        (bridged.opener, Some(Credential::Opener)),
        (signer, None),
    ];
    if !uses.iter().any(|(named, _)| *named == Some(stands.id)) {
        return Ok(None);
    }
    for (named, with) in uses {
        let Some(named) = named else {
            continue;
        };
        let there = if named == stands.id {
            Some(stands.clone())
        } else {
            let own = |it: &EntryRow| it.athanor == stands.athanor;
            rows.entry(named)?.filter(own)
        };
        let serves = there.is_some_and(|it| match with {
            Some(with) => is_fit(chats, bridged.platform, with, &it),
            None => signs(&it),
        });
        if !serves {
            return Ok(Some(false));
        }
    }
    Ok(Some(true))
}

/// The token `with` that `athanor`'s chat `bridged` goes by, if it is one its
/// bridge can use as it is now. Its person may have stored another in its
/// place since they paired the chat.
pub(crate) fn token_carried(
    chats: &Chats,
    rows: &Rows<'_, '_>,
    (athanor, bridged): (AthanorId, &Bridged),
    with: Credential,
) -> Result<Option<EntryRow>, Refusal> {
    let named = match with {
        Credential::Bot => Some(bridged.bot),
        Credential::Opener => bridged.opener,
    };
    let Some(named) = named else {
        return Ok(None);
    };
    let token = credential(rows, athanor, named, CredentialKind::Chat)?;
    Ok(token.filter(|token| is_fit(chats, bridged.platform, with, token)))
}

/// Whether `channel` has every token it goes by. One that is no bridge's goes
/// by none.
pub(crate) fn has_its_tokens(
    chats: &Chats,
    rows: &Rows<'_, '_>,
    channel: &ChannelRow,
) -> Result<bool, Refusal> {
    let Some(bridged) = channel.bridged() else {
        return Ok(true);
    };
    let opener = bridged.opener.map(|_| Credential::Opener);
    for with in [Some(Credential::Bot), opener].into_iter().flatten() {
        if token_carried(chats, rows, (channel.athanor, bridged), with)?.is_none() {
            return Ok(false);
        }
    }
    Ok(true)
}

/// The credential `entry` of `athanor`'s own vault, if it is in use and of
/// this kind.
pub(crate) fn credential(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    entry: EntryId,
    kind: CredentialKind,
) -> Result<Option<EntryRow>, Refusal> {
    let found = rows.entry(entry)?;
    Ok(found.filter(|it| it.athanor == athanor && it.live() && it.kind == kind))
}

/// A channel a bridge carries now.
pub(crate) struct OnItsWay {
    pub(crate) athanor: AthanorId,
    pub(crate) bridged: Bridged,
    /// Whether it still waits to send its code.
    pub(crate) waits: bool,
}

/// Whether a chat in `state` is carried: one that is paired and acts, and
/// one that still `waits` to send its code. One that is suspended for
/// anything else is carried nothing, whatever code it kept.
fn carries(state: &StandingState, waits: bool) -> bool {
    match state {
        StandingState::Active => true,
        StandingState::Suspended(reason) => waits && reason == UNPAIRED,
        StandingState::Revoked => false,
    }
}

/// The channel `standing`, while it is carried: its person is let in and
/// their athanor live, and it acts or can still send its code. None for any
/// other, and for what no bridge carries. While its person's account cannot
/// be read it waits with whatever else they are reached by, and is refused.
pub(crate) fn carried(
    rows: &Rows<'_, '_>,
    standing: StandingId,
    now: u64,
) -> Result<Option<OnItsWay>, Refusal> {
    let (Some(row), Some(channel)) = (rows.standing(standing)?, rows.channel(standing)?) else {
        return Ok(None);
    };
    let (Some(bridged), Some(athanor)) = (channel.bridged(), rows.athanor(row.athanor)?) else {
        return Ok(None);
    };
    match whose(rows, athanor.person, None) {
        Err(why) if why.class == Class::Unauthenticated => return Ok(None),
        found => drop(found?),
    }
    crate::people::unpaused(rows, athanor.person, Some(standing))?;
    let code = bridged.code.as_ref();
    let waits = code.is_some_and(|code| now < code.expires_at);
    Ok(carries(&row.state, waits).then(|| OnItsWay {
        athanor: row.athanor,
        bridged: bridged.clone(),
        waits: row.state != StandingState::Active,
    }))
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

/// Whether a channel still waits for its code, whose time is up at `now`.
fn is_late(rows: &Rows<'_, '_>, channel: &ChannelRow, now: u64) -> Result<bool, Refusal> {
    let code = channel.bridged().and_then(|it| it.code.as_ref());
    Ok(code.is_some_and(|code| now >= code.expires_at) && pending(rows, channel)?)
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
    through: Through,
    drawn: &Drawn,
) -> Result<Unpaired, Refusal> {
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    let Through {
        platform,
        bot,
        opener,
        signer,
    } = through;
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
        signing: signer,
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
            opener,
            verify: drawn.verify,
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
/// is not said stays as it is. What was allowed once there and nobody did yet ends as it
/// may allow nothing more.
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
        if !allow_once {
            deck::lapse_at(&rows, athanor, Place::Chat(id))?;
        }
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

/// What a platform posted to the address of one channel, its signature
/// checked: that channel, and the bot its own row says it is to. What was
/// posted says neither.
#[derive(Clone, Copy)]
pub struct Posted {
    pub platform: Platform,
    pub bot: EntryId,
    to: StandingId,
}

pub struct Channels {
    core: Arc<Core>,
    client: Client,
    /// Where what is written was posted, where a platform posts it.
    posted: Option<StandingId>,
}

/// Whether what `written` says is taken for no more than a code: it was
/// posted to the address of a chat that still waits for its own. Refused
/// where that address is no chat's of this bot any more.
fn only_a_code(
    rows: &Rows<'_, '_>,
    posted: Option<StandingId>,
    written: &Written,
    now: u64,
) -> Result<bool, Refusal> {
    let Some(to) = posted else {
        return Ok(false);
    };
    let to = carried(rows, to, now)?.filter(|it| written.is_to(&it.bridged));
    Ok(to.ok_or(NOT_SIGNED)?.waits)
}

impl Channels {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self {
            core,
            client: Client::default(),
            posted: None,
        }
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
        core.may(&tried)?;
        let found = self
            .core
            .store
            .read(move |tx| core.judge.token(&core.rows(tx), &given).map_err(alike));
        let (standing, person) = match found.await {
            Err(why) if why.class == Class::Unauthenticated => {
                self.core.count(&[tried])?;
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

    /// What was posted to a channel's address, by the secret that signed it:
    /// `verified` is the teller's word that it was. Refused as what nobody
    /// signed once that channel is carried no more.
    pub async fn posted(&self, verified: &Verified) -> Result<Posted, Refusal> {
        let (core, to) = (self.core.clone(), verified.standing());
        let found = self.core.store.read(move |tx| {
            let bridged = carried(&core.rows(tx), to, tx.now().0)?.map(|it| it.bridged);
            let bridged = bridged.filter(|it| posts(it.platform)).ok_or(NOT_SIGNED)?;
            Ok::<_, Refusal>(Posted {
                platform: bridged.platform,
                bot: bridged.bot,
                to,
            })
        });
        found.await
    }

    /// Whether what was posted is looked at for more than a code: the channel
    /// it was posted to is paired and acts, as the rows have it now. Refused
    /// where it waits for its code still, and where it is carried no more.
    pub async fn takes_more_than_a_code(&self, posted: &Posted) -> Result<(), Refusal> {
        let (core, to) = (self.core.clone(), posted.to);
        let found = self.core.store.read(move |tx| {
            let carried = carried(&core.rows(tx), to, tx.now().0)?.ok_or(NOT_SIGNED)?;
            (!carried.waits).then_some(()).ok_or(ONLY_A_CODE)
        });
        found.await
    }

    /// The same for what is written in `posted`: held to the channel it was
    /// posted to for as long as each message of it is looked at. One that
    /// waits for its code takes that, and nothing its person wrote.
    pub fn by_post(self, posted: &Posted) -> Self {
        Self {
            posted: Some(posted.to),
            ..self
        }
    }

    /// Whether `token` is what `platform` was given to show when it asks
    /// whether an address is `channel`'s. A channel that is carried no more,
    /// one of another platform, one that never was and a wrong token are
    /// refused alike, and counted by where they come from.
    pub async fn is_address_of(
        &self,
        platform: Platform,
        channel: StandingId,
        token: &Secret<String>,
    ) -> Result<(), Refusal> {
        let given = Digest::of(token.expose_secret().as_bytes());
        let (core, tried) = (self.core.clone(), Tried::from(self.client, Kind::Token));
        core.may(&tried)?;
        let found = self.core.store.read(move |tx| {
            let carried = match carried(&core.rows(tx), channel, tx.now().0) {
                // Whose account cannot be read is nobody's to know.
                Err(why) if why.class == Class::Unavailable => return Err(NOT_ASKED_SO),
                carried => carried?,
            };
            let kept = carried.filter(|it| it.bridged.platform == platform);
            let kept = kept.and_then(|it| it.bridged.verify);
            let same = kept.is_some_and(|kept| eq_ct(kept.as_bytes(), given.as_bytes()));
            same.then_some(()).ok_or(NOT_ASKED_SO)
        });
        match found.await {
            Err(why) if why.class == Class::Unauthenticated => {
                self.core.count(&[tried])?;
                Err(why)
            }
            found => found,
        }
    }

    /// Those of `channels` that ended for good. One that is paused may be given
    /// back.
    pub async fn ended(&self, channels: Vec<StandingId>) -> Result<Vec<StandingId>, Refusal> {
        let core = self.core.clone();
        let over = self.core.store.read(move |tx| {
            let (rows, mut over) = (core.rows(tx), Vec::new());
            for channel in channels {
                let is_over = match rows.channel(channel)? {
                    Some(row) => ended(&rows, &row)?,
                    None => true,
                };
                if is_over {
                    over.push(channel);
                }
            }
            Ok(over)
        });
        over.await
    }

    /// Every channel a bridge should be carrying now, paired or waiting for
    /// its code. One whose code's time is up ends here, and is not among
    /// them. That only takes away, so all of it is so on a home whose storage is
    /// depleted too.
    pub async fn live(&self) -> Result<Vec<Channel>, Refusal> {
        let core = self.core.clone();
        let carried = self.core.store.read(move |tx| {
            let (rows, now) = (core.rows(tx), tx.now().0);
            let (mut live, mut late) = (Vec::new(), false);
            for row in rows.channels()? {
                let Some(bridged) = row.bridged() else {
                    continue;
                };
                if is_late(&rows, &row, now)? {
                    late = true;
                    continue;
                }
                let paired = paired(&rows, &row)?;
                if paired.is_some() || pending(&rows, &row)? {
                    live.push(Channel {
                        channel: row.standing,
                        platform: bridged.platform,
                        bot: bridged.bot,
                        paired,
                    });
                }
            }
            Ok::<_, Refusal>((live, late))
        });
        let (live, late) = carried.await?;
        if late {
            let core = self.core.clone();
            let ended = self.core.store.write(Lane::Control, move |tx| {
                let (rows, now) = (core.rows_mut(tx), tx.now().0);
                for row in rows.channels()? {
                    if is_late(&rows, &row, now)? {
                        end(&core, tx, row)?;
                    }
                }
                Ok::<_, Refusal>(())
            });
            ended.await?;
        }
        Ok(live)
    }

    /// Who wrote `written`, as the rows have it now.
    pub async fn writer(&self, written: &Written) -> Result<Writer, Refusal> {
        let (core, written, posted) = (self.core.clone(), written.clone(), self.posted);
        let found = self.core.store.read(move |tx| {
            let rows = core.rows(tx);
            let only_a_code = only_a_code(&rows, posted, &written, tx.now().0)?;
            for row in &rows.channels()? {
                let Some(bridged) = row.bridged().filter(|it| written.is_from(it)) else {
                    continue;
                };
                if let Some(paired) = paired(&rows, row)? {
                    if only_a_code {
                        return Err(ONLY_A_CODE);
                    }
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
        let (core, written, posted) = (self.core.clone(), written.clone(), self.posted);
        // A try that pairs nothing is counted, and the count is kept.
        let redeemed = self.core.store.write(Lane::Normal, move |tx| {
            let (rows, now) = (core.rows_mut(tx), tx.now().0);
            only_a_code(&rows, posted, &written, now)?;
            let tried = Tried::code(&written);
            if let Err(why) = core.may(&tried) {
                return Ok(Err(why));
            }
            // Whether or not a code waits, whoever guesses is counted.
            let pairs_nothing = |known: bool| {
                if !known {
                    core.count(&[tried])?;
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_chat_is_carried_while_it_acts_or_waits_to_send_its_code() {
        let suspended = |reason: &str| StandingState::Suspended(reason.to_owned());
        assert!(carries(&StandingState::Active, false));
        assert!(carries(&suspended("unpaired"), true));
        assert!(!carries(&suspended("unpaired"), false));
        for reason in ["paused", "person_denied", "athanor_archived", "restore"] {
            assert!(!carries(&suspended(reason), true), "{reason}");
        }
        assert!(!carries(&StandingState::Revoked, true));
    }
}
