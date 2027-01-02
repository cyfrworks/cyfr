// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Sanctum keeps, row by row. `tables` reads and writes them.

use std::fmt;

use arca::StoreError;
use prima::chat::Platform;
use prima::dest::Destination;
use prima::digest::Digest;
use prima::identity::directory::Name;
use prima::link::PeerKey;
use prima::op::CameTo;
use prima::placement::Placement;
use prima::teller::{CredentialKind, Envelope, OauthBinding};
use prima::{
    AthanorId, CardId, EntryId, Ingress, PersonId, Seq, SessionId, ShareId, SharedThreadId,
    StandingId,
};
use serde::{Deserialize, Serialize};

use crate::authority::StandingKind;
use crate::called::quoted;
use crate::cards::Chain;
use crate::ops::system::{AnsweredOn, Verdict};

pub(crate) type Kept<T> = Result<T, StoreError>;

/// One person the home knows.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct PersonRow {
    pub(crate) id: PersonId,
    /// The account's identifier at its directory.
    pub(crate) account: String,
    pub(crate) administrator: bool,
    /// Whether the home lets them in.
    pub(crate) admitted: bool,
    pub(crate) rev: u64,
    /// The account as its log last left it, verified here.
    pub(crate) log: String,
    /// When that log was last read.
    pub(crate) read_at: u64,
    /// How much of what they do waits until it is read again.
    pub(crate) paused: Paused,
    /// The home's last record as the account was last closed, if it ever was.
    /// What they had asked for by then is over, whoever reads the account
    /// since.
    pub(crate) closed_after: Option<Seq>,
    /// Whether the account was not read since a declared restore: what the
    /// snapshot knew of it lets nobody in from elsewhere.
    pub(crate) unread: bool,
}

impl PersonRow {
    /// Has the account be a closed one, until its directory serves its log
    /// again: all of it waits, and no reading of it is believed. What they
    /// were admitted to before stands on the row as it was. `last` is the
    /// home's last record by now.
    pub(crate) fn close(&mut self, last: Seq) {
        (self.paused, self.read_at, self.closed_after) = (Paused::All, 0, Some(last));
        self.rev += 1;
    }

    pub(crate) fn is_closed(&self) -> bool {
        self.paused == Paused::All && self.read_at == 0
    }

    /// Whether the account was closed since what `record` recorded was asked
    /// for. No clock is asked, which may be set back.
    pub(crate) fn closed_since(&self, record: Seq) -> bool {
        self.closed_after.is_some_and(|last| record <= last)
    }

    /// Whether they administer the home: someone it lets in, whose account
    /// is not closed.
    pub(crate) fn administers(&self) -> bool {
        self.administrator && self.admitted && !self.is_closed()
    }
}

/// How much of a person's waits while their account cannot be read.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) enum Paused {
    No,
    /// What they are reached by: from outside by a chat and a webhook, and
    /// by others here through what they share. Whoever is on the home's own
    /// machine goes on beside them.
    Reached,
    /// All of it: a session or a device of theirs is at an address others
    /// reach.
    All,
}

impl Paused {
    pub(crate) const fn number(self) -> u64 {
        match self {
            Self::No => 0,
            Self::Reached => 1,
            Self::All => 2,
        }
    }

    pub(crate) const fn of(number: u64) -> Option<Self> {
        match number {
            0 => Some(Self::No),
            1 => Some(Self::Reached),
            2 => Some(Self::All),
            _ => None,
        }
    }
}

/// Where an athanor stands. One that is archived opens again when its
/// person is let in again, and one that is being erased never does.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum AthanorState {
    Live,
    Archived,
    Purging,
}

/// A person's one athanor.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct AthanorRow {
    pub(crate) id: AthanorId,
    pub(crate) person: PersonId,
    pub(crate) name: String,
    pub(crate) state: AthanorState,
    pub(crate) rev: u64,
    /// When it was last archived.
    pub(crate) archived_at: Option<u64>,
}

impl AthanorRow {
    pub(crate) fn live(&self) -> bool {
        self.state == AthanorState::Live
    }
}

/// Which of the two a shared thread is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ThreadKind {
    Group,
    /// Of two people, who have one between them.
    Pair,
}

/// Where a shared thread stands. One nobody sits in is closed, and one that
/// is being erased opens no more.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ThreadState {
    Open,
    Closed,
    Purging,
}

/// One shared thread: a place people sit in.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct SharedThreadRow {
    pub(crate) id: SharedThreadId,
    pub(crate) kind: ThreadKind,
    pub(crate) title: String,
    /// The two a pair is of, the lesser id first.
    pub(crate) pair_of: Option<(PersonId, PersonId)>,
    pub(crate) creator: PersonId,
    pub(crate) state: ThreadState,
    /// Rises whenever someone is seated: another audience.
    pub(crate) audience_rev: u64,
    /// Rises whenever who sits there changes.
    pub(crate) rev: u64,
    pub(crate) closed_at: Option<u64>,
    /// The key of its creator's call that made it, if that had one.
    pub(crate) made_under: Option<String>,
}

/// One person's seat in one shared thread.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct SeatRow {
    pub(crate) thread: SharedThreadId,
    pub(crate) person: PersonId,
    /// Whether what is said there reaches their Aqua.
    pub(crate) aqua_listens: bool,
    /// Whether they put the thread away, for themselves alone.
    pub(crate) archived: bool,
    pub(crate) seated_at: u64,
    /// The thread's revision that gave them the seat.
    pub(crate) since: u64,
}

/// What the door keeps of one account or one invitation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Door {
    /// The account may come in.
    Allow,
    /// The account may not.
    Deny,
    /// Whoever brings the code this is the hash of may come in, once,
    /// until then.
    Invitation {
        token: Digest,
        label: String,
        expires_at: u64,
    },
}

/// One row of the door. A rule's id is its account, and an invitation's is
/// its own.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct DoorRow {
    pub(crate) id: String,
    pub(crate) door: Door,
    pub(crate) by: PersonId,
    pub(crate) at: u64,
}

/// One signed-in session. The token itself is nowhere.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct SessionRow {
    pub(crate) id: SessionId,
    pub(crate) token: Digest,
    pub(crate) person: PersonId,
    /// The address the browser signed in at.
    pub(crate) address: String,
    /// The account key that signed it in.
    pub(crate) signer: Digest,
    pub(crate) ingress: Ingress,
    /// The device that unlocked it, and locks it.
    pub(crate) device: Option<Digest>,
    pub(crate) opened_at: u64,
    pub(crate) expires_at: u64,
    /// On a computer that isn't its person's: when it is over though a page of it is
    /// open. Until then it goes on with that.
    pub(crate) at_latest: Option<u64>,
    pub(crate) ended: bool,
}

/// Where a person is: on a device of theirs, whichever session it is in, in one session
/// of a browser's that no device unlocked, or in a chat, by its standing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) enum Through {
    Device(Digest),
    Session(SessionId),
    Chat(StandingId),
}

impl Through {
    pub(crate) fn parse(kept: &str) -> Option<Self> {
        let session = || SessionId::parse(kept).ok().map(Self::Session);
        let chat = || StandingId::parse(kept).ok().map(Self::Chat);
        let device = Digest::parse(kept).ok().map(Self::Device);
        device.or_else(session).or_else(chat)
    }
}

impl fmt::Display for Through {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Device(kid) => kid.fmt(f),
            Self::Session(id) => id.fmt(f),
            Self::Chat(id) => id.fmt(f),
        }
    }
}

impl SessionRow {
    /// What its person calls by in it.
    pub(crate) fn through(&self) -> Through {
        self.device
            .map_or(Through::Session(self.id), Through::Device)
    }
}

/// Where a device stands with its person.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum DeviceState {
    Admitted,
    /// A declared restore put it out, until its person lets it back in or removes it.
    Suspended,
    /// Its person removed it, or what it stood on ended.
    Removed,
}

/// One device that was let in here, by the id of its key.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct DeviceRow {
    pub(crate) kid: Digest,
    /// Its public key, of which that is the digest.
    pub(crate) key: [u8; 32],
    pub(crate) person: PersonId,
    /// What its person knows it by: what it called itself as they let it in.
    pub(crate) name: String,
    /// What it calls itself since, where that is another name.
    pub(crate) calls_itself: Option<String>,
    /// The certificate the home issued it last. None while it is not let in.
    pub(crate) certificate: Option<String>,
    /// The passkey that let it in last.
    pub(crate) signer: Digest,
    pub(crate) state: DeviceState,
    /// Since when it stands so.
    pub(crate) at: u64,
    /// When it was last here, as far as the home wrote that down: as it was let
    /// in, connected, got another certificate, opened a window or was last
    /// connected. A device that is connected is here now, whatever this says.
    pub(crate) here_at: u64,
}

/// The home's setup token, as it is kept: its digest alone.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct SetupRow {
    pub(crate) token: Digest,
    /// When it was spent. None while it waits for whoever opens it.
    pub(crate) spent_at: Option<u64>,
    pub(crate) at: u64,
}

/// Someone the home knows, with what it last read of their name.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct NamedRow {
    pub(crate) person: PersonId,
    /// The account's identifier at its directory.
    pub(crate) account: String,
    /// None for an account that held none then, and for one never read.
    pub(crate) name: Option<Name>,
}

/// One installation that came in through the link, by its tunnel key.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct LinkPeerRow {
    pub(crate) key: PeerKey,
    pub(crate) person: PersonId,
    /// The device that was let in through it last.
    pub(crate) device: Digest,
    pub(crate) at: u64,
}

/// Whether a standing acts.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum StandingState {
    Active,
    /// Why it waits: `unpaired`, until its chat sends the code.
    Suspended(String),
    Revoked,
}

impl StandingState {
    /// What `contracts/authority.json` calls it.
    pub(crate) const fn word(&self) -> &'static str {
        match self {
            Self::Active => "active",
            Self::Suspended(_) => "suspended",
            Self::Revoked => "revoked",
        }
    }
}

/// What acts for a person who is not there: a chat, a schedule, a webhook or
/// a feed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct StandingRow {
    pub(crate) id: StandingId,
    pub(crate) athanor: AthanorId,
    pub(crate) kind: StandingKind,
    pub(crate) state: StandingState,
    /// The credential whose secret signs what is sent to it.
    pub(crate) signing: Option<EntryId>,
    pub(crate) rev: u64,
    pub(crate) made_at: u64,
}

/// A pairing code that waits to be sent. Only its hash is kept.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct PendingCode {
    pub(crate) hash: Digest,
    pub(crate) expires_at: u64,
    pub(crate) tries: u32,
}

/// One chat of a standing.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ChannelRow {
    pub(crate) standing: StandingId,
    pub(crate) athanor: AthanorId,
    pub(crate) allow_once: bool,
    pub(crate) by: Carried,
}

/// Who carries a chat's messages between its app and the home.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Carried {
    Bridge(Bridged),
    /// Whoever holds its token. The token itself is nowhere.
    Token {
        /// What its person calls the chat app.
        label: String,
        hash: Digest,
    },
}

/// A chat that a bridge of this home's carries, through a bot.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Bridged {
    pub(crate) platform: Platform,
    /// The vault entry that holds the bot's token.
    pub(crate) bot: EntryId,
    /// The one that holds the token Slack is connected to with.
    pub(crate) opener: Option<EntryId>,
    /// Of what WhatsApp shows when it asks whether an address is this
    /// chat's. The token itself is nowhere.
    pub(crate) verify: Option<Digest>,
    /// The platform's own ids, once paired.
    pub(crate) chat: Option<String>,
    pub(crate) user: Option<String>,
    /// And its id of the message that held the code, which says nothing else.
    pub(crate) paired_by: Option<String>,
    pub(crate) code: Option<PendingCode>,
}

impl ChannelRow {
    /// What its person knows it by: what they call the app that holds its
    /// token, or its platform and the platform's own id of it. None for one
    /// that never sent its code.
    pub(crate) fn called(&self) -> Option<String> {
        match &self.by {
            Carried::Token { label, .. } => Some(quoted(label)),
            Carried::Bridge(it) => {
                let chat = quoted(it.chat.as_deref()?);
                Some(format!("{} {chat}", it.platform.name()))
            }
        }
    }

    pub(crate) fn bridged(&self) -> Option<&Bridged> {
        match &self.by {
            Carried::Bridge(bridged) => Some(bridged),
            Carried::Token { .. } => None,
        }
    }

    /// Whether it is known who writes there. A chat of a bridge's is once it
    /// sent its code, and whoever holds a token was given it by its person.
    pub(crate) fn is_known(&self) -> bool {
        self.bridged().is_none_or(|bridged| bridged.chat.is_some())
    }
}

/// Where a credential stands.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum EntryState {
    Live,
    /// A restore suspended it, until its person gives it back.
    Suspended,
    Revoked,
    /// Its person is at the provider's page: it holds no tokens yet.
    Authorizing,
}

/// A grant that waits for its person to come back from the provider.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct PendingGrant {
    /// Of what they come back with.
    pub(crate) hash: Digest,
    /// What the teller sealed for this attempt.
    pub(crate) attempt: Envelope,
    pub(crate) asked: AskedGrant,
    pub(crate) expires_at: u64,
}

/// What an account is to be once its person has allowed it, as they signed
/// for it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct AskedGrant {
    /// The client's credential whose binding the attempt is sealed under.
    pub(crate) client: EntryId,
    pub(crate) client_revision: u64,
    /// Which revision of the account its tokens are.
    pub(crate) revision: u64,
    pub(crate) name: String,
    pub(crate) provider: String,
    pub(crate) destination: Destination,
    pub(crate) placement: Placement,
    pub(crate) oauth: OauthBinding,
    pub(crate) scopes: Vec<String>,
    /// Where the provider sends its person back to.
    pub(crate) redirect_uri: String,
    /// What their card said of what stands there now, if anything did
    /// (`instead`).
    pub(crate) instead: Option<Digest>,
    /// The session that asked, which alone may bring what they come back
    /// with.
    pub(crate) session: SessionId,
}

/// What is known of a credential. Its secret is in its envelopes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct EntryRow {
    pub(crate) id: EntryId,
    pub(crate) athanor: AthanorId,
    pub(crate) name: String,
    pub(crate) kind: CredentialKind,
    /// Who it is an account or a key at, where its person said.
    pub(crate) provider: Option<String>,
    pub(crate) destination: Destination,
    /// The one place of a request it goes in, or none for one that goes in
    /// no request.
    pub(crate) placement: Option<Placement>,
    pub(crate) disclosable: bool,
    /// Whether it is offered first where several fit.
    pub(crate) preferred: bool,
    pub(crate) state: EntryState,
    pub(crate) revision: u64,
    /// The revision its person last entered it as, or authorized or narrowed
    /// it as. Those after are the home's renewing an account's tokens.
    pub(crate) entered: u64,
    /// For an account and a client: the client's own name at the provider,
    /// and where tokens are traded.
    pub(crate) oauth: Option<OauthBinding>,
    /// For a client: the page its provider asks a person's leave on.
    pub(crate) sign_in_url: Option<String>,
    /// What it was granted, and until when its token is good.
    pub(crate) scopes: Vec<String>,
    pub(crate) expires_at: Option<u64>,
    pub(crate) grant: Option<PendingGrant>,
}

impl EntryRow {
    /// Whether it may be attached now.
    pub(crate) fn live(&self) -> bool {
        self.state == EntryState::Live
    }

    /// Whether whoever says `name` means it, in upper case or in lower: a
    /// manifest names a credential so, and no two of a vault are called the
    /// same.
    pub(crate) fn is_called(&self, name: &str) -> bool {
        self.name.eq_ignore_ascii_case(name)
    }
}

/// Whom a share is with.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Audience {
    Person(PersonId),
    /// Whoever sits in the thread at each use, while its owner does.
    Thread(SharedThreadId),
    /// Everyone the home lets in.
    Everyone,
}

/// One owner's leave for others to use one thing of theirs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ShareRow {
    pub(crate) id: ShareId,
    /// The owner's.
    pub(crate) athanor: AthanorId,
    /// The credential of theirs it is of.
    pub(crate) entry: EntryId,
    pub(crate) audience: Audience,
    /// The most uses a day by each person, and by everyone together. None
    /// is no cap, and nothing is used under one of zero.
    pub(crate) cap_each: Option<u64>,
    pub(crate) cap_all: Option<u64>,
    pub(crate) live: bool,
    pub(crate) made_at: u64,
    /// Raised by every change to it.
    pub(crate) revision: u64,
}

/// How often one person used one share on one day.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct ShareUse {
    pub(crate) share: ShareId,
    pub(crate) person: PersonId,
    /// The day, counted from the epoch.
    pub(crate) day: u64,
    pub(crate) uses: u64,
}

/// That a field of a credential was disclosed to one attempt or session.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct DisclosureRow {
    pub(crate) athanor: AthanorId,
    /// Who may read it, as its owner names them.
    pub(crate) recipient: String,
    pub(crate) entry: EntryId,
    pub(crate) revision: u64,
    pub(crate) field: String,
    pub(crate) at: u64,
}

/// How the home is set up, as JSON, and how often that changed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct SettingsRow {
    pub(crate) settings: String,
    pub(crate) revision: u64,
}

/// Which question a card asks.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum CardKind {
    Line,
    /// What a reagent asks leave for itself.
    Ask,
    Fresh,
    /// Something its person is told, and puts away: what a restore suspended, or
    /// that a device of theirs was let in.
    News,
}

/// Where a card stands.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum CardState {
    Open,
    Left,
    Settled,
    /// Settled, and what it allowed was done.
    Spent,
    Expired,
    Withdrawn,
}

/// A version whose code asks a line, or started what does, as the line's card keeps
/// it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Asking {
    pub(crate) manifest: Digest,
    /// The tool it is, as it stands now (`cards::Code`).
    pub(crate) tool: Option<Digest>,
}

impl Asking {
    pub(crate) fn of(chain: &Chain) -> Vec<Self> {
        let links = chain.links().iter();
        links
            .map(|link| Self {
                manifest: link.code.manifest,
                tool: link.code.tool,
            })
            .collect()
    }
}

/// Whom something is always allowed: a tool, or one tool after another where each
/// started the next. This is the one rule for whom an answer for good covers, and
/// whoever looks one up, gives one, or takes one back goes by it.
///
/// It covers the very tools it was given to, in their order: what a tool may by
/// itself it may not for another that started it, nor the other way round. A tool
/// that starts itself is one tool. And nothing is always allowed where any of them is
/// a version that nobody chose.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Grantee(Vec<Digest>);

impl Grantee {
    /// Of these tools, each started by the one before it.
    pub(crate) fn of(tools: impl IntoIterator<Item = Option<Digest>>) -> Option<Self> {
        let mut tools: Vec<_> = tools.into_iter().collect::<Option<_>>()?;
        tools.dedup();
        (!tools.is_empty()).then_some(Self(tools))
    }

    /// One that nothing else started, or what a signature gave something
    /// (`cards::Defined::caller`).
    pub(crate) fn one(tool: Digest) -> Self {
        Self(vec![tool])
    }

    pub(crate) fn tools(&self) -> &[Digest] {
        &self.0
    }

    /// As its row names it, in which each tool stands whole.
    pub(crate) fn parse(text: &str) -> Option<Self> {
        let tools = text.split(' ').map(|it| Digest::parse(it).ok());
        Self::of(tools)
    }
}

impl fmt::Display for Grantee {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        for (at, tool) in self.0.iter().enumerate() {
            let before = if at == 0 { "" } else { " " };
            write!(f, "{before}{tool}")?;
        }
        Ok(())
    }
}

/// One card.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct CardRow {
    pub(crate) id: CardId,
    pub(crate) athanor: AthanorId,
    pub(crate) kind: CardKind,
    /// Who asked: an attempt of a run or a turn for a line
    /// (`deck::asker`), the operation for a confirmation.
    pub(crate) asker: String,
    /// The asker's own number for the call. None for a confirmation.
    pub(crate) number: Option<u64>,
    /// Of exactly what is asked.
    pub(crate) digest: Digest,
    /// The code that asks a line, after all that it was started by
    /// (`cards::Chain`). Nothing for any other card.
    pub(crate) code: Vec<Asking>,
    pub(crate) line: Option<String>,
    /// The credential a line would attach.
    pub(crate) entry: Option<EntryId>,
    /// How that credential stood as it was asked about (`deck::bound`). Of a
    /// confirmation, how what it defines stood, and each credential that gives
    /// (`deck::Stands`).
    pub(crate) stood: Option<Digest>,
    /// What the card shows, as JSON: a line's words and facts, or the
    /// request a confirmation's person signs.
    pub(crate) shown: String,
    /// Where a line would speak, and how its audience stood when it asked.
    pub(crate) thread: Option<SharedThreadId>,
    pub(crate) audience_rev: Option<u64>,
    pub(crate) revision: u64,
    pub(crate) state: CardState,
    pub(crate) verdict: Option<Verdict>,
    pub(crate) deadline: Option<u64>,
    /// The place of its last change among every change to any card.
    pub(crate) seq: u64,
    /// Who alone is asked it, whichever other devices and sessions its person
    /// has. None for a card that every surface of theirs is asked.
    pub(crate) asked_of: Option<Through>,
    /// Who is not told of it, of all that its person is signed in by: the device
    /// that it tells them of, and whatever session that opened.
    pub(crate) kept_from: Option<Through>,
    /// Where one that tells of a device was put away, by each for itself alone.
    pub(crate) put_away: Vec<Through>,
    /// Where its person answered it.
    pub(crate) answered_on: Option<AnsweredOn>,
    /// The device, the session or the chat that answered it.
    pub(crate) answered_through: Option<Through>,
    /// The key that signed it: a passkey of theirs, or a device's.
    pub(crate) signed_by: Option<Digest>,
}

impl CardRow {
    /// Whom what it asks is always allowed once its person says so, and by whose
    /// answers it is allowed already. None for what nobody can always be allowed.
    pub(crate) fn grantee(&self) -> Option<Grantee> {
        Grantee::of(self.code.iter().map(|it| it.tool))
    }

    /// Whether the very code of `chain` asked it, whichever tool each was then.
    pub(crate) fn is_by(&self, chain: &Chain) -> bool {
        let asked = self.code.iter().map(|it| it.manifest);
        asked.eq(chain.links().iter().map(|it| it.code.manifest))
    }

    /// Where its person allowed once what it asks, if they did. What they signed for is of
    /// no place: it goes by the key that signed it.
    pub(crate) fn allowed_once_at(&self) -> Option<Through> {
        let is_once = self.verdict == Some(Verdict::AllowOnce);
        self.answered_through.filter(|_| is_once)
    }

    /// Whether what it asks may still come to be done by it at `now`: it waits
    /// for its person, or has their signature, which nothing has used.
    pub(crate) fn goes_on(&self, now: u64) -> bool {
        let is_signed = self.state == CardState::Settled && self.verdict == Some(Verdict::Sign);
        let goes_on = self.state == CardState::Open || is_signed;
        goes_on && self.deadline.is_none_or(|deadline| now < deadline)
    }
}

/// One change to one card: what was so of it from then until its next.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct CardEvent {
    /// Its place among every change to any card.
    pub(crate) seq: u64,
    pub(crate) athanor: AthanorId,
    pub(crate) card: CardId,
    pub(crate) revision: u64,
    pub(crate) state: CardState,
    pub(crate) verdict: Option<Verdict>,
    pub(crate) deadline: Option<u64>,
}

impl CardEvent {
    /// The change that left `row` as it is.
    pub(crate) fn of(row: &CardRow) -> Self {
        Self {
            seq: row.seq,
            athanor: row.athanor,
            card: row.id,
            revision: row.revision,
            state: row.state,
            verdict: row.verdict,
            deadline: row.deadline,
        }
    }
}

/// What a person always allows: one kind of line, by one caller or by any.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct AnswerRow {
    /// What its person names it by to take it back.
    pub(crate) id: String,
    pub(crate) athanor: AthanorId,
    /// None for an answer to any caller.
    pub(crate) caller: Option<Grantee>,
    /// Exactly what it answers: the line as its card kept it.
    pub(crate) line: String,
    /// Which of the lines it is.
    pub(crate) kind: String,
    pub(crate) entry: Option<EntryId>,
    pub(crate) share: Option<ShareId>,
    /// For what is said aloud: where, and to which audience.
    pub(crate) thread: Option<SharedThreadId>,
    pub(crate) audience_rev: Option<u64>,
    /// How the credential it names stood when it was given.
    pub(crate) bound: Option<Digest>,
    /// Who asks, and what it is about, as its person reads them.
    pub(crate) named: String,
    pub(crate) about: String,
    pub(crate) until: Option<u64>,
    /// The tool server or the program it was signed for with
    /// (`Defined::word`). None for an answer to a card.
    pub(crate) definition: Option<String>,
}

/// One decision of the Gate. What was asked is never in it, and its digest only
/// where the call holds its key. It has its caller's key as that was written,
/// so it is not one to print.
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct DecisionRow {
    /// Its number among the home's, which is told to nobody.
    pub(crate) id: u64,
    pub(crate) person: PersonId,
    /// Its number among its person's own, by which they are told of it: it
    /// says nothing of what others do.
    pub(crate) place: u64,
    /// Who acted, as JSON.
    pub(crate) actor: Option<String>,
    pub(crate) named: String,
    pub(crate) stream: bool,
    pub(crate) scope: Option<String>,
    /// Of the arguments of a call that holds its key, which tells the same call
    /// from another one under it, and is what says that it holds it: the call
    /// was admitted, is made once, and did not end because its right had. Of
    /// any other call nobody would read it, and it would say a short secret to
    /// whoever tries until they have it.
    pub(crate) digest: Option<Digest>,
    pub(crate) idem: Option<String>,
    pub(crate) admitted: bool,
    /// Why it was refused, as JSON: by the Gate, or by its owner once it
    /// ended.
    pub(crate) refusal: Option<String>,
    pub(crate) at: u64,
    /// None while an admitted call has not ended.
    pub(crate) ended_at: Option<u64>,
    /// What it came to, of one that was answered.
    pub(crate) came_to: Option<CameTo>,
    /// The scopes the answer was read from, as JSON: of a call that holds
    /// its key and was answered, for whoever makes it again.
    pub(crate) read_scopes: Option<String>,
    /// How many more calls of its caller it stands for: those of the same
    /// name that came after it, by `ended_at`, ended as it did and were only
    /// counted (`tally`).
    pub(crate) more: u64,
    /// The card it waits for, or answers, where that is asked of one device or
    /// session alone: nobody else is told of it until that is over.
    pub(crate) card: Option<CardId>,
}
