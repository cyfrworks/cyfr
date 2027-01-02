// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The cards as rows: how one is raised, what it shows, who may answer it
//! with what, and what becomes of it.

use std::collections::{BTreeSet, HashSet};
use std::marker::PhantomData;

use arca::{AthanorRead, Head, OutboxRecord, RecordKind, ReserveState, StoreError, Tx, WriteTx};
use prima::chat::{Below, CardFact, Credential, Platform};
use prima::confirm::{Detail, MAX_ITEMS, Preview, Record, Reference};
use prima::dest::{self, Destination, Method, Scheme, Target};
use prima::digest::Digest;
use prima::entry::EntryKind;
use prima::file::MAX_PATH_BYTES;
use prima::identity::grammar::{self, Address, Home};
use prima::identity::sign_in::{LIFETIME_MS, Purpose, Request, fragment};
use prima::json::{self, Value};
use prima::link::is_private_host;
use prima::op::{Fresh, Reduces, Resource, TurnCard};
use prima::placement::Placement;
use prima::teller::{CredentialKind, SessionOwner};
use prima::words::{self, is_unseen, shortened};
use prima::{
    Actor, AthanorId, CardId, Catalog, Class, EntryId, EntryRef, GateRejection, Generation, OpDecl,
    OpName, Operation, PersonId, Reason, Refusal, Revision, RunId, SessionId, ShareId, Stage,
    StandingId,
};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;

use crate::Core;
use crate::authority::{self, LineName, StandingKind};
use crate::called::{self, quoted};
use crate::cards::{
    Allowed, Also, Arguments, Attachable, Checked, Confirmed, Content, Defined, Defining,
    Definition, Disclosure, EntryField, Fact, FactKind, Lent, Line, LineKind, Program, ProgramKey,
    StorageAction, ToolServer, ToolVersion, WRITE_NOT_SHOWN, Withdrawal, credential_sent,
    credential_shown, is_of, one_of_several, pieces, preview, spelled, spelled_but, unshowable,
};
use crate::channels;
use crate::custody::Reader;
use crate::devices;
use crate::entropy;
use crate::flow;
use crate::gate::{Admission, Basis, Execution, Found, Met, Named};
use crate::grants;
use crate::handlers::BINDING;
use crate::instead;
use crate::ops::SystemBroaden;
use crate::ops::system::{self, AnsweredOn, AnsweredOnKind as On, SystemSettleArgs, Verdict};
use crate::people::{self, Belief, JustSigned, RETURN_PATH, signs_for};
use crate::ports::{BegunBy, Credentials, OfTheCrew};
use crate::rows::{
    AnswerRow, Asking, AthanorRow, CardEvent, CardKind, CardRow, CardState, Carried, EntryRow,
    Grantee, Kept, Through,
};
use crate::shares;
use crate::standings;
use crate::tables::{Rows, RowsMut};
use crate::vault::{NO_ENTRY, NOT_NEXT, VaultEntry, known};
use crate::writes::Writes;

/// Rises with every change to any card: whoever shows cards looks again.
pub(crate) const CARDS: Head = Head::new("sanctum.card.raised");

/// Owed whenever a card stops waiting: it was settled, it expired or it was
/// withdrawn. Whoever asked reads the card again and goes on, or ends.
pub const CARD_SETTLED: RecordKind = RecordKind::new("sanctum.card.settled");

/// What a `CARD_SETTLED` record says.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct CardSettled {
    pub card: CardId,
    /// Whether its person said yes.
    pub allowed: bool,
    /// Whether it was withdrawn because what it asked about is not so any more, a
    /// credential that is gone or who reads what would be said, which is said only
    /// where it is so: nobody said no.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub gone: bool,
    /// Whether its time ran out, which is said only where it is so: nobody
    /// answered it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub expired: bool,
}

impl CardSettled {
    /// What whoever asked goes on by.
    pub fn answer(&self) -> CardAnswer {
        if self.expired {
            CardAnswer::Nobody
        } else if self.allowed || self.gone {
            CardAnswer::AsksAgain
        } else {
            CardAnswer::No
        }
    }
}

/// What became of a card, for whoever asked and waits for it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CardAnswer {
    /// It asks again, and is decided then: allowed, told that there is no such
    /// credential, or asked about those who read there now.
    AsksAgain,
    /// It was denied, cancelled, or withdrawn with what it was about.
    No,
    /// Nobody answered it in its time: neither yes nor no.
    Nobody,
}

/// How long a card that something waits for is open, whoever asks: a run, a
/// turn, or a call that needs a signature. One that was left for its person
/// waits for them (`leave`).
pub const WAITS_MS: u64 = 5 * 60 * 1_000;
// What is signed is asked for as a request that is good for as long.
const _: () = assert!(WAITS_MS <= LIFETIME_MS);
/// How long a signature waits for the change it was given for, and what a run
/// was allowed once for the call that asked.
const USE_MS: u64 = 120_000;
/// The same of what a turn was allowed once: it makes that call again as it
/// goes on, and another turn of its thread may go on before it, for an hour.
/// What was allowed ends as that call was made, used or not (`made`).
pub const TURN_USE_MS: u64 = 60 * 60 * 1_000;

/// The most characters of what a surface is handed to have signed.
pub(crate) const MAX_SIGNING_CHARS: usize = 16_384;
pub(crate) const MAX_FACTS: usize = 32;
const MAX_LABEL_CHARS: usize = 80;
pub(crate) const MAX_VALUE_CHARS: usize = 512;
/// Why a line that no card can show whole is refused.
pub(crate) const LINE_NOT_SHOWN: Reason = Reason::new("line_not_shown");
/// How many facts a card has beside those that say where a credential goes.
const BESIDE_WHERE: usize = 8;

// Whatever the vault keeps can be shown whole as it is signed for: a fact for
// each host, and one for any two paths (`filled`).
const _: () = {
    assert!(2 * dest::MAX_PREFIX_BYTES + ", ".len() <= MAX_VALUE_CHARS);
    assert!(dest::MAX_LIST + dest::MAX_LIST.div_ceil(2) + BESIDE_WHERE <= MAX_FACTS);
};

pub(crate) const NOT_FOUND: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("card_not_found"),
    "There is no such card.",
);
const SETTLED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("card_settled"),
    "This card was already answered.",
);
const CHANGED: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("card_changed"),
    "This card changed. Look at it again.",
);
const NOT_HERE: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("verdict_not_allowed_here"),
    "You can't answer this that way from here. Open CYFR to answer it.",
);
const EACH_TIME: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("asked_each_time"),
    "This is asked each time. Allow it once, or deny it.",
);
const NOT_SIGNED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("confirmation_not_signed"),
    "This wasn't confirmed.",
);
/// What a card said of the thing it is for is so no more.
const OUTDATED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("confirmation_outdated"),
    "This changed since the card was shown, so nothing was done. Look at it again.",
);
const USED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("confirmation_used"),
    "This confirmation was already used.",
);
// A change is signed at the address its caller reached the home at: a
// session's, or the one a device connected to. Whoever reached it at none,
// as a chat does, is asked to sign nothing and refused with this.
pub(crate) const NO_SESSION: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("confirmation_needs_session"),
    "Sign in to this CYFR to confirm this.",
)
.at(Stage::Fresh);
const REFUSED: Refusal = Refusal::new(
    Class::Forbidden,
    prima::refusal::CARD_REFUSED,
    "This was denied, so it wasn't done.",
)
.at(Stage::Fresh);
/// Why a call is not made that its person said no to, for whoever asks on a card.
pub const DENIED_BY_PERSON: Reason = Reason::new("line_denied");
const DENIED: Refusal = Refusal::new(Class::Forbidden, DENIED_BY_PERSON, "This wasn't allowed.");
/// Why a call is not made that its person said nothing about: the card for it
/// ran out, or none could be raised that whoever asks could have waited for.
pub const UNANSWERED: Reason = Reason::new("line_unanswered");
const NOBODY_ANSWERED: Refusal = Refusal::new(
    Class::Timeout,
    UNANSWERED,
    "Nobody answered the card for this, so it wasn't done, and it won't be asked again in this \
     turn. Say what is left undone.",
);
const ANOTHER: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("line_number_reused"),
    "This request's number was already used for another one.",
);
pub(crate) const NOT_A_LINE: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("line_without_asker"),
    "Only a run or a turn asks this.",
);
const NO_CREDENTIAL: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("no_credential_fits"),
    "No credential you can use fits this request.",
);
const PLACED_ELSEWHERE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("credential_placed_elsewhere"),
    "That credential is sent in a different way.",
);
const FIELD_UNSAID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("credential_field_unsaid"),
    "A bundle holds several values. Choose which one the program gets.",
);
const FIELD_UNKNOWN: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("credential_field_unknown"),
    "Only a bundle has named values. This credential is a single one: leave the name out, and \
     the program gets that.",
);
const NOT_FOR_SERVER: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("server_credential_elsewhere"),
    "There is no such credential that you can use and that may be sent to this address.",
);
const REGISTRY_CREDENTIAL_GONE: Refusal = Refusal::new(
    Class::SetupRequired,
    Reason::new("registry_credential_gone"),
    "The credential chosen for this registry can no longer be used. Choose another for it under \
     Settings → Registries.",
);
const NOT_FOR_REGISTRY: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("registry_credential_unfit"),
    "Choose a registry login that may be sent to this address with GET and HEAD.",
);
const NO_TOOL: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("tool_not_found"),
    "There is no such tool.",
);
const NOT_ASKED_ABOUT: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("operation_not_asked_about"),
    "This isn't something a card asks about.",
);
const UNDECLARED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("path_undeclared"),
    "This entry isn't allowed to use that path.",
);
const ASKER_OVER: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("asker_over"),
    "The run that asked has ended, so there is nothing to allow once.",
);
const NO_ANSWER: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("answer_not_found"),
    "This is no longer among what you always allow.",
);
pub(crate) const UNSHOWN: Refusal = Refusal::new(
    Class::InvalidArgument,
    LINE_NOT_SHOWN,
    "This can't be shown on a card, so it can't be allowed.",
);
const MORE_THAN_A_CARD: Refusal = Refusal::new(
    Class::InvalidArgument,
    LINE_NOT_SHOWN,
    "This is more than a card can show, so nobody was asked and nothing was done. Do less at once.",
);

/// The same of what so many people read that one card cannot name them all: a
/// person says yes to exactly those who read it.
fn too_many_read(all: usize) -> Refusal {
    Refusal {
        class: Class::InvalidArgument,
        reason: Reason::new("audience_not_shown"),
        message: format!(
            "{all} people can read this thread, more than one card can name, so nobody was \
             asked and nothing was done. Do it in a thread with fewer people."
        )
        .into(),
        stage: MORE_THAN_A_CARD.stage,
    }
}

/// Who asks a line.
const ASKED_BY: &str = "Asked by";
/// What the one is called that answers for a person, whoever of their crew it is.
const THE_ROLE: &str = "Your Aqua";
/// The one fact of a line that every chat of its person is told.
const ASKED_FROM: &str = "Asked from";
/// That of what its person began in CYFR.
const IN_CYFR: &str = "CYFR";

/// What stands between two entries where the first started the other.
const THROUGH: &str = " through ";

/// Whom what `named` is always allowed counts for, where that is more than the one
/// who asked: a person's crew goes by one code (`asking::aqua`), so what one of them
/// may they all may. What is said in a shared thread the Aqua alone says there.
fn all_of(named: &str, is_aloud: bool) -> Option<&'static str> {
    (named == THE_ROLE && !is_aloud).then_some("Your Aqua and everyone in your crew")
}

/// What a card of a line shows.
#[derive(Default, Serialize, Deserialize)]
pub(crate) struct Shown {
    pub(crate) title: String,
    pub(crate) facts: Vec<ShownFact>,
    /// What exactly an ask would do, for as long as it waits.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    payload: Option<String>,
    /// What a write would leave in a file, for as long as it can still be made.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    writes: Option<Writes>,
    /// Whether a chat is told no more than that it is asked: what it does is read
    /// in CYFR alone.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    is_read_here: bool,
    /// What allowing it always would leave.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    always: Option<Always>,
    /// What began whatever asks, where its owner says.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    begun_by: Option<BegunBy>,
    /// Who asks as a chat is told it, where its person's own pages say by what name:
    /// others may read there.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    unnamed: Option<String>,
}

impl Shown {
    /// A card that shows these facts and nothing else.
    pub(crate) fn of(title: String, facts: Vec<ShownFact>) -> Self {
        Self {
            title,
            facts,
            ..Self::default()
        }
    }
}

#[derive(Clone, Serialize, Deserialize)]
pub(crate) struct ShownFact {
    pub(crate) label: String,
    pub(crate) value: String,
    pub(crate) untrusted: bool,
    #[serde(default, skip_serializing_if = "is_plain")]
    pub(crate) kind: FactKind,
}

fn is_plain(kind: &FactKind) -> bool {
    *kind == FactKind::Plain
}

/// What a standing answer to a card's line says beside the line itself.
#[derive(Serialize, Deserialize)]
struct Always {
    /// Who asks, and what each of its lines is an answer about, as its person
    /// reads them.
    caller: String,
    about: Vec<String>,
    /// Which versions of what asks it holds for, where that has some.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    versions: Option<String>,
    /// The share its credential is used by, and how that credential stood.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    share: Option<ShareId>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    bound: Option<Digest>,
}

impl Always {
    /// Whom it counts for, where that is more than what asked: every version of it, or
    /// all of a crew.
    fn whom(&self, is_aloud: bool) -> Option<&str> {
        let all = || all_of(&self.caller, is_aloud);
        self.versions.as_deref().or_else(all)
    }
}

fn shown_of(row: &CardRow) -> Result<Shown, Refusal> {
    let unread = |_| Refusal::from(StoreError::Corrupt { statement: "CARD" });
    serde_json::from_str(&row.shown).map_err(unread)
}

/// From where a card is answered, and what is so there.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Surface {
    pub(crate) of: authority::Surface,
    /// The chat it is, where it is one.
    pub(crate) chat: Option<StandingId>,
    /// The platform a bridge of this home's writes to it on.
    platform: Option<Platform>,
    /// Whether a chat's person enabled it to allow once.
    pub(crate) allows_once: bool,
}

impl Surface {
    /// The home's own kernel, with its person signed in.
    pub(crate) const KERNEL: Self = Self {
        of: authority::Surface::Kernel,
        chat: None,
        platform: None,
        allows_once: false,
    };

    /// The surface a caller found by these rows answers from: a standing's
    /// is its kind's. One that calls nothing by name answers from none.
    pub(crate) fn of(rows: &Rows<'_, '_>, via: Option<StandingId>) -> Result<Self, Refusal> {
        let Some(standing) = via else {
            return Ok(Self::KERNEL);
        };
        let row = rows.standing(standing)?.ok_or(NOT_HERE)?;
        let caller = standings::caller_of(row.kind).ok_or(NOT_HERE)?;
        let of = authority::tables().surface(caller).ok_or(NOT_HERE)?;
        let channel = rows.channel(standing)?;
        let platform = channel.as_ref().and_then(|channel| match &channel.by {
            Carried::Bridge(bridged) => Some(bridged.platform),
            Carried::Token { .. } => None,
        });
        Ok(Self {
            of,
            chat: Some(standing),
            platform,
            allows_once: channel.is_some_and(|channel| channel.allow_once),
        })
    }

    /// Whether it is shown what `row` says of what is asked. The home's own
    /// page is, and a chat of what was begun from it alone. Whatever else
    /// waits was asked for in CYFR or in another chat: what it would do may
    /// say what its person wrote there, and the chat's app reads all that is
    /// said to the chat.
    fn is_told(self, row: &CardRow) -> bool {
        self.chat.is_none_or(|chat| {
            let of_a_line = !matches!(row.kind, CardKind::Fresh);
            let begun_by = of_a_line.then(|| shown_of(row).ok()?.begun_by).flatten();
            begun_by == Some(BegunBy::Standing(chat))
        })
    }

    /// What the card of `row` shows there. A chat is told who asks without the name
    /// that its person gave them.
    fn shows(self, row: &CardRow) -> Result<Shown, Refusal> {
        let mut shown = shown_of(row)?;
        if self.chat.is_some()
            && let Some(unnamed) = shown.unnamed.take()
            && let Some(by) = shown.facts.iter_mut().find(|it| it.label == ASKED_BY)
        {
            by.value = unnamed;
        }
        Ok(shown)
    }

    /// Whether one message there holds all that a card asks. What stands
    /// below that goes with it where there is room. The home's own page has
    /// room for any.
    fn holds(self, asked: (&str, Option<&str>), facts: &[ShownFact]) -> bool {
        let on = |platform: Platform| platform.holds_card(asked, &facts_of(facts));
        self.platform.is_none_or(on)
    }

    /// As many of `facts` as one message there holds beside the word that
    /// there is more, where it is answered, how long, and `link`, with no text
    /// among them that is cut.
    fn told(
        self,
        asked: (&str, Option<&str>),
        mut facts: Vec<ShownFact>,
        link: Option<&str>,
    ) -> Vec<ShownFact> {
        let mut told = Vec::new();
        while let Some(first) = facts.first() {
            // The pieces of one text stand together, and what has one label does.
            let label = first.label.clone();
            let rest = facts.iter().position(|it| !is_of(&it.label, &label));
            let rest = facts.split_off(rest.unwrap_or(facts.len()));
            let next = [&told[..], &facts, &[longer()]].concat();
            let on = |platform: Platform| {
                let below = Below {
                    allows: false,
                    link,
                    left_ms: Some(WAITS_MS),
                };
                let text = platform.card(asked, &facts_of(&next), below);
                text.is_whole
            };
            if !self.platform.is_none_or(on) {
                break;
            }
            told.append(&mut facts);
            facts = rest;
        }
        told.push(longer());
        told
    }
}

/// `facts` as a chat's card is made of them.
fn facts_of(facts: &[ShownFact]) -> Vec<CardFact<'_>> {
    let each = facts.iter().map(|fact| CardFact {
        label: &fact.label,
        value: &fact.value,
        untrusted: fact.untrusted,
    });
    each.collect()
}

/// What a chat is told in the place of all that is read in CYFR alone.
fn elsewhere() -> ShownFact {
    ShownFact {
        label: "What is written".to_owned(),
        value: "Shown only in CYFR. Open this card there to read it.".to_owned(),
        untrusted: false,
        kind: FactKind::Hidden,
    }
}

/// What a chat is told in place of what one message has no room for.
fn longer() -> ShownFact {
    ShownFact {
        label: "More".to_owned(),
        value: "It is too long for a message here. Read all of it in CYFR.".to_owned(),
        untrusted: false,
        kind: FactKind::Plain,
    }
}

/// Whether `surface` is told all that `row` asks, which nobody allows from
/// anywhere else: a chat that takes more than one message for it may be left
/// with the buttons and a part of what they answer, and one whose card says that
/// something is not shown has no more than that. It is of the card alone,
/// which its revision names: neither what the chat may answer nor where its
/// person is signed in, and so where it is led to, makes another of it. One
/// that is told nothing of it, or whose person signs, is not asked about here.
fn is_told_whole(core: &Core, row: &CardRow, surface: Surface) -> Result<bool, Refusal> {
    let asks = matches!(row.kind, CardKind::Line | CardKind::Ask);
    if !asks || !surface.is_told(row) {
        return Ok(true);
    }
    let shown = surface.shows(row)?;
    let is_hidden = shown.facts.iter().any(|it| it.kind == FactKind::Hidden);
    if surface.chat.is_some() && (is_hidden || shown.is_read_here) {
        return Ok(false);
    }
    let sentence = sentence_of_line(&core.catalog, row, true);
    Ok(surface.holds((&*shown.title, sentence.as_deref()), &shown.facts))
}

/// What stands in the line of an operation in the place of its digest's kind,
/// where it would have an entry send somewhere else than now.
const ELSEWHERE: &str = "elsewhere";

/// The card of the settlement tables that a guarded call of `line` is asked
/// on, as the tables say of the one it is: what is allowed once at a time is
/// asked on a card of its own. One they do not know is asked as strictly as
/// any.
fn asked_on(catalog: &Catalog, line: &str) -> authority::Card {
    let what = line.split(':').nth(1).unwrap_or_default();
    let decl = OpName::parse(what).and_then(|name| catalog.operation(&name));
    let turn_card = decl.and_then(|decl| decl.turn_card);
    let entry = entry_of(line).and_then(|it| EntryRef::parse(it).ok());
    let kind = entry.map(|it| it.kind);
    let done = authority::Done {
        what,
        turn_card,
        entry: kind,
        elsewhere: line.split(':').nth(2) == Some(ELSEWHERE),
    };
    let card = line_of(line).and_then(|it| authority::tables().card_of(it, done));
    card.unwrap_or(authority::Card::LineSecret)
}

/// Whether a version that nobody chose asks `row`, or started what does: it is
/// allowed once, and always by nobody.
fn is_of_unchosen(row: &CardRow) -> bool {
    matches!(row.kind, CardKind::Line | CardKind::Ask) && row.grantee().is_none()
}

/// When such a card may be always allowed.
fn once_chosen(row: &CardRow) -> &'static str {
    match row.code.len() {
        0 | 1 => "You can always allow this once you use this version.",
        _ => "You can always allow this once you use these versions of each reagent.",
    }
}

/// The card of the settlement tables that `row` is answered as.
fn answered_as(catalog: &Catalog, row: &CardRow) -> authority::Card {
    if is_of_unchosen(row) {
        return authority::tables().unchosen();
    }
    asked_as(catalog, row)
}

/// The same, whichever version it is that asks.
fn asked_as(catalog: &Catalog, row: &CardRow) -> authority::Card {
    match row.kind {
        CardKind::Line => asked_on(catalog, row.line.as_deref().unwrap_or_default()),
        CardKind::Ask => authority::Card::Ask,
        CardKind::Fresh => authority::Card::FreshConfirmation,
        CardKind::News => authority::Card::News,
    }
}

/// Whether the change a card waits for only takes authority away: a
/// confirmation of an operation its catalog file says so of.
fn reduces(catalog: &Catalog, row: &CardRow) -> bool {
    let asked = OpName::parse(&row.asker).and_then(|name| catalog.operation(&name));
    row.kind == CardKind::Fresh && asked.is_some_and(only_takes)
}

/// Whether `decl` takes authority away and gives none, whatever it is called
/// with.
pub(crate) fn only_takes(decl: &OpDecl) -> bool {
    decl.reduces_authority == Reduces::Yes
}

/// What is so as `surface` answers `row`, with the home's storage as it was
/// last found. Nobody allows from a chat what the chat is not told, or not in
/// one message.
fn circumstances(
    core: &Core,
    row: &CardRow,
    surface: Surface,
) -> Result<authority::Circumstances, Refusal> {
    let allows_once =
        surface.allows_once && surface.is_told(row) && is_told_whole(core, row, surface)?;
    Ok(authority::Circumstances {
        channel_allows_once: allows_once,
        asker_is_over: asker_is_over(row),
        depleted: core.store.reserve() == ReserveState::Depleted,
        reduces_authority: reduces(&core.catalog, row),
    })
}

/// Whether a line is of a write, and does not say what that would leave.
const fn is_unshown(line: &LineKind) -> bool {
    matches!(
        line,
        LineKind::Storage {
            action: StorageAction::Write,
            writes: None,
            ..
        }
    )
}

/// Whether whatever asked `row` goes on no more, however it is answered. A run
/// ends as its card is left for its person (`leave`). A turn waits, and goes
/// on by the answer.
fn asker_is_over(row: &CardRow) -> bool {
    row.state == CardState::Left && row.asker.starts_with(RUN)
}

/// Every verdict `surface` may give the waiting card `row` now, as
/// `contracts/authority.json` lists them. One that is not here is refused,
/// whoever sends it.
pub(crate) fn verdicts(
    core: &Core,
    row: &CardRow,
    surface: Surface,
) -> Result<Vec<Verdict>, Refusal> {
    let so = circumstances(core, row, surface)?;
    Ok(authority::tables().verdicts(answered_as(&core.catalog, row), surface.of, so))
}

/// What a person is told of the change a signed record is for: its
/// operation's own sentence. A pairing's names the chat app that reads what
/// passes through it.
fn sentence_of(catalog: &Catalog, record: &Record) -> Option<String> {
    const THE_APP: &str = "The chat app";
    let decl = catalog.operation(&record.operation)?;
    let sentence = decl.sentence?;
    let app = match record.preview.details.get("platform") {
        Some(Detail::Text(name)) => name,
        Some(Detail::List(_)) | None => THE_APP,
    };
    Some(sentence.replacen(THE_APP, app, 1))
}

/// Which of the lines a line is, by the word its row begins with.
fn line_of<L: DeserializeOwned>(line: &str) -> Option<L> {
    let word = line.split(':').next()?;
    serde_json::from_value(serde_json::Value::String(word.to_owned())).ok()
}

pub(crate) fn waits(row: &CardRow) -> bool {
    matches!(row.state, CardState::Open | CardState::Left)
}

/// Whether `row`'s time is up: a card's to be answered in, and that of a
/// signature, or of what was allowed once, to be used in.
fn lapsed(row: &CardRow, now: u64) -> bool {
    row.deadline.is_some_and(|deadline| now >= deadline)
}

/// Whether `row` still lets on, once, what it asked about. A card that was
/// allowed for good lets nothing on by itself: the standing answer it left
/// does, for as long as that stands.
pub(crate) fn allows_once(row: &CardRow, now: u64) -> bool {
    is_unspent(row) && !lapsed(row, now)
}

/// Whether what `row` allowed once was not done, though it may be too late for
/// that by now: with the clock set back it is not. Whatever takes a yes back
/// ends each of these (`lapse`).
fn is_unspent(row: &CardRow) -> bool {
    row.state == CardState::Settled && row.verdict == Some(Verdict::AllowOnce)
}

/// Why what `row` asked about is not done at `now`, where its person said no to it
/// or answered nothing in its time. A yes is none of these, nor is a card that
/// waits or was withdrawn. Whoever decides a step asks this first, of the card of
/// that very step: nothing that is allowed otherwise comes before it.
pub(crate) fn refused_by(row: &CardRow, now: u64) -> Option<Refusal> {
    if late(row, now) {
        return Some(NOBODY_ANSWERED);
    }
    match (row.state, row.verdict) {
        (CardState::Expired, _) => Some(NOBODY_ANSWERED),
        (CardState::Settled, Some(Verdict::AllowOnce | Verdict::AllowAlways)) => None,
        (CardState::Settled, _) => Some(DENIED),
        (CardState::Open | CardState::Left | CardState::Spent | CardState::Withdrawn, _) => None,
    }
}

/// What was asked on `row`, the card of a step, is done by what its person always
/// allows. So that is the answer to the card where it waits still, and a yes to
/// one use that is on it is used: nobody says no by then to what was done, and
/// nothing is left to do it once more by.
pub(crate) fn done_by_always(rows: &RowsMut<'_, '_>, row: CardRow) -> Kept<()> {
    if waits(&row) {
        return answered_by_always(rows, row, None);
    }
    used(rows, row)
}

/// The same where nobody has to be asked about it any more: where it waits still, that
/// is gone, and no answer to it is made up.
pub(crate) fn done_unasked(rows: &RowsMut<'_, '_>, row: CardRow, now: u64) -> Kept<()> {
    if waits(&row) {
        return gone(rows, row, now);
    }
    used(rows, row)
}

/// Uses a yes to one use that is on `row`, whether or not it was still in time.
fn used(rows: &RowsMut<'_, '_>, mut row: CardRow) -> Kept<()> {
    if is_unspent(&row) {
        row.state = CardState::Spent;
        keep(rows, &mut row)?;
    }
    Ok(())
}

/// Ends the waiting of `row`, whose person always allows what it asks: that is the
/// answer to it, given at `on`. Whoever waits there is told so.
fn answered_by_always(
    rows: &RowsMut<'_, '_>,
    mut row: CardRow,
    on: Option<AnsweredOn>,
) -> Kept<()> {
    row.state = CardState::Settled;
    row.verdict = Some(Verdict::AllowAlways);
    row.answered_on = on;
    close(rows, &mut row)
}

/// Whether the card `by` asked on under `number` is over at `now`, so that the
/// same thing again is another question: what it allowed once was done or is
/// too late, what it allowed for good is the standing answer's to say, or it
/// was withdrawn with what it was about. One that waits, that was refused or
/// that nobody answered in time is not, nor one there is none of.
pub(crate) fn is_used_up(
    rows: &Rows<'_, '_>,
    by: Actor,
    fence: Generation,
    (number, now): (u64, u64),
) -> Result<bool, Refusal> {
    let asker = asker(by, fence).ok_or(NOT_A_LINE)?;
    let person = by.person().ok_or(NOT_A_LINE)?;
    let Some(athanor) = rows.athanor_of(person)? else {
        return Ok(false);
    };
    let row = rows.card_asked(athanor.id, &asker, number)?;
    let is_as_shown = row.as_ref().map(|row| is_as_shown(rows, row));
    let is_as_shown = is_as_shown.transpose()?.unwrap_or(true);
    Ok(row.is_some_and(|row| match row.state {
        CardState::Spent | CardState::Withdrawn => true,
        CardState::Settled => match row.verdict {
            Some(Verdict::AllowOnce) => lapsed(&row, now) || !is_as_shown,
            verdict => verdict == Some(Verdict::AllowAlways),
        },
        CardState::Open | CardState::Left | CardState::Expired => false,
    }))
}

/// Whether the credential `row` asked about, if it asked about one, stands as
/// it did then (`bound`): what its person allowed is the use of that one, once
/// or for good.
fn is_as_shown(rows: &Rows<'_, '_>, row: &CardRow) -> Result<bool, Refusal> {
    let Some(entry) = row.entry else {
        return Ok(true);
    };
    let entry = rows.entry(entry)?.filter(EntryRow::live);
    let stands = entry.as_ref().map(bound).transpose()?;
    Ok(stands.is_some() && stands == row.stood)
}

/// Ends the time in which what was allowed on `row` may be used, however the
/// clock is set from here on. One that was ended so stays as it is.
pub(crate) fn lapse(rows: &RowsMut<'_, '_>, row: &mut CardRow) -> Kept<()> {
    if row.deadline == Some(0) {
        return Ok(());
    }
    row.deadline = Some(0);
    keep(rows, row)
}

/// The same of every call that `athanor`'s person signed for or allowed once, that
/// nobody made yet, and that `ends` says. A card they allowed for good says so by the
/// answer it left, which is not ended by this.
pub(crate) fn lapse_where(
    rows: &RowsMut<'_, '_>,
    athanor: AthanorId,
    ends: impl Fn(&CardRow) -> Kept<bool>,
) -> Kept<()> {
    for mut row in rows.cards_allowed(athanor)? {
        if ends(&row)? {
            lapse(rows, &mut row)?;
        }
    }
    Ok(())
}

/// The same of what was allowed once at `place`, where nobody may say yes any more.
pub(crate) fn lapse_at(rows: &RowsMut<'_, '_>, athanor: AthanorId, place: Through) -> Kept<()> {
    lapse_where(
        rows,
        athanor,
        |row| Ok(row.allowed_once_at() == Some(place)),
    )
}

/// Ends what stands on a passkey of `athanor`'s person that `is_gone` from their account:
/// each call it signed for, or that was allowed once in a session it opened, and that
/// nobody made yet. What was signed for by a device, or allowed on it, goes as that does.
/// What waits for a signature is asked about anew: one that was made before would count
/// where the account lists its passkey again. But a card that was just `signed` waits on,
/// where neither the key that did it is gone nor the passkey that let it in, for a device.
pub(crate) fn end_signed_by(
    rows: &RowsMut<'_, '_>,
    athanor: AthanorId,
    signed: Option<&JustSigned>,
    is_gone: impl Fn(&Digest) -> bool,
) -> Kept<()> {
    lapse_where(rows, athanor, |row| {
        let signed = match row.signed_by {
            Some(signer) => rows.device(&signer)?.is_none() && is_gone(&signer),
            None => false,
        };
        let opened = match row.allowed_once_at() {
            Some(Through::Session(id)) => rows.session(id)?.is_some_and(|it| is_gone(&it.signer)),
            Some(Through::Device(_) | Through::Chat(_)) | None => false,
        };
        Ok(signed || opened)
    })?;
    let counts = |signed: &JustSigned| -> Kept<bool> {
        let device = rows.device(&signed.by)?;
        Ok(!is_gone(&device.map_or(signed.by, |device| device.signer)))
    };
    let signed = match signed {
        Some(signed) if counts(signed)? => Some(signed.card),
        Some(_) | None => None,
    };
    for row in rows.cards_waiting(athanor)? {
        if row.kind == CardKind::Fresh && Some(row.id) != signed {
            withdrawn(rows, row, rows.now())?;
        }
    }
    Ok(())
}

/// What a card of a line that a run asked names its asker by.
const RUN: &str = "run:";
/// The same of a line that a turn asked.
const TURN: &str = "turn:";
/// The operation by which a turn deletes a file or a folder.
const DELETING: &str = "file.delete";
/// The operation by which it has a version of an entry used, which says what
/// becomes of what that asks for.
const CHOOSING: &str = "entry.activate";

/// How the card of a line names who asked it: one attempt of a run, which is
/// its fence, or a turn. A turn's fence rises with each of its steps, and it
/// takes a step to be told the answer: what it was allowed is the turn's.
/// None for whoever asks no line.
pub(crate) fn asker(by: Actor, fence: Generation) -> Option<String> {
    match by {
        Actor::Run { id, .. } => Some(format!("{RUN}{id}:{}", fence.get())),
        Actor::Turn { id, .. } => Some(format!("{TURN}{id}")),
        Actor::Person(_) | Actor::Standing { .. } | Actor::Home => None,
    }
}

/// What became of the card `id` (`Cards::settled`).
pub(crate) fn settled(rows: &Rows<'_, '_>, id: CardId) -> Result<Option<CardSettled>, Refusal> {
    let Some(row) = rows.card(id)?.filter(|row| !waits(row)) else {
        return Ok(None);
    };
    let is_there = |entry| Ok::<_, Refusal>(rows.entry(entry)?.is_some_and(|it| it.live()));
    let is_there = row.entry.map(is_there).transpose()?.unwrap_or(true);
    let there = row.thread.map(|id| rows.thread(id)).transpose()?.flatten();
    let is_to_them = there.is_none_or(|it| Some(it.audience_rev) == row.audience_rev);
    Ok(Some(became(&row, !(is_there && is_to_them))))
}

/// Ends what was allowed once on the card `id`, if nobody used it: the call it
/// was allowed for has been made.
pub(crate) fn made(rows: &RowsMut<'_, '_>, id: CardId) -> Result<(), Refusal> {
    if let Some(mut row) = rows.card(id)?.filter(is_unspent) {
        lapse(rows, &mut row)?;
    }
    Ok(())
}

/// Whether an open card has waited past its time. One that was left for its
/// person waits for them, and no deadline ends it.
pub(crate) fn late(row: &CardRow, now: u64) -> bool {
    row.state == CardState::Open && lapsed(row, now)
}

/// A new card that only tells its person something, as `asker` has it: what it
/// is called, and its facts.
pub(crate) fn news(
    id: CardId,
    athanor: &AthanorRow,
    asker: &str,
    (title, facts): (&str, Vec<ShownFact>),
) -> Kept<CardRow> {
    let shown = Shown::of(title.to_owned(), facts);
    let shown = serde_json::to_string(&shown).map_err(|_| StoreError::Internal)?;
    Ok(CardRow {
        id,
        athanor: athanor.id,
        kind: CardKind::News,
        asker: asker.to_owned(),
        number: None,
        digest: Digest::of(shown.as_bytes()),
        code: Vec::new(),
        line: None,
        entry: None,
        stood: None,
        shown,
        thread: None,
        audience_rev: None,
        revision: 0,
        state: CardState::Open,
        verdict: None,
        deadline: None,
        seq: 0,
        asked_of: None,
        kept_from: None,
        put_away: Vec::new(),
        answered_on: None,
        answered_through: None,
        signed_by: None,
    })
}

/// Keeps a new card, and its raising as the first change to it.
pub(crate) fn raise(rows: &RowsMut<'_, '_>, row: &mut CardRow) -> Kept<()> {
    row.seq = rows.next_card_seq(row.asked_of)?;
    rows.add_card(row)?;
    rows.add_card_event(&CardEvent::of(row))?;
    rows.signal(CARDS);
    Ok(())
}

/// Takes from `row`, which waits no more, what it was to keep no longer than
/// that, or of one whose asker is over what nobody can do any more.
fn forget_passing(row: &mut CardRow) -> Kept<()> {
    // A confirmation keeps the record its person signs, and a restore's list
    // is of names alone.
    if !matches!(row.kind, CardKind::Line | CardKind::Ask) {
        return Ok(());
    }
    let unread = |_| StoreError::Corrupt { statement: "CARD" };
    let mut shown: Shown = serde_json::from_str(&row.shown).map_err(unread)?;
    shown.writes = None;
    if !waits(row) {
        shown.facts.retain(|it| it.kind != FactKind::Passing);
        shown.payload = None;
    }
    row.shown = serde_json::to_string(&shown).map_err(|_| StoreError::Internal)?;
    Ok(())
}

/// Keeps a change to `row`, at the next place among all of them. What it
/// was before stays where it was: whoever reads on from an earlier place
/// is told each change in its order, without what its card was to keep only
/// while it waited (`FactKind::Passing`).
pub(crate) fn keep(rows: &RowsMut<'_, '_>, row: &mut CardRow) -> Kept<()> {
    if !waits(row) || asker_is_over(row) {
        forget_passing(row)?;
    }
    row.revision += 1;
    keep_as_shown(rows, row)
}

/// The same of a change that leaves what the card shows and asks as it is, so
/// that whoever has it open answers it as before.
fn keep_as_shown(rows: &RowsMut<'_, '_>, row: &mut CardRow) -> Kept<()> {
    row.seq = rows.next_card_seq(row.asked_of)?;
    rows.set_card(row)?;
    rows.add_card_event(&CardEvent::of(row))?;
    rows.signal(CARDS);
    Ok(())
}

/// Keeps a change that ends `row`'s waiting, and owes whoever asked a
/// reaction to it.
pub(crate) fn close(rows: &RowsMut<'_, '_>, row: &mut CardRow) -> Kept<()> {
    let settled = became(row, false);
    ends(rows, row, settled)
}

/// What became of `row`, which waits no more, as whoever asked is told it. What it
/// asked about `is_gone` where it was withdrawn for that.
fn became(row: &CardRow, is_gone: bool) -> CardSettled {
    let answered = matches!(row.state, CardState::Settled | CardState::Spent);
    let is_yes = matches!(
        row.verdict,
        Some(Verdict::AllowOnce | Verdict::AllowAlways | Verdict::Sign)
    );
    CardSettled {
        card: row.id,
        allowed: answered && is_yes,
        gone: is_gone && row.state == CardState::Withdrawn,
        expired: row.state == CardState::Expired,
    }
}

/// The same, with what whoever asked is told of it.
fn ends(rows: &RowsMut<'_, '_>, row: &mut CardRow, settled: CardSettled) -> Kept<()> {
    keep(rows, row)?;
    let record = OutboxRecord {
        kind: CARD_SETTLED,
        source_id: row.id.to_string(),
        source_revision: Revision(row.revision),
        payload: serde_json::to_value(settled).map_err(|_| StoreError::Internal)?,
    };
    rows.emit(row.athanor, record)
}

/// `row` as it is at `now`: one that waited past its time has expired, and
/// the rows say so from here on.
pub(crate) fn current(rows: &RowsMut<'_, '_>, mut row: CardRow, now: u64) -> Kept<CardRow> {
    if late(&row, now) {
        row.state = CardState::Expired;
        close(rows, &mut row)?;
    }
    Ok(row)
}

/// Ends the waiting of `row` at `now`, since what it asks about is not to be
/// had by it any more: it is withdrawn, or has expired already.
pub(crate) fn withdrawn(rows: &RowsMut<'_, '_>, row: CardRow, now: u64) -> Kept<()> {
    let mut row = current(rows, row, now)?;
    if waits(&row) {
        row.state = CardState::Withdrawn;
        close(rows, &mut row)?;
    }
    Ok(())
}

fn request_of(row: &CardRow) -> Result<Request, Refusal> {
    let unread = || Refusal::from(StoreError::Corrupt { statement: "CARD" });
    let value = json::read(row.shown.as_bytes()).map_err(|_| unread())?;
    Request::read(&value).map_err(|_| unread())
}

/// The record a confirmation's person signs, and the request that asks
/// them to.
pub(crate) fn signing(row: &CardRow) -> Result<(Request, Box<Record>), Refusal> {
    let request = request_of(row)?;
    match &request.purpose {
        Purpose::Confirm {
            record: Some(record),
            ..
        } => {
            let record = record.clone();
            Ok((request, record))
        }
        Purpose::Confirm { record: None, .. } | Purpose::SignIn | Purpose::LetIn { .. } => {
            Err(StoreError::Corrupt { statement: "CARD" }.into())
        }
    }
}

fn fact(label: &str, value: String) -> system::Fact {
    system::Fact {
        aside: None,
        label: label.to_owned(),
        untrusted: false,
        value,
    }
}

/// What a confirmation shows: every labelled detail of its preview, in the
/// order its record has them, and what it is on where none of them says so.
/// A list that is longer than one fact holds is shown item by item, or as many
/// to a fact as it holds where a card would be too long otherwise. One whose
/// items stand between quotes, which is how its owner has them told apart, is
/// never run together where there is room. What nobody has to judge comes last
/// (`is_aside`): it is there to be signed, and says nothing to whoever reads the
/// rest.
pub(crate) fn confirmation_facts(preview: &Preview) -> Vec<system::Fact> {
    let (asides, said): (Vec<_>, Vec<_>) = preview
        .labels
        .iter()
        .partition(|(name, _)| is_aside(preview, name));
    let shown = |are_filled| {
        let mut facts = details(preview, &said, are_filled);
        // What is called as the call itself names it is said by that name: the ID
        // beside it says nothing more.
        let named = match preview.details.get("name") {
            Some(Detail::Text(name)) => Some(format!("{} (", quoted(name))),
            Some(Detail::List(_)) | None => None,
        };
        let is_named = |on: &str| named.as_deref().is_some_and(|it| on.starts_with(it));
        let resource = preview.resource.iter().filter(|on| !is_named(on));
        let unsaid = resource.filter(|on| facts.iter().all(|fact| fact.value != **on));
        let on: Vec<_> = unsaid.map(|on| fact("On", on.clone())).collect();
        facts.extend(on);
        let asides = details(preview, &asides, are_filled).into_iter();
        facts.extend(asides.map(|fact| system::Fact {
            aside: Some(true),
            ..fact
        }));
        facts
    };
    let facts = shown(false);
    if facts.len() <= MAX_FACTS {
        facts
    } else {
        shown(true)
    }
}

/// Whether the detail `name` of `preview` says how something is done and never
/// what: the digest of what a credential is bound to, in which header of a request
/// it stands, and that it goes over https at the usual port. What is otherwise than
/// it was until now stands beside that. So is the whole key of a device whose code
/// the card shows.
fn is_aside(preview: &Preview, name: &str) -> bool {
    let said = |name: &str| match preview.details.get(name) {
        Some(Detail::Text(text)) => Some(&**text),
        Some(Detail::List(_)) | None => None,
    };
    let changes = |was: &str| preview.details.contains_key(was);
    match name {
        BINDING => true,
        "device" => preview.details.contains_key(devices::CODE),
        "placement" => {
            let place = said(name).and_then(|it| Placement::parse(it).ok());
            place.is_some_and(|it| it.is_header()) && !changes("was_placement")
        }
        "destination_scheme" | "destination_port" => {
            let usual = (Some("https"), Some("443"));
            (said("destination_scheme"), said("destination_port")) == usual && !changes("was_port")
        }
        _ => false,
    }
}

/// The details of `preview` that `labels` name, each under its label.
fn details(preview: &Preview, labels: &[&(String, String)], are_filled: bool) -> Vec<system::Fact> {
    let labelled = labels.iter().filter_map(|(name, label)| {
        let values = values(preview.details.get(name)?, are_filled).into_iter();
        // The title of a thread is what somebody wrote who sits there.
        let is_whom = crate::handlers::says_whom(&preview.operation, name);
        Some(values.map(move |value| system::Fact {
            untrusted: is_whom && called::has_title(&value),
            ..fact(label, value)
        }))
    });
    labelled.flatten().collect()
}

/// The value of each fact that shows `detail`. The items of a list too long for
/// one fact have one each, or are filled into as few as hold them.
pub(crate) fn values(detail: &Detail, are_filled: bool) -> Vec<String> {
    let items = match detail {
        Detail::Text(text) => return vec![text.clone()],
        Detail::List(items) => items,
    };
    let joined = items.join(", ");
    let is_quoted = items.iter().any(|item| item.starts_with('“'));
    if !is_quoted && joined.chars().count() <= MAX_VALUE_CHARS {
        vec![joined]
    } else if are_filled {
        filled(items).collect()
    } else {
        items.clone()
    }
}

/// `items` in as few lines as hold them, each of them whole in one.
fn filled(items: &[String]) -> impl Iterator<Item = String> {
    let mut lines: Vec<String> = Vec::new();
    for item in items {
        match lines.last_mut() {
            Some(line) if line.chars().count() + 2 + item.chars().count() <= MAX_VALUE_CHARS => {
                line.push_str(", ");
                line.push_str(item);
            }
            _ => lines.push(item.clone()),
        }
    }
    lines.into_iter()
}

/// Whether a card can show `facts`: no more of them, and none longer, than
/// a card holds.
pub(crate) fn shows(facts: &[system::Fact]) -> bool {
    let bounded = |fact: &system::Fact| {
        (1..=MAX_LABEL_CHARS).contains(&fact.label.chars().count())
            && fact.value.chars().count() <= MAX_VALUE_CHARS
    };
    facts.len() <= MAX_FACTS && facts.iter().all(bounded)
}

/// Ends every card of `athanor` that has waited past its time, as a change
/// like any other: whoever asked is owed their reaction, and whoever shows
/// cards is told.
pub(crate) fn sweep(core: &Core, tx: &WriteTx<'_>, athanor: AthanorId) -> Result<(), Refusal> {
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    for row in rows.cards_waiting(athanor)? {
        current(&rows, row, now)?;
    }
    Ok(())
}

/// What `athanor`'s cards that wait say of time at `now`: whether any has
/// waited past its own, and when the next one will have.
pub(crate) fn times(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    now: u64,
) -> Result<(bool, Option<u64>), Refusal> {
    let waiting = rows.cards_waiting(athanor)?;
    let open = || waiting.iter().filter(|row| row.state == CardState::Open);
    let overdue = open().any(|row| late(row, now));
    let next = open().filter_map(|row| row.deadline).min();
    Ok((overdue, next))
}

/// The card of `event` as `surface` is shown that change: to a chat it was not
/// asked from, that it waits and where it was asked from (`Surface::is_told`).
/// What may be answered is said of a card's last change alone: an earlier one
/// is what was, and nobody answers it. Whoever shows a card read, on the same
/// snapshot, that none that waits has waited past its time (`times`).
pub(crate) fn item(
    core: &Core,
    rows: &Rows<'_, '_>,
    now: u64,
    card: &CardRow,
    event: &CardEvent,
    surface: Surface,
) -> Result<system::Card, Refusal> {
    let row = &CardRow {
        revision: event.revision,
        state: event.state,
        verdict: event.verdict,
        deadline: event.deadline,
        seq: event.seq,
        ..card.clone()
    };
    let waiting = event.seq == card.seq && waits(row);
    let state = match row.state {
        CardState::Open => system::CardState::Open,
        CardState::Left => system::CardState::Left,
        CardState::Settled | CardState::Spent => system::CardState::Settled,
        CardState::Expired => system::CardState::Expired,
        CardState::Withdrawn => system::CardState::Withdrawn,
    };
    let may = if waiting {
        verdicts(core, row, surface)?
    } else {
        Vec::new()
    };
    let link = if waiting {
        link(core, rows, now, row, &may)?
    } else {
        None
    };
    let catalog = &core.catalog;
    let (mut payload, mut writes) = (None, None);
    let mut undone = None;
    let (kind, title, sentence, facts, signing) = match row.kind {
        // Each keeps its words and its facts in the same shape.
        CardKind::Line | CardKind::Ask | CardKind::News => {
            let mut shown = surface.shows(row)?;
            if surface.chat.is_some() && surface.is_told(row) && shown.is_read_here {
                shown.facts = vec![elsewhere()];
                shown.writes = None;
            }
            let sentence = sentence_of_line(catalog, row, surface.is_told(row));
            if waiting && surface.is_told(row) {
                let asked = (&*shown.title, sentence.as_deref());
                if !surface.holds(asked, &shown.facts) {
                    shown.facts = surface.told(asked, shown.facts, link.as_deref());
                    shown.payload = None;
                }
            }
            let facts = shown.facts.into_iter().map(|fact| system::Fact {
                aside: (fact.kind == FactKind::Aside).then_some(true),
                label: fact.label,
                untrusted: fact.untrusted,
                value: fact.value,
            });
            let mut facts: Vec<_> = facts.collect();
            // Said where it can be answered so, and nowhere else.
            if let Some(always) = shown.always.filter(|_| may.contains(&Verdict::AllowAlways)) {
                let about = always.about.iter();
                let about = about.flat_map(|it| pieces("Always allow covers", it));
                facts.extend(about.map(|(label, it)| fact(&label, it)));
                facts.extend(counts_for(always.whom(row.thread.is_some())));
            }
            facts.sort_by_key(|fact| fact.aside == Some(true));
            payload = shown.payload.filter(|_| waiting);
            writes = shown.writes.filter(|_| waiting).and_then(|it| it.wire());
            let kind = match row.kind {
                CardKind::Ask => system::CardKind::Ask,
                CardKind::News => system::CardKind::News,
                CardKind::Line | CardKind::Fresh => system::CardKind::Line,
            };
            (kind, shown.title, sentence, facts, None)
        }
        CardKind::Fresh => {
            let (request, record) = signing(row)?;
            let title = match &request.purpose {
                Purpose::Confirm {
                    title: Some(title), ..
                } => title.clone(),
                Purpose::Confirm { title: None, .. } | Purpose::SignIn | Purpose::LetIn { .. } => {
                    String::new()
                }
            };
            let is_signed = row.verdict == Some(Verdict::Sign);
            if !waits(row) && !is_signed {
                undone = Some(undone_of(rows, &record)?);
            }
            let signs = may.contains(&Verdict::Sign);
            (
                system::CardKind::FreshConfirmation,
                title,
                sentence_of(catalog, &record),
                confirmation_facts(&record.preview),
                signs.then(|| fragment(&request.to_json())),
            )
        }
    };
    let mut facts = facts;
    if !surface.is_told(row) {
        // It waits, and is answered in CYFR. What it is about stays there.
        facts.retain(|fact| fact.label == ASKED_FROM && !fact.untrusted);
        (payload, writes) = (None, None);
    }
    if surface.chat.is_none() {
        // There it is no news that they asked there: what came from elsewhere says so.
        let is_here = |fact: &system::Fact| fact.label == ASKED_FROM && fact.value == IN_CYFR;
        facts.retain(|fact| fact.untrusted || !is_here(fact));
    }
    let of_line = row.line.as_deref().filter(|_| row.kind == CardKind::Line);
    // News of a device is kept from it, and is of no other.
    let device = match row.kept_from {
        Some(Through::Device(kid)) if may.contains(&Verdict::Dismiss) => rows.device(&kid)?,
        Some(Through::Device(_) | Through::Session(_) | Through::Chat(_)) | None => None,
    };
    let device = device.map(|it| system::NewsDevice {
        key: it.kid.to_string(),
        name: it.name,
    });
    Ok(system::Card {
        // Where its person is, a chat is told of what was asked from it alone.
        answered_on: row
            .answered_on
            .clone()
            .filter(|_| state == system::CardState::Settled && surface.is_told(row)),
        asked_at: (row.state == CardState::Left || row.kind == CardKind::News)
            .then(|| row.id.minted_at()),
        card: row.id,
        deadline: row.deadline,
        device,
        facts,
        kind,
        line: of_line.and_then(line_of),
        link,
        payload,
        revision: row.revision,
        sentence,
        signing,
        state,
        title,
        undone,
        verdict: row.verdict,
        verdicts: may,
        writes,
    })
}

/// What is so now that nobody signed for the change of `record`.
fn undone_of(rows: &Rows<'_, '_>, record: &Record) -> Kept<String> {
    let stands = devices::stands_now(rows, record)?;
    Ok(stands.unwrap_or_else(|| "Nothing was changed.".to_owned()))
}

/// Whom and what an answer for good to a card counts for, `whom` where it says one:
/// it answers each card that waits for the same already too, set aside or not
/// (`close_covered`).
fn counts_for(whom: Option<&str>) -> impl Iterator<Item = system::Fact> {
    let said = whom.map_or_else(
        || "Cards already waiting for the same too".to_owned(),
        |it| format!("{it}, and cards already waiting for the same"),
    );
    let said: Vec<_> = pieces("Always allow counts for", &said).collect();
    said.into_iter().map(|(label, it)| fact(&label, it))
}

/// What is said on a card of a line or an ask beside its title, where it
/// says more than its facts do.
///
/// A surface that is not told where a credential goes, as `is_told` says, has no
/// address below it.
fn sentence_of_line(catalog: &Catalog, row: &CardRow, is_told: bool) -> Option<String> {
    let line = row.line.as_deref().unwrap_or_default();
    let card = asked_as(catalog, row);
    // A turn's card for deleting is of the path, and names no operation. What a
    // reagent deletes is its own to say.
    let deletes = row.asker.starts_with(TURN) && line.starts_with("storage:delete:");
    let of_line = line_of(line);
    let named = match of_line {
        Some(LineName::Operation) => line.split(':').nth(1),
        _ => deletes.then_some(DELETING),
    };
    // What an entry asks for is a reagent's: nothing else asks.
    let entry = entry_of(line).and_then(|it| EntryRef::parse(it).ok());
    let asks_nothing = entry.is_some_and(|it| it.kind != EntryKind::Reagent);
    let asks = if let Some(named) = named {
        let named = OpName::parse(named).filter(|it| !(asks_nothing && it.as_str() == CHOOSING));
        named.and_then(|name| catalog.operation(&name)?.sentence)
    } else {
        match card {
            authority::Card::Ask => Some("The reagent asks to do this."),
            authority::Card::LineSecret => {
                Some("The reagent that asks can read the credential itself.")
            }
            authority::Card::Line | authority::Card::LineOnce
                if of_line == Some(LineName::Credential) =>
            {
                Some(if is_told {
                    "CYFR adds this credential to a request to the address below, and doesn't show it \
                     to what asks."
                } else {
                    "CYFR adds this credential to a request to the destination you approve, and \
                     doesn't show it to what asks."
                })
            }
            authority::Card::Line
            | authority::Card::LineOnce
            | authority::Card::FreshConfirmation
            | authority::Card::News => None,
        }
    };
    let over = "The run that asked has ended, so this wasn't done.";
    let over = asker_is_over(row).then_some(over);
    let always = match card {
        authority::Card::LineOnce => over.map(|_| "This can't be always allowed."),
        _ if is_of_unchosen(row) => Some(once_chosen(row)),
        _ => over.map(|_| "If you choose Always allow, it applies from now on, also to a card that is waiting for the same thing."),
    };
    let said: Vec<_> = asks.into_iter().chain(over).chain(always).collect();
    (!said.is_empty()).then(|| said.join(" "))
}

/// Where its person answers `row` with what the surface it is shown on `may`
/// not: the home's own page, at the address a confirmation is signed at,
/// and for any other card at the one its person last signed in at and still
/// may use, or that a browser opens where they came by the home's link
/// (`Core::opened_by_a_browser`). None where the surface may give every verdict
/// there is now, where its person is signed in nowhere, and where the app alone
/// has the card before it.
fn link(
    core: &Core,
    rows: &Rows<'_, '_>,
    now: u64,
    row: &CardRow,
    may: &[Verdict],
) -> Result<Option<String>, Refusal> {
    let kernels = verdicts(core, row, Surface::KERNEL)?;
    if kernels.iter().all(|verdict| may.contains(verdict)) {
        return Ok(None);
    }
    let home = if row.kind == CardKind::Fresh {
        Some(request_of(row)?.audience).filter(|home| !is_private_host(home.host()))
    } else {
        let athanor = rows.athanor(row.athanor)?;
        let sessions = match athanor {
            Some(athanor) => rows.sessions_of(athanor.person)?,
            None => Vec::new(),
        };
        let going = sessions.iter().filter(|session| now < session.expires_at);
        let last = going.max_by_key(|session| (session.opened_at, session.id));
        let at = last.and_then(|session| Home::parse(&session.address));
        at.and_then(|home| core.opened_by_a_browser(home))
    };
    Ok(home.map(|home| format!("{}/#{}", home.as_str(), row.id)))
}

/// What `fresh` is told of the call it decides.
pub(crate) struct Change {
    pub(crate) decl: &'static OpDecl,
    pub(crate) digest: Digest,
    pub(crate) basis: Basis,
    pub(crate) session: Option<SessionId>,
    /// Where the device that calls reached the home, for one that does.
    pub(crate) device: Option<Home>,
    /// The card the call was repeated with.
    pub(crate) confirmation: Option<CardId>,
    /// What a new card and its record are made of.
    pub(crate) drawn: Drawn,
}

/// What is drawn for a card before the transaction that may raise it.
pub(crate) struct Drawn {
    pub(crate) card: [u8; 10],
    pub(crate) challenge: [u8; 32],
}

impl Drawn {
    pub(crate) fn new() -> Result<Self, Refusal> {
        Ok(Self {
            card: entropy::bytes()?,
            challenge: entropy::bytes()?,
        })
    }
}

/// What a confirmation asks its person to sign.
pub(crate) struct Signing<'a> {
    pub(crate) card: CardId,
    /// The address it is signed at.
    pub(crate) home: Home,
    pub(crate) athanor: AthanorId,
    pub(crate) person: PersonId,
    pub(crate) decl: &'a OpDecl,
    /// Of the arguments the change is made with.
    pub(crate) digest: Digest,
    pub(crate) preview: Preview,
    pub(crate) challenge: [u8; 32],
    pub(crate) expires_at: u64,
}

impl Signing<'_> {
    /// What its card keeps: the request a passkey answers, with the record
    /// of the change inside. Refused where it says more than a card shows
    /// or a passkey is handed.
    pub(crate) fn kept(self) -> Result<String, Refusal> {
        let too_long = || unshowable(&prima::confirm::Unconfirmable::TooLong(None));
        if !shows(&confirmation_facts(&self.preview)) {
            return Err(too_long());
        }
        let fresh = self.decl.fresh.ok_or(StoreError::Internal)?;
        let record = Record {
            id: Reference::of(&self.card.to_string()),
            rp_id: self.home.host().to_owned(),
            home: self.home.clone(),
            athanor: self.athanor,
            person: self.person,
            operation: self.decl.name.clone(),
            args_digest: self.digest,
            action: fresh.word().to_owned(),
            preview: self.preview,
            challenge: self.challenge,
            expires_at: self.expires_at,
        };
        let return_to = Address::parse(&format!("{}{RETURN_PATH}", self.home.as_str()));
        let request = Request {
            audience: self.home,
            challenge: self.challenge,
            expires_at: self.expires_at,
            return_to: Some(return_to.ok_or(NO_SESSION)?),
            purpose: Purpose::Confirm {
                subject: record.digest(),
                record: Some(Box::new(record)),
                title: Some(self.decl.title.to_owned()),
            },
        };
        let request = request.to_json();
        if fragment(&request).len() > MAX_SIGNING_CHARS {
            return Err(too_long());
        }
        Ok(json::write(&request))
    }
}

/// Whether `row` is asked of whoever `found` is. A change that only takes away
/// is its beginner's alone to sign for or to call off, whatever else its person
/// is signed in by: that may be the very thing that is to go, or something it
/// let in. And no device is told what its person is told of it, or could put
/// that away. To anybody else there is no such card.
pub(crate) fn is_asked_of(row: &CardRow, found: &Found) -> bool {
    let is_kept = row.kept_from.is_some() && row.kept_from == found.through;
    !is_kept && (row.asked_of.is_none() || row.asked_of == found.through)
}

/// Whether whoever `found` is put `row` away, which waits elsewhere still.
pub(crate) fn is_put_away(row: &CardRow, found: &Found) -> bool {
    found.through.is_some_and(|it| row.put_away.contains(&it))
}

/// `event` of `row`, as whoever `found` is has it: where they put the card away
/// it was dismissed.
pub(crate) fn had_by(row: &CardRow, event: CardEvent, found: &Found) -> CardEvent {
    if !is_put_away(row, found) {
        return event;
    }
    CardEvent {
        state: CardState::Settled,
        verdict: Some(Verdict::Dismiss),
        ..event
    }
}

/// Whether `row` is a confirmation of one call: of the operation `asker`, with
/// the arguments of `digest`, in `athanor`.
fn is_of_call(row: &CardRow, athanor: AthanorId, (asker, digest): (&OpName, Digest)) -> bool {
    row.athanor == athanor
        && row.kind == CardKind::Fresh
        && row.asker == asker.as_str()
        && row.digest == digest
}

/// The card `named` that `call` of `found`'s was repeated with, if it is one of
/// that very call and asked of them.
fn repeated_with(
    rows: &Rows<'_, '_>,
    found: &Found,
    call: (&OpName, Digest),
    named: Option<CardId>,
) -> Kept<Option<CardRow>> {
    let row = named.map(|named| rows.card(named)).transpose()?.flatten();
    Ok(row.filter(|row| is_of_call(row, found.athanor, call) && is_asked_of(row, found)))
}

/// Whether `met`, which `found` calls, names a card whose signature this very
/// call used. It is let on without another: made again under its key it is
/// answered as the first was, and without one it finds nothing left to use
/// (`confirmed`). A signature that was not used is looked at by the writer
/// (`fresh`), with what it was given for.
pub(crate) fn is_used(rows: &Rows<'_, '_>, met: &Met, found: &Found) -> Result<bool, Refusal> {
    let (Named::Operation(name), Some(digest)) = (&met.named, met.digest) else {
        return Ok(false);
    };
    let row = repeated_with(rows, found, (name, digest), met.confirmation);
    let row = row.map_err(|why| Refusal::from(why).at(Stage::Fresh))?;
    Ok(row.is_some_and(|row| row.state == CardState::Spent))
}

/// Whether the signature `row` was given is there to be used. It is good for a
/// while.
fn is_signed(row: &CardRow, now: u64) -> bool {
    row.state == CardState::Settled && row.verdict == Some(Verdict::Sign) && !lapsed(row, now)
}

/// Step 8. The card its person signed for this very call lets it on, for as
/// long as that is for what its card said. A call that names one they refused is
/// refused, wherever they did that. Any other is answered with the card that
/// waits for it, raised here when none does. Nobody signs for what is refused by
/// now: a card that waits for that very call ends with it.
pub(crate) fn fresh(
    core: &Core,
    tx: &WriteTx<'_>,
    change: &Change,
    asked: Arguments<'_>,
) -> Result<(), GateRejection> {
    let confirmed = is_confirmed(core, tx, change, asked);
    if confirmed.as_ref().is_err_and(is_refused) {
        let (rows, now) = (core.rows_mut(tx), tx.now().0);
        let read = |why| GateRejection::from(Refusal::from(why).at(Stage::Fresh));
        let found = &change.basis.found;
        let call = (&change.decl.name, change.digest);
        for row in rows.cards_waiting(found.athanor).map_err(read)? {
            if is_of_call(&row, found.athanor, call) && is_asked_of(&row, found) {
                withdrawn(&rows, row, now).map_err(read)?;
            }
        }
    }
    confirmed
}

/// Whether `why` says that a change cannot be made as things stand. Trouble of
/// the home's own says nothing of it, one that waits for its person is not
/// refused, and what they said to one card is no word on another.
fn is_refused(why: &GateRejection) -> bool {
    let class = why.class();
    let is_open = matches!(class, Class::ConfirmationRequired | Class::Uncertain);
    !class.is_trouble() && !is_open && *why.refusal() != REFUSED
}

fn is_confirmed(
    core: &Core,
    tx: &WriteTx<'_>,
    change: &Change,
    asked: Arguments<'_>,
) -> Result<(), GateRejection> {
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    let (decl, found) = (change.decl, &change.basis.found);
    decl.fresh.ok_or(NOT_SIGNED.at(Stage::Fresh))?;
    let call = (&decl.name, change.digest);
    let of_this_call =
        |row: &CardRow| is_of_call(row, found.athanor, call) && is_asked_of(row, found);
    let read = |why| GateRejection::from(Refusal::from(why).at(Stage::Fresh));
    let named = repeated_with(&rows, found, call, change.confirmation).map_err(read)?;
    match named.as_ref().map(|row| (row.state, row.verdict)) {
        // The same call may have used it since this one was looked at
        // (`is_used`).
        Some((CardState::Spent, _)) => return Ok(()),
        // Whoever wants it after all asks for it anew, naming no card.
        Some((CardState::Settled, Some(Verdict::Cancel))) => return Err(REFUSED.into()),
        Some(_) | None => {}
    }
    let defining = defining(core, tx, &change.basis, decl, asked);
    let defining = defining.map_err(|why| why.at(Stage::Fresh))?;
    let replacing = crate::handlers::replacing(core, tx, &change.basis, decl, asked)?;
    let through = crate::grants::confirming(core, tx, &change.basis, decl, asked)?;
    let (lent, lending) = crate::handlers::lending(&rows, found, decl, asked)?;
    // No operation is of more than one of the four.
    let stood = defining.stood.or(replacing.stood);
    let stood = stood.or(through.stood).or(lending.stood);
    if let Some(mut row) = named {
        // A signature is good for a while, for what its card said and for as long as
        // its key signs for them. One that was not used in it, that was given for a
        // thing that stands otherwise by now, or whose key is gone lets nothing on:
        // its person is asked anew.
        if is_signed(&row, now) {
            if row.stood == stood && is_signed_still(&rows, &row, found.person).map_err(read)? {
                return Ok(());
            }
            lapse(&rows, &mut row).map_err(read)?;
        }
    }
    // Nobody is asked, or asked again, for what cannot be done.
    channels::may_be_paired(&core.chats, &rows, found.athanor, decl, asked)?;
    standings::may_be_signed(&rows, found.athanor, decl, asked)?;
    crate::handlers::may_be_entered(&rows, found.athanor, decl, asked)?;
    let broadening = broadening(&rows, now, found, decl, asked)?;
    let at = (change.session, &*core.sessions);
    let mut naming = crate::devices::confirming(&rows, found.person, at, decl, asked)?;
    naming.extend(crate::handlers::ended(
        &rows,
        found.person,
        at,
        decl,
        asked,
    )?);
    let waiting = rows.cards_waiting(found.athanor).map_err(read)?;
    for row in waiting.into_iter().filter(of_this_call) {
        if row.stood == stood && !late(&row, now) {
            return Err(GateRejection::confirm(row.id));
        }
        // What it would have its person sign for is not so any more.
        withdrawn(&rows, row, now).map_err(read)?;
    }
    // A change is signed at the address its caller reached the home at: a
    // session's, or the one a device connected to.
    let home = match (change.session, &change.device) {
        (Some(session), _) => {
            let session = rows.session(session).map_err(read)?.ok_or(NO_SESSION)?;
            Home::parse(&session.address).ok_or(NO_SESSION)?
        }
        (None, Some(home)) => home.clone(),
        (None, None) => return Err(NO_SESSION.into()),
    };
    let athanor = rows.athanor(found.athanor).map_err(read)?;
    let athanor = athanor.ok_or(NO_SESSION)?;
    let mut also = crate::handlers::shown_too(core, found, decl, asked)?;
    also.extend(replacing.said);
    also.extend(broadening);
    also.extend(naming);
    also.extend(through.said);
    also.extend(lending.said);
    let mut called = crate::handlers::called(&rows, found.athanor, decl, asked).map_err(read)?;
    called.extend(crate::handlers::whom(&rows, decl, asked).map_err(read)?);
    called.extend(crate::handlers::place(&rows, found.person, decl, asked).map_err(read)?);
    called.extend(lent);
    let given_back = standings::given_back(core, tx, &change.basis, decl, asked);
    let (named, needs) = given_back.map_err(|why| why.at(Stage::Fresh))?;
    let first: Vec<_> = crate::devices::code(decl, asked)
        .into_iter()
        .chain(named)
        .collect();
    also.extend(needs);
    let card = CardId::mint(now, change.drawn.card);
    let deadline = now + WAITS_MS;
    let kept = |also: Vec<Also>| {
        let asked = Content {
            args: asked,
            called: &called,
            first: first.iter().chain(&defining.said).cloned().collect(),
            also,
        };
        let preview = preview(home.clone(), athanor.name.clone(), decl, asked);
        Signing {
            card,
            home: home.clone(),
            athanor: found.athanor,
            person: found.person,
            decl,
            digest: change.digest,
            preview: preview.map_err(|why| unshowable(&why))?,
            challenge: change.drawn.challenge,
            expires_at: deadline,
        }
        .kept()
    };
    let shown = kept(also.clone()).map_err(|why| {
        // Its person can do something about what has the credential, where a
        // card could show all the rest.
        let of_them = also.iter().any(instead::is_of_holders);
        also.retain(|it| !instead::is_of_holders(it));
        match of_them && kept(also).is_ok() {
            true => instead::TOO_MANY.at(Stage::Fresh),
            false => why,
        }
    });
    let mut row = CardRow {
        id: card,
        athanor: found.athanor,
        kind: CardKind::Fresh,
        asker: decl.name.to_string(),
        number: None,
        digest: change.digest,
        code: Vec::new(),
        line: None,
        entry: None,
        stood,
        shown: shown?,
        thread: None,
        audience_rev: None,
        revision: 0,
        state: CardState::Open,
        verdict: None,
        deadline: Some(deadline),
        seq: 0,
        asked_of: found.through.filter(|_| only_takes(decl)),
        kept_from: None,
        put_away: Vec::new(),
        answered_on: None,
        answered_through: None,
        signed_by: None,
    };
    raise(&rows, &mut row).map_err(read)?;
    Err(GateRejection::confirm(card))
}

/// What a confirmation says of the thing it is for as that is now, and how it
/// stands. Nothing for a change whose confirmation says nothing of that.
#[derive(Default)]
pub(crate) struct Stands {
    pub(crate) said: Vec<Also>,
    /// A card holds for the thing as it stood then, and for no other.
    pub(crate) stood: Option<Digest>,
}

impl Stands {
    /// Of what is `said`, and of what a card does not say, or not as it is
    /// `kept`.
    pub(crate) fn of(said: Vec<Also>, kept: &impl Serialize) -> Result<Self, Refusal> {
        let each = said.iter().map(|it| {
            let value = match &it.value {
                Detail::Text(text) => std::slice::from_ref(text),
                Detail::List(items) => items,
            };
            (it.name, it.label, value)
        });
        let each: Vec<_> = each.collect();
        let stood = serde_json::to_string(&(each, kept)).map_err(|_| UNSHOWN)?;
        Ok(Self {
            said,
            stood: Some(Digest::of(stood.as_bytes())),
        })
    }
}

/// Whether what a confirmation of `decl` shows is of a thing whose owner knows
/// it (`defining`): it is asked again as the change is made.
pub(crate) fn is_judged(decl: &OpDecl) -> bool {
    let judged = [
        Fresh::ProgramDefinition,
        Fresh::CredentialIssuance,
        Fresh::RestoreReenable,
    ];
    decl.fresh.is_some_and(|row| judged.contains(&row))
}

/// What a confirmation of `decl` shows of the thing it defines, as that
/// thing's owner has it. Nobody is asked to sign for a change its owner would
/// not make.
pub(crate) fn defining<'x>(
    core: &Core,
    tx: &impl Tx<'x>,
    basis: &Basis,
    decl: &OpDecl,
    asked: Arguments<'_>,
) -> Result<Stands, Refusal> {
    if !is_judged(decl) {
        return Ok(Stands::default());
    }
    let args = json::write(&Value::Object(asked.0.clone()));
    let (own, rows) = (core.enter(tx, basis)?, core.rows(tx));
    let athanor = own.athanor();
    let lost = |definition: &Definition| core.judge.lost(core, &rows, athanor, definition);
    let fits = |definition: &Definition| core.judge.fits(&rows, athanor, definition);
    let entries = rows.entries(athanor)?;
    let named = |id: EntryId| {
        let entry = entries.iter().find(|entry| entry.id == id);
        entry.map_or_else(|| id.to_string(), called_so)
    };
    let credentials = Credentials {
        lost: &lost,
        fits: &fits,
        named: &named,
    };
    let owned = tx.read_athanor(&own);
    let shown = core
        .definitions
        .shows(&owned, &decl.name, &args, &credentials);
    let Defining { first, given, kept } = shown?;
    // The card of a webhook that starts a reagent says what it was asked with,
    // and that alone.
    if first.is_empty() && given.is_empty() {
        return Ok(Stands::default());
    }
    let mut credentials = Vec::new();
    for id in given {
        let entry = rows.entry(id)?.filter(|row| row.athanor == athanor);
        credentials.push((id, entry.as_ref().map(bound).transpose()?));
    }
    Stands::of(first, &(credentials, kept.map(|kept| kept.to_string())))
}

/// The credentials `definition` was signed for with that it is not given any
/// more, as `given` finds each: its person took it back, or changed it since.
/// One that goes elsewhere in a request by now is one of them, and no reason
/// to refuse: its person is there to set the definition up anew.
pub(crate) fn lost(
    core: &Core,
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    definition: &Definition,
) -> Result<Vec<EntryId>, Refusal> {
    let mut lost = Vec::new();
    let mut found = |entry: EntryId, given: Result<EntryRow, Refusal>| match given {
        Ok(_) => Ok(()),
        Err(why) if why == NOT_CONFIRMED => {
            lost.push(entry);
            Ok(())
        }
        Err(why) => Err(why),
    };
    match definition {
        Definition::ToolServer(it) => {
            let caller = Defined::ToolServer(&it.name).caller(&it.definition);
            let asked = (&caller, &*attached_line(it.entry, &it.url));
            let may = |entry: &EntryRow| goes_with(entry, &it.url, Method::Post);
            let its = (it.entry, None);
            found(it.entry, given(core, rows, athanor, asked, its, may))?;
        }
        Definition::Program(it) => {
            let caller = Defined::Program(&it.server).caller(&it.definition);
            for shown in &it.environment {
                let asked = (&caller, &*secret_line(shown.entry, shown.field(), &[]));
                let its = (shown.entry, None);
                let may = |entry: &EntryRow| has_field(entry, shown);
                found(shown.entry, given(core, rows, athanor, asked, its, may))?;
            }
            for key in &it.keys {
                let asked = (&caller, &*attached_line(key.entry, &key.url));
                let its = (key.entry, None);
                let may = |entry: &EntryRow| is_of_use(entry, key);
                found(key.entry, given(core, rows, athanor, asked, its, may))?;
            }
        }
    }
    Ok(lost)
}

/// Ends every confirmation of the thing `name` that `defined` is, which is
/// removed in `tx`: one that waits is withdrawn, and one that was signed and is
/// not used yet lets nothing on.
pub(crate) fn undefines(
    core: &Core,
    tx: &WriteTx<'_>,
    athanor: AthanorId,
    defined: Defined<'_>,
    name: &str,
) -> Result<(), Refusal> {
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    let defines = |row: &CardRow| -> Result<bool, Refusal> {
        let Some(decl) = (row.kind == CardKind::Fresh)
            .then(|| OpName::parse(&row.asker))
            .flatten()
            .and_then(|asker| core.catalog.operation(&asker))
        else {
            return Ok(false);
        };
        let of_its = decl.fresh == Some(Fresh::ProgramDefinition)
            && decl.name.as_str().split_once('.').map(|(family, _)| family)
                == Some(defined.family());
        Ok(of_its && signing(row)?.1.preview.resource.as_deref() == Some(name))
    };
    for row in rows.cards_waiting(athanor)? {
        if defines(&row)? {
            withdrawn(&rows, row, now)?;
        }
    }
    for mut row in rows.cards_allowed(athanor)? {
        if defines(&row)? {
            lapse(&rows, &mut row)?;
        }
    }
    Ok(())
}

/// Whether the key that signed `row` for `person`, if one did, signs for them still. What
/// it said yes to is not done by it once it is gone.
fn is_signed_still(rows: &Rows<'_, '_>, row: &CardRow, person: PersonId) -> Kept<bool> {
    match &row.signed_by {
        Some(signer) => signs_for(rows, person, signer),
        None => Ok(row.verdict != Some(Verdict::Sign)),
    }
}

/// Uses up the signature `admission` was repeated with: the card its
/// person signed for this very call, which nothing has used.
pub(crate) fn confirmed<'x>(
    core: &Core,
    tx: &WriteTx<'x>,
    admission: &Admission,
) -> Result<Confirmed<'x>, Refusal> {
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    let found = &admission.basis.found;
    let digest = admission.digest.ok_or(NOT_SIGNED)?;
    let call = (&admission.named, digest);
    let row = repeated_with(&rows, found, call, admission.confirmation)?;
    let mut row = row.ok_or(NOT_SIGNED)?;
    if row.state == CardState::Spent {
        return Err(USED);
    }
    if !is_signed(&row, now) || !is_signed_still(&rows, &row, found.person)? {
        return Err(NOT_SIGNED);
    }
    // What it said may be so no more since the call was let in.
    if let Some(args) = &admission.defining {
        let decl = core.catalog.operation(&admission.named);
        let decl = decl.ok_or(NOT_SIGNED)?;
        let stands = defining(core, tx, &admission.basis, decl, Arguments(args))?;
        is_as_said(row.stood, &stands)?;
    }
    let (_, record) = signing(&row)?;
    row.state = CardState::Spent;
    keep(&rows, &mut row)?;
    Ok(Confirmed {
        person: found.person,
        digest: record.digest(),
        call: (admission.named.clone(), digest),
        resource: record.preview.resource,
        details: record.preview.details,
        stood: row.stood,
        used_in: PhantomData,
    })
}

/// Fails where what a card was for, which stood as `stood` then, is not as it
/// `stands` now.
fn is_as_said(stood: Option<Digest>, stands: &Stands) -> Result<(), Refusal> {
    (stood == stands.stood).then_some(()).ok_or(OUTDATED)
}

impl Confirmed<'_> {
    /// Fails where what its person was told of the thing they signed for is
    /// not how it `stands`, in the transaction that makes the change.
    pub(crate) fn holds_for(&self, stands: &Stands) -> Result<(), Refusal> {
        is_as_said(self.stood, stands)
    }
}

/// The standing answers that allowing `row` for good leaves: one to each line
/// it kept, for whoever asked it, named for its person as the card
/// named it. None for a card that keeps no line, none for one that is asked
/// about each time, and none for what a version asks that nobody chose.
fn standing_answers(catalog: &Catalog, row: &CardRow, now: u64) -> Result<Vec<AnswerRow>, Refusal> {
    let (Some(caller), Some(kept)) = (row.grantee(), &row.line) else {
        return Ok(Vec::new());
    };
    let always = shown_of(row)?.always;
    let always = always.filter(|_| asked_on(catalog, kept) != authority::Card::LineOnce);
    let Some(always) = always else {
        return Ok(Vec::new());
    };
    let answers = kept.split(BESIDE).zip(always.about).map(|(line, about)| {
        Ok(AnswerRow {
            id: answer_id(now)?,
            athanor: row.athanor,
            caller: Some(caller.clone()),
            kind: line.split(':').next().unwrap_or_default().to_owned(),
            entry: row.entry.filter(|_| always.share.is_none()),
            share: always.share,
            thread: row.thread,
            audience_rev: row.audience_rev,
            bound: always.bound,
            named: always.caller.clone(),
            about,
            line: line.to_owned(),
            until: None,
            definition: None,
        })
    });
    answers.collect()
}

/// Whether the credential that `answers` are for, if they are for one, is as it
/// was when they were asked about.
fn stands_as_shown(rows: &Rows<'_, '_>, answers: &[AnswerRow]) -> Result<bool, Refusal> {
    for answer in answers {
        let entry = match answer.share {
            Some(share) => rows.share(share)?.map(|share| share.entry),
            None => answer.entry,
        };
        if let (Some(entry), Some(bound)) = (entry, answer.bound) {
            match grants::as_bound(rows, entry, bound) {
                Ok(_) => {}
                Err(why) if [Class::NotFound, Class::Stale].contains(&why.class) => {
                    return Ok(false);
                }
                // Trouble of the home's own says nothing of it.
                Err(why) => return Err(why),
            }
        }
    }
    Ok(true)
}

/// The id of a standing answer that is given at `now`: in the order they
/// were given, and none like another.
fn answer_id(now: u64) -> Result<String, Refusal> {
    let drawn = u128::from_be_bytes(entropy::bytes()?);
    Ok(format!("ans_{now:012x}{drawn:032x}"))
}

/// Why a guarded call is not decided further: it is refused, or its home
/// could not say.
enum Stop {
    Refused(Refusal),
    Failed(Refusal),
}

impl From<Refusal> for Stop {
    fn from(why: Refusal) -> Self {
        Self::Refused(why)
    }
}

impl From<StoreError> for Stop {
    fn from(why: StoreError) -> Self {
        Self::Failed(why.into())
    }
}

/// A credential a line may use: its person's own, or one its owner shares
/// with them.
struct Offer {
    entry: EntryRow,
    /// The share it is theirs to use by, and which revision that is at.
    share: Option<(ShareId, u64)>,
}

impl Offer {
    /// Whether it is at the provider the manifest names its `need` by.
    fn is_at(&self, need: &str) -> bool {
        let provider = self.entry.provider.as_deref();
        provider.is_some_and(|provider| provider.eq_ignore_ascii_case(need))
    }

    /// Whether its person said that it is used first. Another owner's word for
    /// one they share is none of theirs.
    fn is_first(&self) -> bool {
        self.share.is_none() && self.entry.preferred
    }

    /// Its place among others for the manifest's `need`, the least first: of
    /// the provider the manifest names, its person's default, their own
    /// before one shared with them, and then by its name.
    fn rank(&self, need: &str) -> (bool, bool, bool, String, EntryId) {
        let shared = self.share.is_some();
        (
            !self.is_at(need),
            !self.is_first(),
            shared,
            self.entry.name.to_lowercase(),
            self.entry.id,
        )
    }

    /// How a standing answer names it.
    fn named(&self) -> String {
        match self.share {
            Some((share, _)) => share.to_string(),
            None => self.entry.id.to_string(),
        }
    }
}

/// How a credential stands now: what its person said of it, and which secret
/// they entered or which account they authorized. An account's tokens are
/// renewed with nobody there, and it is the same one after that.
pub(crate) fn bound(entry: &EntryRow) -> Result<Digest, Refusal> {
    let stands = (
        entry.kind,
        &entry.destination,
        &entry.placement,
        entry.disclosable,
        &entry.oauth,
        &entry.scopes,
        entry.entered,
    );
    let stands = serde_json::to_string(&stands).map_err(|_| UNSHOWN)?;
    Ok(Digest::of(stands.as_bytes()))
}

/// `offers` that fit, best first for the manifest's `need`.
fn ranked(offers: Vec<Offer>, need: &str, fits: impl Fn(&Offer) -> bool) -> Vec<Offer> {
    let mut fitting: Vec<_> = offers.into_iter().filter(fits).collect();
    fitting.sort_by_cached_key(|offer| offer.rank(need));
    fitting
}

/// `words` as a sentence lists them.
fn joined(words: &[&str]) -> String {
    match words {
        [] => String::new(),
        [only] => (*only).to_owned(),
        [first @ .., last] => format!("{} and {last}", first.join(", ")),
    }
}

/// What is between two lines that one card is about: no line has it in it.
const BESIDE: char = '\n';

/// One way a guarded call can be answered: the line a card of it keeps and a
/// standing answer names, and the credential it would use, if it uses one.
/// What is done in two places has a line for each, and is allowed where both
/// are.
struct Way {
    line: String,
    offer: Option<Offer>,
    /// What answering each line for good answers.
    about: Vec<String>,
}

impl Way {
    fn of(line: String, about: String) -> Self {
        Self {
            line,
            offer: None,
            about: vec![about],
        }
    }
}

const fn acts(action: StorageAction) -> (&'static str, &'static str) {
    match action {
        StorageAction::Read => ("read", "Read"),
        StorageAction::Write => ("write", "Write"),
        StorageAction::List => ("list", "List"),
        StorageAction::Delete => ("delete", "Delete"),
    }
}

/// Whether `path` has one spelling and can be shown whole: names between
/// slashes, none of them empty or a step elsewhere, and a slash at the end of a
/// folder's.
fn is_plain_path(path: &str) -> bool {
    let names = path.strip_suffix('/').unwrap_or(path);
    let plain = |name: &str| !matches!(name, "" | "." | "..") && !name.contains('\\');
    path.len() <= MAX_PATH_BYTES && names.split('/').all(plain) && grammar::is_shown(path)
}

/// Every prefix that covers `path`, the longest first: itself, and each
/// folder it is below.
fn covering(path: &str) -> Vec<&str> {
    let folders = path.match_indices('/').map(|(at, _)| at + 1);
    let folders = folders.filter(|end| *end < path.len());
    let mut covering: Vec<_> = folders.filter_map(|end| path.get(..end)).collect();
    covering.push(path);
    covering.reverse();
    covering
}

/// The line of attaching the credential named `offer` to requests to
/// `where_to`.
fn credential_line(offer: &str, where_to: &Digest) -> String {
    format!("credential:{offer}:{where_to}")
}

/// The line of showing `field` of `entry` to code, which sends to `addresses`
/// that its person gave it.
fn secret_line(entry: EntryId, field: &str, addresses: &[String]) -> String {
    let line = format!("secret:{entry}:{field}");
    if addresses.is_empty() {
        return line;
    }
    format!("{line}:{}", Digest::of(addresses.join("\n").as_bytes()))
}

/// The requests that `to` covers, as a sentence names them.
fn requests_to(to: &Destination) -> String {
    let hosts: Vec<_> = to.hosts.iter().map(ToString::to_string).collect();
    let methods: Vec<_> = to.methods.iter().map(Method::word).collect();
    let requests = format!("{}, for {} requests", hosts.join(", "), joined(&methods));
    if to.has_every_path() {
        return requests;
    }
    let paths: Vec<_> = to.paths.iter().map(ToString::to_string).collect();
    let paths: Vec<_> = paths.iter().map(String::as_str).collect();
    format!("{requests} under {}", joined(&paths))
}

/// Whether `entry` is one that is attached to what is asked for its person: a
/// key or an account.
pub(crate) const fn is_sent(entry: &EntryRow) -> bool {
    matches!(entry.kind, CredentialKind::ApiKey | CredentialKind::Oauth)
}

/// Whether `entry` is one its person lets code read.
pub(crate) const fn is_read(entry: &EntryRow) -> bool {
    let kind = matches!(
        entry.kind,
        CredentialKind::ApiKey | CredentialKind::Bundle | CredentialKind::Oauth
    );
    entry.disclosable && kind
}

fn storage_line(action: StorageAction, prefix: &str) -> String {
    format!("storage:{}:{prefix}", acts(action).0)
}

/// The line of doing `action` to `path` under `declared`, which covers it,
/// and what it is about.
fn storing(action: StorageAction, path: &str, declared: &str) -> Result<(String, String), Refusal> {
    if !is_plain_path(path) || !is_plain_path(declared) {
        return Err(UNSHOWN);
    }
    if !covering(path).contains(&declared) {
        return Err(UNDECLARED);
    }
    let act = acts(action).1;
    let named = spelled(declared);
    let about = if declared.ends_with('/') {
        format!("{act} anything in {named} and its subfolders")
    } else {
        format!("{act} {named}")
    };
    Ok((storage_line(action, declared), about))
}

/// The declaration of a home's operation that a turn's person is asked about.
fn asked_about(catalog: &Catalog, operation: &OpName) -> Option<&'static OpDecl> {
    let decl = catalog.operation(operation)?;
    let asks = matches!(decl.turn_card, Some(TurnCard::Scoped | TurnCard::OnceOnly));
    asks.then_some(decl)
}

/// Every way to answer `line`, the best first: what a card of it asks about,
/// and what a standing answer to it names. There is one at least.
fn named(
    core: &Core,
    tx: &WriteTx<'_>,
    rows: &Rows<'_, '_>,
    found: &Found,
    line: &Line,
) -> Result<Vec<Way>, Stop> {
    let one = |line, about| Ok(vec![Way::of(line, about)]);
    // Every credential the person may be offered, whether or not it fits:
    // their own, and those others share with them now.
    let offers = || -> Result<Vec<Offer>, Refusal> {
        let own = rows.entries(found.athanor)?.into_iter();
        let mut offers: Vec<_> = own.map(|entry| Offer { entry, share: None }).collect();
        let belief = Belief::of(core, tx);
        let shared = core.judge.offered(rows, belief, found.person)?;
        offers.extend(shared.into_iter().map(|(share, entry)| Offer {
            entry,
            share: Some((share.id, share.revision)),
        }));
        Ok(offers)
    };
    match &line.kind {
        // What this home asks no card about yet is refused, and the call
        // with it.
        LineKind::Aloud { widening } => {
            let who = match line.by {
                Actor::Turn { .. } => "your Aqua",
                _ => "this reagent",
            };
            let line = flow::asked(rows, found.athanor, widening)?;
            let about = flow::for_good(rows, widening, found.person, who)?;
            one(line, about)
        }
        LineKind::Http {
            host,
            schemes,
            methods,
        } => {
            if !is_shown(host, MAX_VALUE_CHARS) || schemes.is_empty() || methods.is_empty() {
                return Err(UNSHOWN.into());
            }
            // However its manifest orders them, and however often.
            let schemes: BTreeSet<_> = schemes.iter().collect();
            let methods: BTreeSet<_> = methods.iter().collect();
            let schemes: Vec<_> = schemes.into_iter().map(Scheme::word).collect();
            let methods: Vec<_> = methods.into_iter().map(Method::word).collect();
            one(
                format!("http:{}:{}:{host}", schemes.join(","), methods.join(",")),
                format!(
                    "Send {} requests to {host} over {}",
                    joined(&methods),
                    joined(&schemes)
                ),
            )
        }
        LineKind::Credential {
            need,
            destination,
            placement,
            to,
        } => {
            // Its person may have bound it to less than the manifest asks
            // for: it fits every request it covers, and no other. It fits
            // none that has it anywhere but where it is bound to go. An
            // account's client, what signs a webhook and a chat's bot are
            // never a run's to use.
            let target = Target {
                scheme: destination.scheme,
                host: &to.host,
                port: destination.port,
                method: to.method,
                path: &to.path,
            };
            let fits = |offer: &Offer| {
                let entry = &offer.entry;
                entry.live()
                    && is_sent(entry)
                    && goes_in(entry, placement)
                    && entry.destination.covers(&target)
            };
            // However its manifest orders them, and however often.
            let mut destination = destination.clone();
            destination.hosts.sort();
            destination.hosts.dedup();
            destination.methods.sort();
            destination.methods.dedup();
            let where_to = serde_json::to_string(&destination).map_err(|_| UNSHOWN)?;
            let where_to = Digest::of(where_to.as_bytes());
            // An answer for good is for every request that both the manifest
            // and the credential's person let it go with, and for no other.
            let way = |offer: Offer| Way {
                line: credential_line(&offer.named(), &where_to),
                about: vec![format!(
                    "Use {} at {}",
                    quoted(&offer.entry.name),
                    requests_to(&destination.both(&offer.entry.destination))
                )],
                offer: Some(offer),
            };
            let offers = ranked(offers()?, need, fits);
            Ok(offers.into_iter().map(way).collect())
        }
        LineKind::Storage {
            path,
            action,
            declared,
            writes: _,
        } => {
            let (line, about) = storing(*action, path, declared)?;
            one(line, about)
        }
        // What was at one place is there no more, and what comes to the other
        // was not there: each is written.
        LineKind::Move { path, to, declared } => {
            let [from, into] = declared;
            let from = storing(StorageAction::Write, path, from)?;
            let into = storing(StorageAction::Write, to, into)?;
            let mut places = vec![from, into];
            places.dedup();
            let (lines, about): (Vec<_>, Vec<_>) = places.into_iter().unzip();
            Ok(vec![Way {
                line: lines.join(&BESIDE.to_string()),
                offer: None,
                about,
            }])
        }
        LineKind::Secret {
            need,
            field,
            addresses,
            ..
        } => {
            if !is_shown(field, MAX_NAME_CHARS) {
                return Err(UNSHOWN.into());
            }
            // Its person's own and no other, only where they said code may
            // see it, and only one that is what the manifest names.
            let fits = |offer: &Offer| {
                let entry = &offer.entry;
                let wanted = offer.is_at(need) || entry.is_called(need);
                entry.live() && is_read(entry) && offer.share.is_none() && wanted
            };
            let way = |offer: Offer| Way {
                line: secret_line(offer.entry.id, field, addresses),
                about: vec![seen_of(&offer.entry, field)],
                offer: Some(offer),
            };
            let offers = ranked(offers()?, need, fits);
            Ok(offers.into_iter().map(way).collect())
        }
        LineKind::Ask {
            action,
            summary,
            payload,
        } => {
            let shown = is_shown(action, MAX_NAME_CHARS)
                && is_line(summary, MAX_SUMMARY_CHARS)
                && are_lines(payload, MAX_PAYLOAD_CHARS);
            if !shown {
                return Err(UNSHOWN.into());
            }
            one(format!("ask:{action}"), action.clone())
        }
        LineKind::Tool { server, tool } => {
            if !is_shown(server, MAX_NAME_CHARS) || !is_line(tool, MAX_VALUE_CHARS) {
                return Err(UNSHOWN.into());
            }
            // The tool as its server declares it: one declared anew is
            // another tool.
            let basis = Basis {
                found: *found,
                session: None,
                device: None,
                execution: None,
                taking: None,
                reduces: false,
                of_the_home: false,
            };
            let grant = core.enter(tx, &basis)?;
            let declared = core.tools.tool(&tx.read_athanor(&grant), server, tool);
            let declared = declared.map_err(Stop::Failed)?.ok_or(NO_TOOL)?;
            let said = (server, tool, declared.digest);
            let said = serde_json::to_string(&said).map_err(|_| UNSHOWN)?;
            let line = format!("{}{}", tools_of(server), Digest::of(said.as_bytes()));
            one(line, format!("Use {} of {server}", spelled(tool)))
        }
        LineKind::Operation {
            operation,
            on,
            called,
            entry,
            registry,
            elsewhere,
        } => {
            let decl = asked_about(&core.catalog, operation).ok_or(NOT_ASKED_ABOUT)?;
            let address = registry.as_ref().map(|it| it.address.as_str());
            let shown = |it: &str| is_shown(it, MAX_VALUE_CHARS);
            if !is_line(on, MAX_VALUE_CHARS) || !address.is_none_or(shown) {
                return Err(UNSHOWN.into());
            }
            // What its person keeps for the registry goes with it, as it is
            // now: with another one it is asked again.
            let credential = registry.as_ref().and_then(|it| it.credential);
            // Which one, or that there is none, is said beside the address:
            // the answers to each are told apart where they are taken back.
            let offer: Option<Offer> = match credential {
                None => None,
                Some(credential) => {
                    let kept = kept_for_a_registry(rows, found.athanor, credential)?;
                    Some(Offer {
                        entry: kept.ok_or(REGISTRY_CREDENTIAL_GONE)?,
                        share: None,
                    })
                }
            };
            // Another credential is another answer's, also one that is kept
            // for the same registry, and so is none.
            let said = serde_json::to_string(&(on, address, credential)).map_err(|_| UNSHOWN)?;
            // Before what may be long, of which the end is cut off.
            let with = registry.as_ref().map(|_| match &offer {
                Some(offer) => format!(" with the credential {}", quoted(&offer.entry.name)),
                None => " without a credential".to_owned(),
            });
            let on = spelled(called.as_ref().unwrap_or(on));
            let with = with.unwrap_or_default();
            let at = address.map(|it| format!(" at {it}")).unwrap_or_default();
            let said = Digest::of(said.as_bytes()).to_string();
            let said = if *elsewhere {
                said.replacen("sha256", ELSEWHERE, 1)
            } else {
                said
            };
            let entry = entry.as_ref().map(|it| it.unversioned().to_string());
            Ok(vec![Way {
                line: format!("operation:{operation}:{said}:{}", entry.unwrap_or_default()),
                offer,
                about: vec![format!("{}{with}: {on}{at}", decl.title)],
            }])
        }
    }
}

/// Whether `by` may ask a line of this kind at all: a secret is shown to an
/// attempt of the run that asks and to no other, a reagent asks for itself
/// as it runs, and the home's own operations are asked about for a turn
/// alone, and so is where its person's files are.
fn may_ask(by: Actor, kind: &LineKind) -> bool {
    match (by, kind) {
        (Actor::Run { id, .. }, LineKind::Secret { to, .. }) => {
            matches!(to, Reader::Attempt { run, .. } if *run == id)
        }
        (Actor::Run { .. }, LineKind::Operation { .. } | LineKind::Move { .. })
        | (Actor::Turn { .. }, LineKind::Secret { .. } | LineKind::Ask { .. }) => false,
        (Actor::Run { .. } | Actor::Turn { .. }, _) => true,
        (Actor::Person(_) | Actor::Standing { .. } | Actor::Home, _) => false,
    }
}

/// What the standing answers decide of a call.
enum Standing {
    Allowed(Box<Way>),
    /// None covers it.
    Silent(Vec<Way>),
}

/// What the standing answers to `line` decide of `ways` to answer it: that of
/// the best way does. Each is to whoever asks (`rows::Grantee`), or to any
/// caller. A credential that its person said is used first, and that comes
/// before the one an answer allows, has them asked about it: it is the first of
/// the ways then. One that comes before only by its provider or its name changes
/// nothing of what was answered. An answer whose time is up, and one whose
/// credential is no longer as it was when it was given, never holds again: it is
/// dropped, and the call is asked anew. So is one to what is asked about each
/// time.
fn standing(
    catalog: &Catalog,
    rows: &RowsMut<'_, '_>,
    athanor: AthanorId,
    line: &Line,
    mut ways: Vec<Way>,
    now: u64,
) -> Result<Standing, Stop> {
    // One for any caller is of the lines the tables give such an answer.
    let first = ways.first().and_then(|way| line_of::<LineName>(&way.line));
    let any = first.is_some_and(|line| authority::tables().any_caller(line).is_some());
    let caller = line.chain.grantee();
    let callers = caller.iter().map(Some).chain(any.then_some(None));
    let mut allowed = None;
    for (at, way) in ways.iter().enumerate() {
        // Each place it is done in, by every line that covers that one.
        let places: Vec<Vec<String>> = match &line.kind {
            LineKind::Storage { path, action, .. } => {
                vec![covering_lines(&storage_line(*action, path))]
            }
            LineKind::Move { path, to, .. } => {
                let written = |path| covering_lines(&storage_line(StorageAction::Write, path));
                vec![written(path), written(to)]
            }
            _ => vec![vec![way.line.clone()]],
        };
        let each_time = asked_on(catalog, &way.line) == authority::Card::LineOnce;
        let bound = way.offer.as_ref().map(|it| bound(&it.entry)).transpose()?;
        let mut everywhere = true;
        for lines in &places {
            let mut here = false;
            for (line, caller) in lines
                .iter()
                .flat_map(|line| callers.clone().map(move |caller| (line, caller)))
            {
                let Some(answer) = rows.answer(athanor, caller, line)? else {
                    continue;
                };
                if !each_time && answer.lets(bound, now) {
                    here = true;
                } else {
                    rows.drop_answer(&answer)?;
                }
            }
            everywhere &= here;
        }
        if everywhere {
            allowed = allowed.or(Some(at));
        }
    }
    let Some(at) = allowed else {
        return Ok(Standing::Silent(ways));
    };
    let is_first = |way: &Way| way.offer.as_ref().is_some_and(Offer::is_first);
    if let Some(first) = ways.iter().take(at).position(is_first) {
        let first = ways.remove(first);
        ways.insert(0, first);
        return Ok(Standing::Silent(ways));
    }
    Ok(Standing::Allowed(Box::new(ways.swap_remove(at))))
}

impl AnswerRow {
    /// Whether its time is over at `now`: it answers nothing from then on.
    fn is_over(&self, now: u64) -> bool {
        self.until.is_some_and(|until| until <= now)
    }

    /// Whether it lets its line on at `now`, with a credential that stands as
    /// `bound` says, if it takes one.
    fn lets(&self, bound: Option<Digest>, now: u64) -> bool {
        !self.is_over(now) && self.bound == bound
    }
}

/// Every line that covers what `line` does: that of each folder it is below as
/// well, for a line of a file or a folder, and itself alone for any other.
fn covering_lines(line: &str) -> Vec<String> {
    let of_storage = line.strip_prefix("storage:");
    let Some((action, path)) = of_storage.and_then(|it| it.split_once(':')) else {
        return vec![line.to_owned()];
    };
    let prefixes = covering(path).into_iter();
    prefixes
        .map(|it| format!("storage:{action}:{it}"))
        .collect()
}

/// Ends the waiting of each card of `athanor`'s person that one of `given`, the
/// answers for good which they have just given at `on`, decides, but for `of`, the
/// one they gave them on: it lets the same caller do what that card asked, or any, by
/// the rule its next call is let on by (`standing`),
/// and with the credential as the card showed it and as it still is.
/// That is the answer to it, and whoever waits there goes on by it. A run whose
/// card was left is over, so nobody waits for that one, and it is withdrawn. What
/// is asked about each time stays, and so does what a version asked that nobody
/// chose.
fn close_covered(
    catalog: &Catalog,
    rows: &RowsMut<'_, '_>,
    athanor: AthanorId,
    (given, of, on): (&[AnswerRow], Option<CardId>, Option<&AnsweredOn>),
    now: u64,
) -> Result<(), Refusal> {
    for row in rows.cards_waiting(athanor)? {
        let waits = Some(row.id) != of && !late(&row, now);
        let Some(asked) = row.line.as_deref().filter(|_| waits) else {
            continue;
        };
        if asked_on(catalog, asked) == authority::Card::LineOnce
            || !are_covered(rows, &row, asked, given, now)?
            || !is_as_shown(rows, &row)?
        {
            continue;
        }
        if asker_is_over(&row) {
            withdrawn(rows, row, now)?;
        } else {
            answered_by_always(rows, row, on.cloned())?;
        }
    }
    Ok(())
}

/// Whether what its person always allows lets on all that `row` asks by the lines it
/// kept, `asked`, now that `given` is among it: each part by whichever answer there
/// is, and one of them at least by one of `given`.
fn are_covered(
    rows: &Rows<'_, '_>,
    row: &CardRow,
    asked: &str,
    given: &[AnswerRow],
    now: u64,
) -> Result<bool, Refusal> {
    let caller = row.grantee();
    let mut to_it = given
        .iter()
        .filter(|it| it.caller.is_none() || it.caller == caller);
    if let (Some(thread), Some(audience_rev)) = (row.thread, row.audience_rev) {
        let there = (thread, audience_rev);
        let is_touched =
            to_it.any(|it| (it.thread, it.audience_rev) == (Some(thread), Some(audience_rev)));
        return Ok(is_touched
            && flow::always(rows, row.athanor, caller.as_ref(), there, now)?.covers(asked)?);
    }
    let parts: Vec<_> = asked.split(BESIDE).collect();
    let lines = parts.iter().flat_map(|part| covering_lines(part));
    let lines: Vec<_> = lines.collect();
    if !to_it.any(|it| lines.contains(&it.line)) {
        return Ok(false);
    }
    for part in parts {
        if !is_always_let(rows, row, part, now)? {
            return Ok(false);
        }
    }
    Ok(true)
}

/// Whether a standing answer lets whoever asked `row` do what the line `part`
/// names, or any caller, with the credential as that card showed it (`standing`).
fn is_always_let(rows: &Rows<'_, '_>, row: &CardRow, part: &str, now: u64) -> Kept<bool> {
    let any = line_of::<LineName>(part)
        .is_some_and(|line| authority::tables().any_caller(line).is_some());
    for caller in row.grantee().iter().map(Some).chain(any.then_some(None)) {
        for line in covering_lines(part) {
            let answer = rows.answer(row.athanor, caller, &line)?;
            if answer.is_some_and(|it| it.lets(row.stood, now)) {
                return Ok(true);
            }
        }
    }
    Ok(false)
}

/// The standing answer `id` of `athanor`'s person that holds at `now`.
/// Anyone else's is not found, as one that never was.
fn own_answer(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    id: &str,
    now: u64,
) -> Result<AnswerRow, Refusal> {
    let holds =
        |row: &AnswerRow| row.athanor == athanor && row.until.is_none_or(|until| now < until);
    rows.answer_named(id)?.filter(holds).ok_or(NO_ANSWER)
}

/// Whom `answer` is to, as its person reads it: each entry by its name and by whose it
/// is (`by_makers`), and one of a crew with all of them.
fn is_to(core: &Core, own: &AthanorRead<'_, '_>, answer: &AnswerRow) -> Result<String, Refusal> {
    if let Some(all) = all_of(&answer.named, answer.thread.is_some()) {
        return Ok(all.to_owned());
    }
    let of_a_card = answer.definition.is_none();
    match answer.caller.as_ref().filter(|_| of_a_card) {
        Some(caller) => by_makers(core, own, &answer.named, caller),
        None => Ok(answer.named.clone()),
    }
}

/// The entries that are `named` as an answer to `caller` names them, each by whose it
/// is too where versions from other hands were chosen by that name: two of the same are
/// two tools then.
fn by_makers(
    core: &Core,
    own: &AthanorRead<'_, '_>,
    named: &str,
    caller: &Grantee,
) -> Result<String, Refusal> {
    let mut whom = Vec::new();
    for (name, tool) in named.split(THROUGH).zip(caller.tools()) {
        let entry = EntryRef::parse(name).ok();
        let makers = entry.map(|entry| core.entries.makers(own, &entry));
        let makers = makers.transpose()?.unwrap_or_default();
        let maker = makers.iter().find(|(it, _)| it == tool);
        whom.push(match maker.filter(|_| makers.len() > 1) {
            Some((_, maker)) => format!("{name}, from {maker},"),
            None => name.to_owned(),
        });
    }
    Ok(whom.join(THROUGH))
}

/// The standing answers of `athanor`'s person after `after`, in the order they
/// were given, and whether there are more. `own` are the athanor's rows.
pub(crate) fn answers(
    core: &Core,
    (rows, athanor, own): (&Rows<'_, '_>, AthanorId, &AthanorRead<'_, '_>),
    after: &str,
    now: u64,
) -> Result<(Vec<system::Answer>, bool), Refusal> {
    const PAGE: usize = 50;
    let mut page = rows.answers_after(athanor, after, now, PAGE + 1)?;
    let more = page.len() > PAGE;
    page.truncate(PAGE);
    let read = |row: AnswerRow| {
        let line = line_of(&row.kind).ok_or(StoreError::Corrupt {
            statement: "ANSWERS_AFTER",
        })?;
        Ok(system::Answer {
            may_be_for_any: may_be_for_any(&row),
            caller: is_to(core, own, &row)?,
            about: row.about,
            answer: row.id,
            line,
            until: row.until,
        })
    };
    let page: Result<_, Refusal> = page.into_iter().map(read).collect();
    Ok((page?, more))
}

/// The entry that `line` is about, of one that asks about an operation on or
/// with one. A digest is written with a `:` in it, and an entry with some.
fn entry_of(line: &str) -> Option<&str> {
    let entry = line.splitn(5, ':').nth(4)?;
    let is_one = line_of(line) == Some(LineName::Operation) && !entry.is_empty();
    is_one.then_some(entry)
}

/// Drops all that was answered and is asked about `entry`, which is removed,
/// as `drops` does. With `doing`, those alone that are about that operation, of an
/// entry that stays.
pub(crate) fn forgets(
    rows: &RowsMut<'_, '_>,
    athanor: AthanorId,
    entry: &EntryRef,
    doing: Option<&OpName>,
) -> Result<(), Refusal> {
    let entry = entry.unversioned().to_string();
    let is_of_it = |line: &str| {
        let does = |name: &OpName| line.split(':').nth(1) == Some(name.as_str());
        entry_of(line) == Some(entry.as_str()) && doing.is_none_or(does)
    };
    drops(rows, athanor, "operation", is_of_it)
}

/// The same of every tool of the server `server`, which is disconnected.
pub(crate) fn forgets_server(
    rows: &RowsMut<'_, '_>,
    athanor: AthanorId,
    server: &str,
) -> Result<(), Refusal> {
    let of = tools_of(server);
    drops(rows, athanor, "tool", |line| line.starts_with(&of))
}

/// What the line of every tool of the server `server` begins with, which no
/// line of another's does: a server's name has no `:` in it.
fn tools_of(server: &str) -> String {
    format!("tool:{server}:")
}

/// Drops all that was always allowed to the tools of `versions`, by themselves or
/// with others, and withdraws what any of them waits for, or what it started.
pub(crate) fn ends_tools(
    rows: &RowsMut<'_, '_>,
    athanor: AthanorId,
    versions: &[ToolVersion],
) -> Result<(), Refusal> {
    let tools: HashSet<_> = versions.iter().map(|it| it.tool).collect();
    for tool in &tools {
        rows.drop_answers_to(athanor, tool)?;
    }
    withdraw_code(rows, athanor, |it| {
        versions.iter().any(|of| of.manifest == it)
    })
}

/// Withdraws the cards that wait for what a version asked whose manifest
/// `is_it`, or what one started that did.
pub(crate) fn withdraw_code(
    rows: &RowsMut<'_, '_>,
    athanor: AthanorId,
    is_it: impl Fn(Digest) -> bool,
) -> Result<(), Refusal> {
    for row in rows.cards_waiting(athanor)? {
        if row.code.iter().any(|it| is_it(it.manifest)) {
            withdrawn(rows, row, rows.now())?;
        }
    }
    Ok(())
}

/// Has the cards that wait for what any of `versions` asked, or what it started did,
/// be of the tool it is now, or of none, and drops all that was always allowed to a
/// tool of which none of them is chosen, by itself or with others.
pub(crate) fn are_now(
    rows: &RowsMut<'_, '_>,
    athanor: AthanorId,
    versions: &[ToolVersion],
) -> Result<(), Refusal> {
    let tools: HashSet<_> = versions.iter().map(|it| it.tool).collect();
    let chosen = versions.iter().filter(|it| it.is_chosen);
    let used: HashSet<_> = chosen.map(|it| it.tool).collect();
    for tool in tools.difference(&used) {
        rows.drop_answers_to(athanor, tool)?;
    }
    for mut row in rows.cards_waiting(athanor)? {
        let stood = row.code.clone();
        for it in &mut row.code {
            let now = versions.iter().find(|of| of.manifest == it.manifest);
            it.tool = now.map_or(it.tool, |now| now.code().tool);
        }
        if row.code != stood {
            keep(rows, &mut row)?;
        }
    }
    Ok(())
}

/// Drops the standing answers of the kind `kind` that `is_of_it`, withdraws
/// the cards that wait about it, and ends what was allowed once of it and is
/// not used yet.
fn drops(
    rows: &RowsMut<'_, '_>,
    athanor: AthanorId,
    kind: &str,
    is_of_it: impl Fn(&str) -> bool,
) -> Result<(), Refusal> {
    for answer in rows.answers_of(athanor, kind)? {
        if is_of_it(&answer.line) {
            rows.drop_answer(&answer)?;
        }
    }
    for row in rows.cards_waiting(athanor)? {
        if row.line.as_deref().is_some_and(&is_of_it) {
            withdrawn(rows, row, rows.now())?;
        }
    }
    for mut row in rows.cards_allowed(athanor)? {
        let is_given = is_unspent(&row) && row.deadline != Some(0);
        if is_given && row.line.as_deref().is_some_and(&is_of_it) {
            lapse(rows, &mut row)?;
        }
    }
    Ok(())
}

/// Takes back the standing answer `id`: the next such call asks again. What
/// was allowed once of anything that it covers and is not used yet goes with it.
pub(crate) fn forget(
    rows: &RowsMut<'_, '_>,
    athanor: AthanorId,
    id: &str,
    now: u64,
) -> Result<(), Refusal> {
    let answer = own_answer(rows, athanor, id, now)?;
    rows.drop_answer(&answer)?;
    let same = |row: &CardRow| {
        let line = match answer.thread {
            // The same words may have been shown there as drawn from more.
            Some(thread) => row.thread == Some(thread),
            None => {
                let mut lines = row.line.iter().flat_map(|line| line.split(BESIDE));
                lines.any(|line| covering_lines(line).contains(&answer.line))
            }
        };
        line && (answer.caller.is_none() || row.grantee() == answer.caller)
    };
    let given = rows.cards_allowed(athanor)?.into_iter();
    for mut row in given.filter(|row| is_unspent(row) && same(row)) {
        lapse(rows, &mut row)?;
    }
    Ok(())
}

/// Who a standing answer for any caller is for, as its person reads it.
const ANYONE: &str = "Any reagent";

/// The standing answer `id`, if its person may have it cover any caller.
fn narrow(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    id: &str,
    now: u64,
) -> Result<AnswerRow, Refusal> {
    const NOT_BROADENED: Refusal = Refusal::new(
        Class::InvalidArgument,
        Reason::new("answer_not_for_any"),
        "This can only be allowed to the one that asked.",
    );
    let answer = own_answer(rows, athanor, id, now)?;
    let may_be = may_be_for_any(&answer);
    may_be.then_some(answer).ok_or(NOT_BROADENED)
}

/// Whether `answer` may be made one for any caller: one caller has it, and the
/// tables give its line such an answer.
fn may_be_for_any(answer: &AnswerRow) -> bool {
    let any = line_of::<LineName>(&answer.line)
        .is_some_and(|line| authority::tables().any_caller(line).is_some());
    any && answer.caller.is_some()
}

/// What a confirmation shows of the standing answer that `system.broaden`
/// is about to have cover any caller. Nothing for any other operation, and
/// nobody is asked to sign for one that cannot be.
fn broadening(
    rows: &Rows<'_, '_>,
    now: u64,
    found: &Found,
    decl: &OpDecl,
    asked: Arguments<'_>,
) -> Result<Vec<Also>, Refusal> {
    if decl.name != SystemBroaden::NAME {
        return Ok(Vec::new());
    }
    let id = asked.get("answer").and_then(json::Value::as_text);
    let answer = narrow(rows, found.athanor, id.unwrap_or_default(), now)
        .map_err(|why| why.at(Stage::Fresh))?;
    Ok(vec![
        Also::says("allows", "Always allow covers", answer.about),
        Also::says("until_now", "Until now for", answer.named),
        Also::says("from_now", "From now on for", ANYONE),
    ])
}

/// Has the standing answer `id` cover any caller, under the id it has, and answer
/// each card that waits for what it allows. It is one answer still: its person
/// takes it back whole.
pub(crate) fn broaden(
    catalog: &Catalog,
    rows: &RowsMut<'_, '_>,
    athanor: AthanorId,
    id: &str,
    now: u64,
) -> Result<(), Refusal> {
    let answer = narrow(rows, athanor, id, now)?;
    rows.drop_answer(&answer)?;
    let broad = AnswerRow {
        caller: None,
        named: ANYONE.to_owned(),
        ..answer
    };
    rows.put_answer(&broad)?;
    close_covered(catalog, rows, athanor, (&[broad], None, None), now)
}

/// Whether the answer `id` of `athanor`'s person covers any caller.
pub(crate) fn is_broad(rows: &Rows<'_, '_>, athanor: AthanorId, id: &str) -> Kept<bool> {
    let row = rows.answer_named(id)?;
    Ok(row.is_some_and(|row| row.athanor == athanor && row.caller.is_none()))
}

/// The credential of `entry` as the teller is handed it.
fn attachable(core: &Core, rows: &Rows<'_, '_>, entry: &EntryRow) -> Result<Attachable, Refusal> {
    let held = rows.envelope(entry.id, entry.revision)?;
    let held = held.ok_or(NO_CREDENTIAL)?;
    Ok(Attachable {
        generation: core.store.generation(),
        bound: bound(entry)?,
        binding: *held.binding,
        envelope: held.envelope,
        ends_by: None,
    })
}

/// Permission for one request that the credential of `entry` is attached to.
fn attaching(
    core: &Core,
    rows: &Rows<'_, '_>,
    line: Digest,
    entry: &EntryRow,
) -> Result<Allowed, Refusal> {
    Ok(Allowed {
        line,
        credential: Some(Box::new(attachable(core, rows, entry)?)),
        lent: None,
        disclosure: None,
    })
}

/// What `allowed` attaches as it is now, if it may be attached still
/// (`Cards::stands`).
pub(crate) fn stands(core: &Core, tx: &WriteTx<'_>, allowed: Allowed) -> Result<Allowed, Refusal> {
    let Some(held) = &allowed.credential else {
        return Ok(allowed);
    };
    let rows = core.rows(tx);
    let entry = grants::as_bound(&rows, held.binding.entry, held.bound);
    let entry = entry.map_err(|why| if why == NO_ENTRY { NO_CREDENTIAL } else { why })?;
    if let Some(Lent {
        share,
        revision,
        by,
    }) = allowed.lent
        && shares::stands(core, tx, by, share)? != Some(revision)
    {
        return Err(NO_CREDENTIAL);
    }
    let credential = if entry.revision == held.binding.revision {
        allowed.credential
    } else {
        Some(Box::new(attachable(core, &rows, &entry)?))
    };
    Ok(Allowed {
        credential,
        ..allowed
    })
}

/// Permission for the one call `line`, answered in `way`. A secret's is
/// written down as disclosed before it is given.
fn allow(
    core: &Core,
    rows: &RowsMut<'_, '_>,
    line: &Line,
    way: &Way,
    now: u64,
) -> Result<Allowed, Refusal> {
    let mut allowed = Allowed {
        line: line.digest,
        credential: None,
        lent: None,
        disclosure: None,
    };
    if let Some(offer) = &way.offer {
        if let LineKind::Secret { field, to, .. } = &line.kind {
            let held = attachable(core, rows, &offer.entry)?;
            let recorded = Disclosure::recorded(rows, held, field.clone(), to.clone(), now)?;
            allowed.disclosure = Some(Box::new(recorded));
        } else {
            // What another shares is used as often as its owner lets it be,
            // and each use is counted in the commit that allows it.
            let lent = offer.share.zip(line.by.person());
            let lent = lent.map(|((share, revision), by)| Lent {
                share,
                revision,
                by,
            });
            if let Some(Lent { share, by, .. }) = lent {
                core.judge.count(rows, share, by, shares::day(now))?;
            }
            let attached = attaching(core, rows, line.digest, &offer.entry)?;
            return Ok(Allowed { lent, ..attached });
        }
    }
    Ok(allowed)
}

/// The most characters of the name of an action, a server or a field, of a
/// reagent's own line, and of what exactly it would do.
const MAX_NAME_CHARS: usize = 80;
const MAX_SUMMARY_CHARS: usize = 200;
const MAX_PAYLOAD_CHARS: usize = 4_096;
/// Of that as a card shows it, with what nobody would see in it spelled out: as
/// many as one frame has room for beside all else there may be on a card.
const MAX_SPELLED_CHARS: usize = 6_144;
/// Of what a standing answer is about: the longest path is said whole there,
/// however much of it has to be spelled out.
const MAX_ABOUT_CHARS: usize = 3_700;

/// What ends or indents a line of a text of several.
const BREAKS: [char; 5] = ['\n', '\r', '\t', '\u{2028}', '\u{2029}'];

/// Whether `text` is one line that is shown as it is: something, no longer
/// than `most`, and nothing in it that nobody sees.
fn is_shown(text: &str, most: usize) -> bool {
    is_line(text, most) && !text.chars().any(is_unseen)
}

/// Whether `text` says something on one line, in no more than `most` characters,
/// and reads in the order it is written (`words::is_line`). An answer that stands
/// is kept by it, and the end of a line parts two of them (`BESIDE`). Whatever else
/// nobody would see in it is spelled out where it is shown.
fn is_line(text: &str, most: usize) -> bool {
    !text.trim().is_empty() && text.chars().count() <= most && words::is_line(text)
}

/// The same of a text of several lines.
fn are_lines(text: &str, most: usize) -> bool {
    let is_one = |line: &str| line.is_empty() || words::is_line(line);
    (1..=most).contains(&text.chars().count()) && text.split(BREAKS).all(is_one)
}

/// `text` on one line, without what nobody would see in it.
pub(crate) fn inert(text: &str) -> String {
    let shown = |c: char| match c {
        c if BREAKS.contains(&c) => Some(' '),
        c if is_unseen(c) => None,
        c => Some(c),
    };
    text.chars().filter_map(shown).collect()
}

/// As many of `items`, each without what nobody would see in it, as `room`
/// characters hold, and how many more there are. One of them at the least is
/// among them where each may be as long as a line of a card and `room` is more.
pub(crate) fn in_room(items: &[String], mut room: usize) -> Vec<String> {
    let mut shown = Vec::new();
    for item in items {
        let item = shortened(&inert(item), MAX_VALUE_CHARS);
        let length = item.chars().count();
        // One line is the count's.
        if length > room || shown.len() + 1 == MAX_ITEMS {
            break;
        }
        room -= length;
        shown.push(item);
    }
    let more = items.len() - shown.len();
    if more > 0 {
        shown.push(format!("{more} more"));
    }
    shown
}

/// What a card of `line` shows, held to what a card may show: who asks,
/// what the line itself says, what its asker shows of it, and the
/// credential of the best of `ways` beside the names of the others that fit.
/// What tells exactly what would be done is shown whole (`named`), and
/// anything else without what nobody would see in it.
fn shown(
    (core, own): (&Core, &AthanorRead<'_, '_>),
    line: &Line,
    ways: &[Way],
    (begun_by, from, who): (Option<BegunBy>, Option<AskedFrom>, Option<OfTheCrew>),
) -> Result<String, Refusal> {
    let links = line.chain.links();
    let entries = links.iter().map(|it| it.entry.as_ref());
    let entries: Vec<_> = match (entries.collect::<Option<_>>(), line.by) {
        (Some(entries), _) => entries,
        (None, Actor::Turn { .. }) => Vec::new(),
        // A run is of an entry, and so is each that it was started by.
        (None, _) => return Err(NOT_A_LINE),
    };
    let mut versions = entries.iter().map(ToString::to_string);
    let began = versions.next();
    let caller = began.unwrap_or_else(|| named_as(who.as_ref()));
    // What is always allowed is allowed to the tools, and no version is said.
    // One that starts itself is one (`rows::Grantee`), and one of another maker that has
    // its name is not.
    let mut tools: Vec<_> = links.iter().collect();
    tools.dedup_by(|it, before| {
        let is_one = it.code.tool.is_some() && it.code.tool == before.code.tool;
        is_one || it.code.manifest == before.code.manifest
    });
    let tools = tools.iter().filter_map(|it| it.entry.as_ref());
    let tools: Vec<_> = tools.map(|it| it.unversioned().to_string()).collect();
    let tool = if tools.is_empty() {
        THE_ROLE.to_owned()
    } else {
        tools.join(THROUGH)
    };
    let fact = |label: &str, value: &str, untrusted| ShownFact {
        label: label.to_owned(),
        value: value.to_owned(),
        untrusted,
        kind: FactKind::Plain,
    };
    let mut facts = vec![fact(ASKED_BY, &caller, false)];
    let through = Fact::everybody("Through", versions).into_iter();
    facts.extend(through.map(|it| fact(&it.label, &it.value, it.untrusted)));
    if let Some(AskedFrom { what, called }) = from {
        facts.push(fact(ASKED_FROM, what, false));
        // Its person or a model wrote it.
        facts.extend(called.map(|called| fact("Name", &inert(&called), true)));
    }
    // What somebody else wrote, whole: of two that differ, no two read alike.
    let whole = |label: &str, text: &str| {
        let pieces = Fact::whole(label, text).into_iter();
        pieces.map(|it| fact(&it.label, &it.value, it.untrusted))
    };
    let (mut payload, mut what) = (None, None);
    let title = match &line.kind {
        LineKind::Aloud { .. } => "Share this in a shared thread",
        LineKind::Http { .. } => "Send a request",
        LineKind::Credential { .. } => "Use a credential",
        LineKind::Storage {
            path,
            action,
            writes,
            declared: _,
        } => {
            facts.extend(whole("Path", path));
            what.clone_from(writes);
            match action {
                StorageAction::Read => "Read a file",
                StorageAction::Write => "Write a file",
                StorageAction::List => "List a folder",
                StorageAction::Delete if path.ends_with('/') => "Delete a folder",
                StorageAction::Delete => "Delete a file",
            }
        }
        LineKind::Move { path, to, .. } => {
            facts.extend(whole("From", path));
            facts.extend(whole("To", to));
            if path.ends_with('/') {
                "Move a folder"
            } else {
                "Move a file"
            }
        }
        LineKind::Operation {
            operation,
            on,
            called,
            entry: _,
            registry,
            elsewhere: _,
        } => {
            let decl = asked_about(&core.catalog, operation).ok_or(NOT_ASKED_ABOUT)?;
            // What it is done to is called what its operation's catalog file calls it.
            let named = |of: &Resource| {
                let mut labels = decl.labels.iter();
                labels
                    .find(|(arg, _)| *arg == of.arg)
                    .map(|(_, label)| *label)
            };
            let label = decl.resource.as_ref().and_then(named).unwrap_or("On");
            facts.extend(whole(label, called.as_ref().unwrap_or(on)));
            facts.extend(
                registry
                    .iter()
                    .map(|it| fact("Registry", &it.address, false)),
            );
            decl.title
        }
        LineKind::Secret {
            field, addresses, ..
        } => {
            facts.push(fact("Field", field, true));
            let to = addresses.iter();
            facts.extend(to.flat_map(|it| whole("It may send it to", it)));
            "Show a credential to a reagent"
        }
        LineKind::Ask {
            action,
            summary,
            payload: operation,
        } => {
            facts.push(fact("Action", action, true));
            facts.extend(whole("It will", summary));
            let exactly = spelled_but(operation, &BREAKS);
            if exactly.chars().count() > MAX_SPELLED_CHARS {
                return Err(MORE_THAN_A_CARD);
            }
            payload = Some(exactly);
            "Allow what a reagent asks for"
        }
        LineKind::Tool { server, tool } => {
            // Its server named the tool, and its person the server.
            facts.extend(whole("Tool", tool));
            facts.push(fact("Server", server, false));
            "Use a tool"
        }
    };
    let (best, others) = ways.split_first().ok_or(NO_CREDENTIAL)?;
    if let Some(offer) = &best.offer {
        let label = match offer.share {
            None => "Credential",
            Some(_) => "Credential shared with you",
        };
        facts.push(fact(label, &called::name(&offer.entry.name), false));
    }
    let of = |it: &Fact| ShownFact {
        kind: it.kind,
        ..fact(&inert(&it.label), &inert(&it.value), it.untrusted)
    };
    facts.extend(line.facts.iter().map(of));
    let others = others.iter().filter_map(|way| way.offer.as_ref());
    let others: Vec<_> = others.map(|offer| quoted(&offer.entry.name)).collect();
    if !others.is_empty() {
        let others = shortened(&others.join(", "), MAX_VALUE_CHARS);
        facts.push(fact(
            "Other credentials that fit (not used)",
            &others,
            false,
        ));
    }
    let bounded = |fact: &ShownFact| {
        let label = fact.label.chars().count();
        (1..=MAX_LABEL_CHARS).contains(&label) && fact.value.chars().count() <= MAX_VALUE_CHARS
    };
    // An Aqua makes versions of what was made here, and of nobody else's.
    let aquas = if links.iter().any(|it| it.code.is_own) {
        ", also ones your Aqua makes"
    } else {
        ""
    };
    let versions = match tools.len() {
        0 => None,
        1 => Some(format!(
            "Every version of {tool} you use from the same maker{aquas}"
        )),
        _ => {
            let caller = line.chain.grantee();
            let whom = caller
                .map(|it| by_makers(core, own, &tool, &it))
                .transpose()?;
            let whom = whom.unwrap_or_else(|| tool.clone());
            let whom = whom.trim_end_matches(',');
            Some(format!(
                "Only {whom}. Every version of each you use from the same maker{aquas}"
            ))
        }
    };
    let bound = best.offer.as_ref().map(|it| bound(&it.entry)).transpose()?;
    let about = best.about.iter();
    let always = Always {
        caller: tool,
        about: about
            .map(|it| shortened(&inert(it), MAX_ABOUT_CHARS))
            .collect(),
        versions,
        share: best
            .offer
            .as_ref()
            .and_then(|offer| offer.share)
            .map(|(share, _)| share),
        bound,
    };
    let for_good = asked_on(&core.catalog, &best.line) != authority::Card::LineOnce;
    let always = for_good.then_some(always);
    // More for each thing that allowing it always would allow, and for what that counts
    // for.
    let adds = always.as_ref().map_or(0, |always| {
        let about = best.about.iter().map(|it| pieces("", it).count());
        let is_aloud = flow::audience(&line.kind).is_some();
        about.sum::<usize>() + counts_for(always.whom(is_aloud)).count()
    });
    let takes = facts.len() + adds;
    if takes > MAX_FACTS || !facts.iter().all(bounded) {
        // Where it is mostly for how many read there, that is said.
        let readers = facts.iter().filter(|it| is_of(&it.label, flow::READ_BY));
        let (of_them, all) = readers.fold((0, 0), |(facts, all), fact| {
            (facts + 1, all + fact.value.split(", ").count())
        });
        return Err(if of_them * 2 > takes {
            too_many_read(all)
        } else {
            MORE_THAN_A_CARD
        });
    }
    let shown = Shown {
        title: title.to_owned(),
        facts,
        payload,
        writes: what,
        is_read_here: matches!(
            line.kind,
            LineKind::Storage {
                action: StorageAction::Write,
                ..
            }
        ),
        always,
        begun_by,
        unnamed: who.map(|it| unnamed(&it).to_owned()),
    };
    serde_json::to_string(&shown).map_err(|_| UNSHOWN)
}

/// Who of its person's crew asks, as a card says it to them: by name alone, whoever is
/// their Aqua. What they called that one are their own words on a line that the home
/// vouches for: those stand between marks, and read as a name and as nothing else the
/// line could say.
fn named_as(who: Option<&OfTheCrew>) -> String {
    who.map_or_else(|| THE_ROLE.to_owned(), |it| quoted(&it.called))
}

/// The same without the name.
const fn unnamed(who: &OfTheCrew) -> &'static str {
    if who.as_aqua {
        THE_ROLE
    } else {
        "One of your crew"
    }
}

/// Where a line was asked from, as its card says it.
struct AskedFrom {
    what: &'static str,
    /// What the schedule, the webhook or the feed is called.
    called: Option<String>,
}

/// Where `begun_by` says a line was asked from: never what was said there, nor
/// in which chat. None where nobody says, or what began it is gone.
fn asked_from(
    core: &Core,
    rows: (&Rows<'_, '_>, &AthanorRead<'_, '_>),
    begun_by: Option<BegunBy>,
) -> Result<Option<AskedFrom>, Refusal> {
    let (home, own) = rows;
    let from = |what, called| Some(AskedFrom { what, called });
    let id = match begun_by {
        None => return Ok(None),
        Some(BegunBy::Person) => return Ok(from(IN_CYFR, None)),
        Some(BegunBy::Standing(id)) => id,
    };
    let Some(row) = home.standing(id)? else {
        return Ok(None);
    };
    let what = match row.kind {
        StandingKind::Channel => return Ok(from("A chat", None)),
        StandingKind::Schedule => "A schedule",
        StandingKind::Webhook => "A webhook",
        StandingKind::Feed => "A feed",
    };
    Ok(from(what, core.definitions.called(own, id)?))
}

/// Decides one guarded call: by what its person refused on the card of this very
/// question, by a standing answer, by what they allowed on that card, or by a
/// card raised here. A call a card was raised for
/// is decided of the credential that card showed: once it no longer covers
/// the request the call is refused, whatever else would. The card of a run that
/// is not watched is left for its person at once, and is one that waits for
/// them already where that is the same to them (`waits_already`).
pub(crate) fn line(
    core: &Core,
    tx: &WriteTx<'_>,
    line: Line,
    is_watched: bool,
) -> Result<Checked, Refusal> {
    match decided(core, tx, line, is_watched) {
        Ok(checked) => Ok(checked),
        Err(Stop::Refused(why)) => Ok(Checked::Refused(why)),
        Err(Stop::Failed(why)) => Err(why),
    }
}

fn decided(core: &Core, tx: &WriteTx<'_>, line: Line, is_watched: bool) -> Result<Checked, Stop> {
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    let line = &flow::told(&rows, line)?;
    let asker = asker(line.by, line.fence).ok_or(NOT_A_LINE)?;
    let claim = match line.by {
        Actor::Run { id: run, .. } => Execution::Run {
            run,
            attempt: line.fence,
        },
        Actor::Turn { id: turn, .. } => Execution::Turn {
            turn,
            fence: line.fence,
        },
        Actor::Person(_) | Actor::Standing { .. } | Actor::Home => return Err(NOT_A_LINE.into()),
    };
    if !may_ask(line.by, &line.kind) {
        return Err(NOT_A_LINE.into());
    }
    let person = line.by.person().ok_or(NOT_A_LINE)?;
    // The person the asker acts for, as the rows have them now, and the
    // attempt or the step itself: one that ended, or that another took
    // over, asks for nothing and is answered nothing.
    let basis = core.continuing(tx, person, claim, None)?;
    let own = core.enter(tx, &basis)?;
    let begun_by = core.fences.begun_by(&tx.read_athanor(&own), claim)?;
    let who = core.fences.of_the_crew(&tx.read_athanor(&own), claim)?;
    let found = basis.found;
    let asked = rows.card_asked(found.athanor, &asker, line.number)?;
    let another = |row: &CardRow| row.digest != line.digest || !row.is_by(&line.chain);
    if asked.as_ref().is_some_and(another) {
        return Err(ANOTHER.into());
    }
    // What its person said on the card of this very call is the answer to it,
    // whatever else they have allowed since, and so is that they said nothing in
    // its time.
    let asked = asked.map(|row| current(&rows, row, now)).transpose()?;
    if let Some(why) = asked.as_ref().and_then(|row| refused_by(row, now)) {
        return Err(why.into());
    }
    let mut ways = named(core, tx, &rows, &found, line)?;
    if let Some(row) = &asked {
        ways.retain(|way| Some(&way.line) == row.line.as_ref());
    }
    if ways.is_empty() {
        // What a card asked about is no more, or none ever was.
        let why = match &line.kind {
            // Nobody was asked, since they have none. What would fit is said,
            // and nothing of what they have: it may be code that is told.
            LineKind::Credential {
                destination,
                placement,
                to,
                ..
            } if asked.is_none() => Refusal {
                message: format!(
                    "{} It needs one for {} at {}, sent as {placement}. Add one under Settings \
                     → Credentials, or replace yours there.",
                    NO_CREDENTIAL.message,
                    to.method.word(),
                    channels::at(&to.host, destination.port),
                )
                .into(),
                ..NO_CREDENTIAL
            },
            LineKind::Credential { .. } | LineKind::Secret { .. } => NO_CREDENTIAL,
            _ => ANOTHER,
        };
        return Err(why.into());
    }
    let ways = match standing(&core.catalog, &rows, found.athanor, line, ways, now)? {
        Standing::Allowed(way) => {
            let allowed = allow(core, &rows, line, &way, now)?;
            if let Some(row) = asked {
                done_by_always(&rows, row)?;
            }
            return Ok(Checked::Allowed(allowed));
        }
        Standing::Silent(ways) => ways,
    };
    if let Some(mut row) = asked {
        if waits(&row) {
            return Ok(Checked::Asked(row.id));
        }
        let (true, Some(way)) = (allows_once(&row, now), ways.first()) else {
            return Err(DENIED.into());
        };
        // What stands otherwise by now is another credential: it is asked
        // about anew.
        if !is_as_shown(&rows, &row)? {
            lapse(&rows, &mut row)?;
            return Err(NOT_NEXT.into());
        }
        let allowed = allow(core, &rows, line, way, now)?;
        // What it allowed is done once.
        row.state = CardState::Spent;
        keep(&rows, &mut row)?;
        return Ok(Checked::Allowed(allowed));
    }
    let (state, deadline) = if is_watched {
        (CardState::Open, Some(now + WAITS_MS))
    } else {
        (CardState::Left, None)
    };
    if line.until.is_some_and(|until| Some(until) < deadline) {
        return Err(NOBODY_ANSWERED.into());
    }
    let from = asked_from(core, (&rows, &tx.read_athanor(&own)), begun_by)?;
    let owned = tx.read_athanor(&own);
    let shown = shown((core, &owned), line, &ways, (begun_by, from, who))?;
    let best = ways.into_iter().next().ok_or(NO_CREDENTIAL)?;
    let stood = best.offer.as_ref().map(|it| bound(&it.entry)).transpose()?;
    let kind = match line.kind {
        LineKind::Ask { .. } => CardKind::Ask,
        _ => CardKind::Line,
    };
    let (thread, audience_rev) = flow::audience(&line.kind).unzip();
    let mut row = CardRow {
        id: CardId::mint(now, entropy::bytes()?),
        athanor: found.athanor,
        kind,
        asker,
        number: Some(line.number),
        digest: line.digest,
        code: Asking::of(&line.chain),
        line: Some(best.line),
        entry: best.offer.map(|offer| offer.entry.id),
        stood,
        shown,
        thread,
        audience_rev,
        revision: 0,
        state,
        verdict: None,
        deadline,
        seq: 0,
        asked_of: None,
        kept_from: None,
        put_away: Vec::new(),
        answered_on: None,
        answered_through: None,
        signed_by: None,
    };
    if asker_is_over(&row) {
        forget_passing(&mut row)?;
    }
    if !is_watched && let Some(card) = waits_already(&rows, &row)? {
        return Ok(Checked::Asked(card));
    }
    if !asker_is_over(&row) && is_unshown(&line.kind) {
        return Err(Stop::Failed(WRITE_NOT_SHOWN));
    }
    supersede(&rows, line.by, &row, now)?;
    raise(&rows, &mut row)?;
    Ok(Checked::Asked(row.id))
}

/// Withdraws what waits of the question that `by`, a turn, asks on `row` from now on,
/// of the same words to those who read there by then: others do now, and what was
/// said on that card would be the answer to nothing. What waits at it asks again, and
/// has the card of `row`. A run asks of each step by itself, and waits at the card it
/// has.
fn supersede(rows: &RowsMut<'_, '_>, by: Actor, row: &CardRow, now: u64) -> Kept<()> {
    if row.thread.is_none() || !matches!(by, Actor::Turn { .. }) {
        return Ok(());
    }
    for old in rows.cards_about(row.athanor, &row.asker, row.digest)? {
        if old.thread == row.thread && old.code == row.code {
            gone(rows, old, now)?;
        }
    }
    Ok(())
}

/// The card that a run which is over left for its person, and that is the same to
/// them as `row` would be: it says the same to the last word, what began it
/// included, and what they always allow by it covers the same, of the same code
/// and with the credential as it stands. The two calls may differ in what no card
/// shows, as in what stands behind a page's `?` or in what a file is to hold:
/// neither is made by the answer, which is for the next run.
fn waits_already(rows: &Rows<'_, '_>, row: &CardRow) -> Kept<Option<CardId>> {
    let asks = |it: &CardRow| {
        (it.kind, &it.code) == (row.kind, &row.code)
            && (&it.line, it.entry, it.stood) == (&row.line, row.entry, row.stood)
            && (it.thread, it.audience_rev) == (row.thread, row.audience_rev)
            && it.shown == row.shown
    };
    let mut waiting = rows.cards_waiting(row.athanor)?.into_iter();
    let same = waiting.find(|it| asker_is_over(it) && asks(it));
    Ok(same.map(|it| it.id))
}

/// One answer to one card, as `system.settle` was called with it.
#[derive(Clone, Copy)]
pub(crate) struct Settlement {
    pub(crate) card: CardId,
    pub(crate) revision: u64,
    pub(crate) verdict: Verdict,
    /// The key that signed it, which was verified.
    pub(crate) signed_by: Option<Digest>,
}

impl Settlement {
    pub(crate) fn of(args: &SystemSettleArgs) -> Self {
        Self {
            card: args.card,
            revision: args.revision,
            verdict: args.verdict,
            signed_by: None,
        }
    }
}

/// What a card that waits no more answers whoever answers it again: what
/// became of it, by the verdict it was given.
fn answered(row: &CardRow) -> Refusal {
    let message = match (row.state, row.verdict) {
        (CardState::Settled | CardState::Spent, Some(verdict)) => {
            format!("This card was already answered: {}.", verdict.said()).into()
        }
        (CardState::Withdrawn, _) => "This card is no longer needed.".into(),
        (CardState::Expired, _) => "This card has timed out.".into(),
        (CardState::Open | CardState::Left | CardState::Settled | CardState::Spent, _) => {
            SETTLED.message
        }
    };
    Refusal { message, ..SETTLED }
}

/// The card `found`'s person is about to answer: theirs, one their surface
/// may give this verdict, waiting, and the one they were shown. Anyone
/// else's is not found, as one that never was. What the surface may not
/// answer so is refused before anything of how the card stands is said.
pub(crate) fn waiting(
    core: &Core,
    rows: &Rows<'_, '_>,
    found: &Found,
    settlement: &Settlement,
    now: u64,
) -> Result<CardRow, Refusal> {
    let row = rows.card(settlement.card)?;
    let own = |row: &CardRow| row.athanor == found.athanor && is_asked_of(row, found);
    let row = row.filter(own).ok_or(NOT_FOUND)?;
    let CardEvent { state, verdict, .. } = had_by(&row, CardEvent::of(&row), found);
    let row = CardRow {
        state,
        verdict,
        ..row
    };
    let surface = Surface::of(rows, found.via)?;
    let so = circumstances(core, &row, surface)?;
    let (tables, card) = (authority::tables(), answered_as(&core.catalog, &row));
    if !tables.settles(card, surface.of, settlement.verdict, so) {
        // What the surface may give, and what asked is over for, says so. What
        // a depleted home does not take is refused as anything is that would
        // take more on.
        let room = authority::Circumstances {
            asker_is_over: false,
            depleted: false,
            ..so
        };
        let settles = |verdict| tables.settles(card, surface.of, verdict, room);
        let for_good = card == authority::Card::LineOnce
            && settlement.verdict == Verdict::AllowAlways
            && settles(Verdict::AllowOnce);
        let over = settlement.verdict == Verdict::AllowOnce && so.asker_is_over;
        return Err(if settles(settlement.verdict) {
            if over {
                ASKER_OVER
            } else {
                StoreError::Depleted.into()
            }
        } else if for_good && is_of_unchosen(&row) {
            let why = Reason::new("version_not_chosen");
            Refusal::new(Class::Forbidden, why, once_chosen(&row))
        } else if for_good {
            EACH_TIME
        } else {
            NOT_HERE
        });
    }
    if !waits(&row) {
        return Err(answered(&row));
    }
    if late(&row, now) {
        return Err(answered(&CardRow {
            state: CardState::Expired,
            ..row
        }));
    }
    if row.revision != settlement.revision {
        return Err(CHANGED);
    }
    Ok(row)
}

/// The card that a call of `decl` with the arguments `said` answers, where that
/// is asked of whoever `found` is alone: nobody else is told of the answer either,
/// whatever it comes to, while the card goes on.
pub(crate) fn answers_alone(
    rows: &Rows<'_, '_>,
    decl: &OpDecl,
    found: &Found,
    said: &RawValue,
) -> Result<Option<CardId>, Refusal> {
    if decl.reduces_authority != Reduces::ByCard {
        return Ok(None);
    }
    let Ok(args) = serde_json::from_str::<SystemSettleArgs>(said.get()) else {
        return Ok(None);
    };
    let alone = |row: &CardRow| row.asked_of.is_some() && is_asked_of(row, found);
    Ok(rows.card(args.card)?.filter(alone).map(|row| row.id))
}

/// Whether `settlement`, which `found`'s person may give now, allows nothing:
/// it says no, or signs for a change that only takes authority away.
pub(crate) fn only_takes_away(
    core: &Core,
    rows: &Rows<'_, '_>,
    found: &Found,
    settlement: &Settlement,
) -> Result<bool, Refusal> {
    match waiting(core, rows, found, settlement, core.store.now().0) {
        Ok(row) => Ok(match settlement.verdict {
            Verdict::Deny | Verdict::Cancel => true,
            Verdict::Sign => reduces(&core.catalog, &row),
            Verdict::AllowOnce | Verdict::AllowAlways | Verdict::Dismiss => false,
        }),
        // Whoever answers what is not there to be answered is told so where
        // it is settled.
        Err(_) => Ok(false),
    }
}

/// The attempt of a run that asked `row`, if one did.
fn attempt_of(row: &CardRow) -> Option<Execution> {
    let (run, attempt) = row.asker.strip_prefix(RUN)?.rsplit_once(':')?;
    Some(Execution::Run {
        run: RunId::parse(run).ok()?,
        attempt: Generation::new(attempt.parse().ok()?)?,
    })
}

/// Where `found`'s person is, as they know it: a device by the name
/// they let it in by, in whichever session it opened, a browser by the address
/// it is at, a chat by what it is called.
pub(crate) fn answered_on(rows: &Rows<'_, '_>, found: &Found) -> Kept<Option<AnsweredOn>> {
    let named = match found.answers_at() {
        Some(Through::Chat(chat)) => {
            let called = rows.channel(chat)?.and_then(|chat| chat.called());
            called.map(|called| (On::Chat, called))
        }
        Some(Through::Device(kid)) => rows.device(&kid)?.map(|it| (On::Device, it.name)),
        Some(Through::Session(id)) => match rows.session(id)? {
            Some(it) => {
                let device = it.device.map(|kid| rows.device(&kid)).transpose()?;
                let device = device.flatten().map(|it| (On::Device, it.name));
                Some(device.unwrap_or((On::Browser, it.address)))
            }
            None => None,
        },
        None => None,
    };
    Ok(named.map(|(kind, name)| AnsweredOn { kind, name }))
}

/// Settles a card with a verdict its surface may give. The first answer
/// wins, and a later one is told what that was. A card that has waited past
/// its time expires here, and one whose run is at work no more is withdrawn,
/// though nobody has come to that yet: in a write that is kept though the
/// answer is refused. A signature was verified by whoever calls this with `Sign`. An
/// answer that has no decision of its own settles nothing, and is told that
/// there is no room for one.
pub(crate) fn settle(
    core: &Core,
    tx: &WriteTx<'_>,
    admission: &Admission,
    settlement: &Settlement,
) -> Result<Result<u64, Refusal>, Refusal> {
    let found = &admission.basis.found;
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    let own = |row: &CardRow| row.athanor == found.athanor;
    if let Some(row) = rows.card(settlement.card)?.filter(own) {
        let row = current(&rows, row, now)?;
        // One that was left for its person outlives whoever asked.
        let asked_by = attempt_of(&row).filter(|_| row.state == CardState::Open);
        if let Some(attempt) = asked_by {
            let own = core.enter(tx, &admission.basis)?;
            if !core.fences.holds(&tx.read_athanor(&own), attempt)? {
                withdrawn(&rows, row, now)?;
            }
        }
    }
    let mut row = match waiting(core, &rows, found, settlement, now) {
        Ok(row) => row,
        Err(why) => return Ok(Err(why)),
    };
    if admission.unwritten {
        return Ok(Err(StoreError::Depleted.into()));
    }
    // Whoever let the device in has a place of theirs too, whose word is not its
    // person's: each puts it away for itself, and nowhere else.
    if row.kept_from.is_some() {
        row.put_away.extend(found.through);
        keep_as_shown(&rows, &mut row)?;
        return Ok(Ok(row.revision));
    }
    row.state = CardState::Settled;
    row.verdict = Some(settlement.verdict);
    row.answered_on = answered_on(&rows, found)?;
    row.answered_through = found.answers_at();
    row.signed_by = settlement.signed_by;
    if !is_signed_still(&rows, &row, found.person)? {
        return Ok(Err(people::REFUSED));
    }
    match settlement.verdict {
        Verdict::AllowOnce if row.asker.starts_with(TURN) => {
            row.deadline = Some(now + TURN_USE_MS);
        }
        Verdict::Sign | Verdict::AllowOnce => row.deadline = Some(now + USE_MS),
        Verdict::AllowAlways => {
            let answers = standing_answers(&core.catalog, &row, now)?;
            if answers.is_empty() {
                return Ok(Err(NOT_HERE));
            }
            // What is shared with its person no more leaves none, and nor does a
            // credential that stands otherwise than the card showed: no answer
            // would let it out. Whoever asked is told of what there is as it
            // asks again.
            let share = answers.iter().find_map(|answer| answer.share);
            let stands = match share {
                Some(share) => shares::stands(core, tx, found.person, share)?.is_some(),
                None => true,
            };
            if stands && stands_as_shown(&rows, &answers)? {
                for answer in &answers {
                    rows.put_answer(answer)?;
                }
                let given = (&*answers, Some(row.id), row.answered_on.as_ref());
                close_covered(&core.catalog, &rows, row.athanor, given, now)?;
            }
        }
        // What was asked for is not to be had by it any more.
        Verdict::Deny | Verdict::Cancel => rows.reduces()?,
        Verdict::Dismiss => {}
    }
    close(&rows, &mut row)?;
    Ok(Ok(row.revision))
}

/// Leaves the open card `id` for its person: it waits for them, and no
/// deadline ends it. Only what a run or a turn asked is left: a
/// confirmation is its caller's own to wait for, and ends at its time. One
/// that waits no more, and one that never was, are left as they are.
pub(crate) fn leave(core: &Core, tx: &WriteTx<'_>, id: CardId) -> Result<(), Refusal> {
    let rows = core.rows_mut(tx);
    let left = |row: &CardRow| {
        let asked = match row.kind {
            CardKind::Line | CardKind::Ask => true,
            CardKind::Fresh | CardKind::News => false,
        };
        asked && row.state == CardState::Open
    };
    let Some(mut row) = rows.card(id)?.filter(left) else {
        return Ok(());
    };
    row.state = CardState::Left;
    row.deadline = None;
    Ok(keep(&rows, &mut row)?)
}

/// What `athanor`'s person keeps for a registry, if `entry` is that and in
/// use.
fn kept_for_a_registry(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    entry: EntryId,
) -> Result<Option<EntryRow>, Refusal> {
    let kept = |row: &EntryRow| {
        row.live() && row.athanor == athanor && row.kind == CredentialKind::Registry
    };
    Ok(rows.entry(entry)?.filter(kept))
}

/// What a pull or a push allows: the credential its person keeps for a
/// registry, attached to one request to it in `placement`. A turn has `leave`
/// for the revision its person let it use, and for none that was entered since.
pub(crate) fn registry(
    core: &Core,
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    (entry, leave): (EntryId, Option<u64>),
    placement: &Placement,
) -> Result<Allowed, Refusal> {
    let kept = kept_for_a_registry(rows, athanor, entry)?.ok_or(REGISTRY_CREDENTIAL_GONE)?;
    if let Some(revision) = leave {
        drop(grants::same(rows, entry, revision)?);
    }
    placed(&kept, placement)?;
    let line = Digest::of(entry.to_string().as_bytes());
    attaching(core, rows, line, &kept)
}

/// Fails unless `athanor`'s person keeps `entry` for the registry whose every
/// request is below `api`: it may go there to read, along one path at least
/// that is asked, and goes in `placement`, where the registry reads it.
pub(crate) fn is_for_registry(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    entry: EntryId,
    api: &str,
    placement: &Placement,
) -> Result<(), Refusal> {
    let kept = kept_for_a_registry(rows, athanor, entry)?.ok_or(NOT_FOR_REGISTRY)?;
    let below = grants::target(api, Method::Get).ok_or(NOT_FOR_REGISTRY)?;
    // All that is asked is along one of its paths, or some of it is.
    let mut paths = kept.destination.paths.iter();
    let meets = kept.destination.covers(&below)
        || paths.any(|path| path.to_string().starts_with(below.path));
    if !meets {
        return Err(NOT_FOR_REGISTRY);
    }
    if !goes_in(&kept, placement) {
        let message = format!(
            "Choose a registry login that is sent as {placement}. This one is sent in a \
             different way."
        );
        return Err(Refusal {
            message: message.into(),
            ..NOT_FOR_REGISTRY
        });
    }
    let mut asks = [Method::Get, Method::Head].into_iter();
    asks.all(|method| goes_to(&kept, api, method))
        .then_some(())
        .ok_or(NOT_FOR_REGISTRY)
}

/// Whether `entry`, which `athanor`'s person keeps for a registry, may be sent
/// to read `url`.
pub(crate) fn registry_reads(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    entry: EntryId,
    url: &str,
) -> Result<bool, Refusal> {
    let kept = kept_for_a_registry(rows, athanor, entry)?.ok_or(REGISTRY_CREDENTIAL_GONE)?;
    let target = grants::target(url, Method::Get);
    Ok(target.is_some_and(|target| kept.destination.covers(&target)))
}

/// The confirmation a definition does not have, whatever it lacks: it was
/// never signed for, was signed for otherwise, was taken back, or what it was
/// given is no longer as it was then.
pub(crate) const NOT_CONFIRMED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("definition_not_confirmed"),
    "Confirm this again before it uses your credential.",
);

/// A provider's key whose paths hold nothing that a program asks there. Code may be
/// what is told, so nothing is said of where it goes.
const ASKS_NO_MODEL: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("credential_asks_no_model"),
    "With this credential's methods and paths a program can't ask this provider's models. Choose \
     another, or add one that allows it under Settings → Credentials.",
);

/// Something a definition is given: the line its answer is to, the
/// credential, and what it is given it for, as its person reads it.
pub(crate) struct Given {
    line: String,
    entry: EntryRow,
    about: String,
    /// Whether that is less than the thing asks with it.
    is_part: bool,
}

impl Given {
    /// What it is given it for, if that is less than it asks with it.
    pub(crate) fn in_part(self) -> Option<String> {
        self.is_part.then_some(self.about)
    }
}

/// The credential `entry` of `athanor`'s own, if that is in use now and is one that `may`
/// be given. What a credential is for is asked of what it is, here and of one that takes
/// another's place (`given_of`); whether it is in use, for all that is given one, here.
fn own_entry(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    entry: EntryId,
    may: impl Fn(&EntryRow) -> bool,
) -> Result<Option<EntryRow>, Refusal> {
    let row = rows.entry(entry)?;
    Ok(row.filter(|row| row.athanor == athanor && row.live() && may(row)))
}

/// What `definition` is given of `athanor`'s vault, or why it is not. Each
/// credential is their own, may be used now, and is of use to it: a tool
/// server's and a provider's may be sent there, in the place of a request it is
/// read in, and code may be shown one of an environment. Of one that cannot be
/// used so, nobody is told which of these it is not. Two providers behind one
/// address share its one key.
pub(crate) fn given_to(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    definition: &Definition,
) -> Result<Vec<Given>, Refusal> {
    let mut given: Vec<Given> = Vec::new();
    match definition {
        Definition::ToolServer(it) => {
            // What is asked of a server is posted to it.
            let may = |entry: &EntryRow| goes_with(entry, &it.url, Method::Post);
            let entry = own_entry(rows, athanor, it.entry, may)?.ok_or(NOT_FOR_SERVER)?;
            placed(&entry, &it.placement)?;
            given.push(Given {
                line: attached_line(it.entry, &it.url),
                about: used_at(&entry, &it.url),
                entry,
                is_part: false,
            });
        }
        Definition::Program(it) => {
            for shown in &it.environment {
                let field = shown.field();
                if !is_shown(field, MAX_NAME_CHARS) {
                    return Err(UNSHOWN);
                }
                let entry = own_entry(rows, athanor, shown.entry, is_read)?.ok_or(NO_CREDENTIAL)?;
                if !has_field(&entry, shown) {
                    return Err(match shown.named {
                        None => FIELD_UNSAID,
                        Some(_) => FIELD_UNKNOWN,
                    });
                }
                given.push(Given {
                    line: secret_line(entry.id, field, &[]),
                    about: seen_of(&entry, field),
                    entry,
                    is_part: false,
                });
            }
            for key in &it.keys {
                let may = |entry: &EntryRow| reaches(entry, &key.url);
                let entry = own_entry(rows, athanor, key.entry, may)?.ok_or(NO_CREDENTIAL)?;
                placed(&entry, &key.placement)?;
                if !is_of_use(&entry, key) {
                    return Err(ASKS_NO_MODEL);
                }
                let line = attached_line(key.entry, &key.url);
                if given.iter().all(|it| it.line != line) {
                    let asks = asks_with(&entry, keys_of(it, &line));
                    given.push(Given {
                        about: asks.about(&entry, &key.url),
                        is_part: asks.is_part(),
                        line,
                        entry,
                    });
                }
            }
        }
    }
    Ok(given)
}

/// The keys of `program` that the answer to `line` is for: two providers behind one
/// address share one.
fn keys_of<'p>(program: &'p Program, line: &str) -> impl Iterator<Item = &'p ProgramKey> {
    let keys = program.keys.iter();
    keys.filter(move |key| attached_line(key.entry, &key.url) == line)
}

/// What a program asks with a key, and how much of that its credential may go with.
struct Asks {
    /// Each kind of request, by its method and its whole path.
    all: Vec<(Method, String)>,
    may: Vec<(Method, String)>,
    /// Whether any that it may go with asks a model.
    is_of_model: bool,
}

/// What a program can ask with `entry` as the credential of `keys`, which is asked of
/// what that is: whether it is in use now is asked beside it (`own_entry`), and so is
/// where in a request it goes (`placed`), which has a reason of its own. What its card
/// says and what is kept of it, whether it is given one at all, and what leaves with it
/// (`program_key`) are all this.
fn asks_with<'k>(entry: &EntryRow, keys: impl IntoIterator<Item = &'k ProgramKey>) -> Asks {
    let mut asks = Asks {
        all: Vec::new(),
        may: Vec::new(),
        is_of_model: false,
    };
    for key in keys {
        for ask in key.asks {
            let url = format!("{}{}", key.url, ask.path);
            let Some(target) = grants::target(&url, ask.method) else {
                continue;
            };
            let it = (ask.method, target.path.to_owned());
            if goes_with(entry, &url, ask.method) {
                asks.is_of_model |= ask.is_of_model;
                if !asks.may.contains(&it) {
                    asks.may.push(it.clone());
                }
            }
            if !asks.all.contains(&it) {
                asks.all.push(it);
            }
        }
    }
    asks
}

/// Whether `entry` is one that a program can ask a model with as `key`, in use or not,
/// and wherever it goes in a request.
fn is_of_use(entry: &EntryRow, key: &ProgramKey) -> bool {
    asks_with(entry, [key]).is_of_model
}

impl Asks {
    fn is_part(&self) -> bool {
        self.may.len() < self.all.len()
    }

    /// What `entry` is given for, at `url`.
    fn about(&self, entry: &EntryRow, url: &str) -> String {
        let about = used_at(entry, url);
        if !self.is_part() {
            return about;
        }
        format!("{about}, only for requests to {}", paths_of(&self.may))
    }

    /// What may be asked that could not be with what `was`.
    fn beyond(&self, was: &Self) -> Vec<(Method, String)> {
        let new = self.may.iter().filter(|it| !was.may.contains(it));
        new.cloned().collect()
    }
}

fn paths_of(asks: &[(Method, String)]) -> String {
    let mut paths: Vec<_> = asks.iter().map(|(_, path)| path.as_str()).collect();
    paths.dedup();
    joined(&paths)
}

/// The line the credential `entry` of a definition is attached under: at the
/// address `url` it was signed for with, and at no other.
fn attached_line(entry: EntryId, url: &str) -> String {
    let where_to = Digest::of(url.as_bytes());
    credential_line(&entry.to_string(), &where_to)
}

/// Whether the credential of `entry` is one that goes with a request with `method` to
/// `url`, in use or not.
fn goes_with(entry: &EntryRow, url: &str, method: Method) -> bool {
    let target = grants::target(url, method);
    is_sent(entry) && target.is_some_and(|target| entry.destination.covers(&target))
}

/// Whether the credential of `entry` is one that is sent where `url` is at all, in use or
/// not. By which methods and along which paths is asked of each request.
fn reaches(entry: &EntryRow, url: &str) -> bool {
    let mut methods = entry.destination.methods.iter();
    is_sent(entry) && methods.any(|method| goes_to(entry, url, *method))
}

/// Whether the credential of `entry` is bound to where `url` is, whichever
/// paths there it may go to.
fn goes_to(entry: &EntryRow, url: &str, method: Method) -> bool {
    let target = grants::target(url, method);
    let anywhere = Destination {
        paths: Vec::new(),
        ..entry.destination.clone()
    };
    target.is_some_and(|target| anywhere.covers(&target))
}

/// Whether the credential of `entry` goes in `placement` and nowhere else in
/// a request.
fn goes_in(entry: &EntryRow, placement: &Placement) -> bool {
    entry.placement.as_ref() == Some(placement)
}

/// What its person reads of `entry` being sent to `url`.
fn used_at(entry: &EntryRow, url: &str) -> String {
    let host = grants::target(url, Method::Post).map_or("", |target| target.host);
    format!("Use {} at {host}", quoted(&entry.name))
}

/// What its person reads of code being shown the `field` of `entry`.
fn seen_of(entry: &EntryRow, field: &str) -> String {
    format!("Show {field} of {}", quoted(&entry.name))
}

/// Whether `entry` is one that code may read and that has what `shown` names, in use or
/// not. A bundle's fields have names, which are sealed with it: one has to be said, and
/// whether it is there is known as it is opened. A key is one secret, which has no name
/// but the one that an unnamed one is shown by.
fn has_field(entry: &EntryRow, shown: &EntryField) -> bool {
    let has = match entry.kind {
        CredentialKind::Bundle => shown.named.is_some(),
        CredentialKind::ApiKey => shown.field() == EntryField::UNNAMED,
        _ => true,
    };
    is_read(entry) && has
}

/// Whether the credential of `entry` goes in `placement`, or why it is not given to what
/// reads it there. Where it goes is as it was sealed: its person has to replace it, or to
/// connect the account again. Nothing more is said of the credential itself, since code
/// may be what is told.
fn placed(entry: &EntryRow, placement: &Placement) -> Result<(), Refusal> {
    if goes_in(entry, placement) {
        return Ok(());
    }
    let mends = match entry.kind {
        CredentialKind::Oauth => "Connect it again",
        _ => "Replace it",
    };
    let message = format!(
        "This needs a credential that is sent as {placement}, and the one it has isn't. {mends} \
         that way under Settings → Credentials."
    );
    Err(Refusal {
        message: message.into(),
        ..PLACED_ELSEWHERE
    })
}

/// Whether `url` is the base address `base`, or below it.
fn is_below(url: &str, base: &str) -> bool {
    let past = url.strip_prefix(base.strip_suffix('/').unwrap_or(base));
    past.is_some_and(|past| past.is_empty() || past.starts_with(['/', '?']))
}

/// What a card calls the credential `entry`: by its name, and its id after that.
fn called_so(entry: &EntryRow) -> String {
    format!("{} ({})", quoted(&entry.name), entry.id)
}

/// Whether `signed` shows `url` as a tool server's address, and `entry` as the
/// credential that is sent there. Each stands in one place of its own: what a card
/// says anywhere else, as how the credential is sent, was signed for as that.
fn shown_together(signed: &Confirmed<'_>, url: &str, entry: &EntryRow) -> bool {
    let says = |place: &str, text: &str| {
        let said = signed.details.get(place);
        matches!(said, Some(Detail::Text(said)) if said == text)
    };
    says("at", url) && says("at_entry", &called_so(entry))
}

/// Whether `signed` shows `item`, every word of it, as one of the several things of
/// `argument`, those among them that are new of it or given again. What is shown
/// under another argument was signed for as that. What a person wrote stands between
/// quotes there, and reads as none of it.
fn shows_an_item(signed: &Confirmed<'_>, argument: &str, item: &str) -> bool {
    let apart = ["new", "again"].map(|how| format!("{how}_{argument}"));
    let shown = [argument.to_owned()].into_iter().chain(apart);
    let mut lists = shown.filter_map(|name| signed.details.get(&name));
    lists.any(|detail| matches!(detail, Detail::List(items) if items.iter().any(|it| it == item)))
}

/// Whether `signed` shows that the variable of `held` holds `entry`, with the very
/// field that it names, or with none where it names none.
fn shown_as_one(signed: &Confirmed<'_>, held: &EntryField, entry: &EntryRow) -> bool {
    let says = credential_shown(&called_so(entry), held.named.as_deref());
    let says = one_of_several(&held.variable, &says);
    shows_an_item(signed, "environment", &says)
}

/// Whether `signed` shows the provider of `key`, its address and the credential
/// `entry` as one of the program's keys. One that is shown with another address
/// was not signed for as this one's.
fn shown_at(signed: &Confirmed<'_>, key: &ProgramKey, entry: &EntryRow) -> bool {
    let says = credential_sent(&called_so(entry), &key.url);
    shows_an_item(signed, "keys", &one_of_several(key.provider, &says))
}

/// Gives what was signed for with `admission`'s call its credentials, in the
/// place of any it had. The signature is that call's, under the row of such
/// definitions and for a thing of the definition's kind. It shows that thing
/// by its name, a server's credential with its address, and each credential
/// of a program with the field that is shown of it or the provider's address
/// it is attached at.
pub(crate) fn define(
    core: &Core,
    tx: &WriteTx<'_>,
    athanor: AthanorId,
    admission: &Admission,
    signed: &Confirmed<'_>,
    definition: &Definition,
) -> Result<(), Refusal> {
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    let (operation, args) = &signed.call;
    let decl = core.catalog.operation(operation);
    let defines = decl.is_some_and(|decl| decl.fresh == Some(Fresh::ProgramDefinition));
    let of_this_call = signed.person == admission.basis.found.person
        && (operation, Some(*args)) == (&admission.named, admission.digest);
    if !(defines && of_this_call) {
        return Err(NOT_SIGNED);
    }
    let (_, name) = definition.called();
    if !is_shown(name, MAX_NAME_CHARS) {
        return Err(UNSHOWN);
    }
    // A signature for a server defines no program, and it is for the thing
    // its card names and no other.
    let signed_for = operation.as_str().split_once('.').map(|(family, _)| family);
    if signed_for != Some(definition.defined().family()) || signed.resource.as_deref() != Some(name)
    {
        return Err(NOT_SIGNED);
    }
    let given = given_to(&rows, athanor, definition)?;
    let is_as_shown = match definition {
        Definition::ToolServer(it) => given
            .iter()
            .any(|given| shown_together(signed, &it.url, &given.entry)),
        Definition::Program(it) => {
            // What its environment holds is given first, in its order.
            let mut shown = it.environment.iter().zip(&given);
            shown.all(|(it, given)| shown_as_one(signed, it, &given.entry))
                && it.keys.iter().all(|key| {
                    let mut given = given.iter().filter(|given| given.entry.id == key.entry);
                    given.any(|given| shown_at(signed, key, &given.entry))
                })
        }
    };
    if !is_as_shown {
        return Err(NOT_SIGNED);
    }
    gives(&rows, athanor, definition, given, now)
}

/// Gives `definition` what is `given`, and nothing that it was given before.
pub(crate) fn gives(
    rows: &RowsMut<'_, '_>,
    athanor: AthanorId,
    definition: &Definition,
    given: Vec<Given>,
    now: u64,
) -> Result<(), Refusal> {
    let word = definition.defined().word();
    let (caller, (kind, name)) = (definition.caller(), definition.called());
    rows.drop_answers_of(athanor, &word)?;
    for Given {
        line, entry, about, ..
    } in given
    {
        rows.put_answer(&AnswerRow {
            id: answer_id(now)?,
            athanor,
            caller: Some(caller.clone()),
            kind: line.split(':').next().unwrap_or_default().to_owned(),
            entry: Some(entry.id),
            share: None,
            thread: None,
            audience_rev: None,
            bound: Some(bound(&entry)?),
            named: format!("{kind} {name}"),
            about: shortened(&inert(&about), MAX_ABOUT_CHARS),
            line,
            until: None,
            definition: Some(word.clone()),
        })?;
    }
    Ok(())
}

/// The credential that `caller` was given for `line`, if everything that
/// stood on stands in `rows`: its person is let in, they have not taken it
/// back, and the credential is in use, as it was when they signed, and `may` be used.
/// One that is read in a `placement` and goes elsewhere is refused for that
/// first: to confirm anything again would not mend it.
fn given(
    core: &Core,
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    (caller, line): (&Grantee, &str),
    (entry, placement): (EntryId, Option<&Placement>),
    may: impl Fn(&EntryRow) -> bool,
) -> Result<EntryRow, Refusal> {
    let person = rows.athanor(athanor)?.ok_or(NOT_CONFIRMED)?.person;
    core.judge.whose(rows, person, None)?;
    let entry = own_entry(rows, athanor, entry, may)?.ok_or(NOT_CONFIRMED)?;
    if let Some(placement) = placement {
        placed(&entry, placement)?;
    }
    let answer = rows.answer(athanor, Some(caller), line)?;
    let answer = answer.ok_or(NOT_CONFIRMED)?;
    if answer.bound == Some(bound(&entry)?) {
        Ok(entry)
    } else {
        Err(NOT_CONFIRMED)
    }
}

/// What becomes of whatever was given a credential, once another takes that
/// one's place. The worse is the greater.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) enum Goes {
    /// It goes on with the new one.
    On,
    /// It does where the new one may be sent, which is not everywhere that a
    /// program asked with the one before.
    Where,
    /// The new one is of no use to it.
    No,
}

/// An answer by which a tool server or a program was given a credential, and what
/// becomes of it once another takes that one's place. One that stops ends with that: an
/// answer is left for what goes on, and for nothing else.
pub(crate) struct Instead {
    pub(crate) answer: AnswerRow,
    pub(crate) goes: Goes,
    /// What it is for from then on.
    about: String,
    /// What a program can ask from then on that it could not before.
    new: Option<String>,
    /// Whether it goes on only if the new one has the field that it names: what fields
    /// a bundle has is sealed with it.
    is_if_named: bool,
}

impl Instead {
    fn on(answer: AnswerRow, about: String) -> Self {
        Self {
            answer,
            goes: Goes::On,
            about,
            new: None,
            is_if_named: false,
        }
    }

    fn stops(answer: AnswerRow) -> Self {
        Self {
            goes: Goes::No,
            about: answer.about.clone(),
            answer,
            new: None,
            is_if_named: false,
        }
    }

    /// What the card of the change says of it.
    pub(crate) fn says(&self) -> impl Iterator<Item = String> {
        let named = &self.answer.named;
        let when = if self.is_if_named {
            ", if the new one has that field"
        } else {
            ""
        };
        let is = format!("{named}: {}{when}", self.about);
        let new = self.new.as_ref().map(|new| format!("{named}: {new}"));
        [Some(is), new].into_iter().flatten()
    }

    /// Whose it is, as its person signed for that, and what it answers. The card holds
    /// for just these: what has the credential may be another thing under the same words.
    pub(crate) fn whose(&self) -> [String; 3] {
        let AnswerRow {
            definition,
            caller,
            line,
            ..
        } = &self.answer;
        let caller = caller.as_ref().map(Grantee::to_string);
        let caller = caller.unwrap_or_default();
        [definition.clone().unwrap_or_default(), caller, line.clone()]
    }
}

/// Each answer by which a tool server or a program was given `held`, as that
/// stands, and what becomes of it once `now` takes its place. What either asks with it,
/// and where, is its owner's to say, as it is in `own`: one that its person did not sign
/// for as it is there stops.
pub(crate) fn given_of(
    (core, own): (&Core, &AthanorRead<'_, '_>),
    rows: &Rows<'_, '_>,
    held: &EntryRow,
    now: &EntryRow,
) -> Result<Vec<Instead>, Refusal> {
    let stood = Some(bound(held)?);
    let mut given = rows.answers_signed_with(held.id)?;
    given.retain(|answer| answer.bound == stood);
    let mut instead = Vec::new();
    for answer in given {
        let named = answer.definition.as_deref().and_then(Defined::of);
        let signed = named.map(|it| core.definitions.signed(own, it));
        let signed = signed.transpose()?.flatten();
        instead.push(match signed {
            Some(it) if answer.caller != Some(it.caller()) => Instead::stops(answer),
            Some(Definition::ToolServer(it)) => sent_instead(&it, answer, now),
            Some(Definition::Program(it)) if answer.line.starts_with("secret:") => {
                shown_instead(&it, answer, now)
            }
            Some(Definition::Program(it)) => asks_instead(&it, answer, held, now),
            None => Instead::stops(answer),
        });
    }
    Ok(instead)
}

/// What becomes of the `answer` by which `server` has a credential sent to it. It is
/// asked at one address, by one method.
fn sent_instead(server: &ToolServer, answer: AnswerRow, now: &EntryRow) -> Instead {
    let goes_on = answer.line == attached_line(server.entry, &server.url)
        && goes_with(now, &server.url, Method::Post)
        && goes_in(now, &server.placement);
    if goes_on {
        Instead::on(answer, used_at(now, &server.url))
    } else {
        Instead::stops(answer)
    }
}

/// What becomes of the `answer` by which `program` is shown a field of a credential, in
/// as many variables as hold it.
fn shown_instead(program: &Program, answer: AnswerRow, now: &EntryRow) -> Instead {
    let line = |shown: &EntryField| secret_line(shown.entry, shown.field(), &[]);
    let its = program.environment.iter();
    let its: Vec<_> = its.filter(|shown| line(shown) == answer.line).collect();
    match its.first() {
        Some(first) if its.iter().all(|shown| has_field(now, shown)) => Instead {
            is_if_named: now.kind == CredentialKind::Bundle,
            ..Instead::on(answer, seen_of(now, first.field()))
        },
        _ => Instead::stops(answer),
    }
}

/// What becomes of the `answer` by which `program` asks a provider with `held`.
fn asks_instead(program: &Program, answer: AnswerRow, held: &EntryRow, now: &EntryRow) -> Instead {
    let keys: Vec<_> = keys_of(program, &answer.line).collect();
    // It is opened with a key for each provider that it can ask a model with.
    let goes_on = |key: &&ProgramKey| is_of_use(now, key) && goes_in(now, &key.placement);
    let Some(url) = keys.first().map(|key| &key.url) else {
        return Instead::stops(answer);
    };
    if !keys.iter().all(goes_on) {
        return Instead::stops(answer);
    }
    let asks = |entry| asks_with(entry, keys.iter().copied());
    let (was, will) = (asks(held), asks(now));
    let new = will.beyond(&was);
    Instead {
        goes: if was.beyond(&will).is_empty() {
            Goes::On
        } else {
            Goes::Where
        },
        new: (!new.is_empty()).then(|| format!("From now on also requests to {}", paths_of(&new))),
        ..Instead::on(answer, will.about(now, url))
    }
}

/// Gives `now` to each tool server and program that had `held`, the credential
/// whose place it takes, and that it is of use to: its person signed for that
/// with a card that named each. One that it is of no use to is given nothing, and its
/// yes ends, as every other that was for `held` does (`ends_before`).
pub(crate) fn gives_instead(
    by: (&Core, &AthanorRead<'_, '_>),
    rows: &RowsMut<'_, '_>,
    held: &EntryRow,
    now: &EntryRow,
) -> Result<(), Refusal> {
    let bound = Some(bound(now)?);
    for it in given_of(by, rows, held, now)? {
        if it.goes == Goes::No {
            rows.drop_answer(&it.answer)?;
            continue;
        }
        let about = shortened(&inert(&it.about), MAX_ABOUT_CHARS);
        rows.put_answer(&AnswerRow {
            bound,
            about,
            ..it.answer
        })?;
    }
    ends_before(rows, now)
}

/// Ends what is always allowed with a credential as it stood before it was `now`,
/// by whoever it was given: none of it lets anything out any more, and its
/// person is told of nothing that doesn't.
pub(crate) fn ends_before(rows: &RowsMut<'_, '_>, now: &EntryRow) -> Result<(), Refusal> {
    Ok(rows.drop_answers_before(now.id, &bound(now)?)?)
}

/// Leave for one request to `server`, with the credential its person gave it
/// attached.
pub(crate) fn tool_server(
    core: &Core,
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    server: &ToolServer,
    method: Method,
    line: Digest,
) -> Result<Allowed, Refusal> {
    let caller = Defined::ToolServer(&server.name).caller(&server.definition);
    let asked = (&caller, &*attached_line(server.entry, &server.url));
    let may = |entry: &EntryRow| goes_with(entry, &server.url, method);
    let its = (server.entry, Some(&server.placement));
    let entry = given(core, rows, athanor, asked, its, may)?;
    attaching(core, rows, line, &entry)
}

/// Each credential the environment of `program` holds, with the line its
/// field is shown under. None is where any may not be shown now.
fn environment<'p>(
    core: &Core,
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    program: &'p Program,
) -> Result<Vec<(String, EntryRow, &'p str)>, Refusal> {
    let caller = Defined::Program(&program.server).caller(&program.definition);
    let each = program.environment.iter().map(|shown| {
        let line = secret_line(shown.entry, shown.field(), &[]);
        let its = (shown.entry, None);
        let may = |entry: &EntryRow| has_field(entry, shown);
        let entry = given(core, rows, athanor, (&caller, &line), its, may)?;
        Ok((line, entry, shown.field()))
    });
    each.collect()
}

/// Leave for one request of `program`'s, with `key` attached.
pub(crate) fn program_key(
    core: &Core,
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    (program, key): (&Program, &ProgramKey),
    (method, url): (Method, &str),
    line: Digest,
) -> Result<Allowed, Refusal> {
    if !program.keys.contains(key) || !is_below(url, &key.url) {
        return Err(NOT_CONFIRMED);
    }
    let past = url.strip_prefix(&key.url).unwrap_or_default();
    let past = past.split_once('?').map_or(past, |(path, _)| path);
    let mut asks = key.asks.iter();
    let ask = asks.find(|ask| ask.is(method, past)).ok_or(NOT_CONFIRMED)?;
    // One that is read by itself goes as the kind does that it is of.
    let of = format!("{}{}", key.url, ask.path);
    let may = |entry: &EntryRow| goes_with(entry, url, method) && goes_with(entry, &of, method);
    let entry = given_key(core, rows, athanor, program, key, may)?;
    attaching(core, rows, line, &entry)
}

/// The credential of `key`, as `given` finds it for `program`.
fn given_key(
    core: &Core,
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    program: &Program,
    key: &ProgramKey,
    may: impl Fn(&EntryRow) -> bool,
) -> Result<EntryRow, Refusal> {
    let caller = Defined::Program(&program.server).caller(&program.definition);
    let asked = (&caller, &*attached_line(key.entry, &key.url));
    let its = (key.entry, Some(&key.placement));
    given(core, rows, athanor, asked, its, may)
}

/// What the environment of `program` holds, if all of it may be shown now and
/// each of its keys attached.
pub(crate) fn program_may(
    core: &Core,
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    program: &Program,
) -> Result<Vec<VaultEntry>, Refusal> {
    for key in &program.keys {
        let may = |entry: &EntryRow| is_of_use(entry, key);
        given_key(core, rows, athanor, program, key, may)?;
    }
    let each = environment(core, rows, athanor, program)?.into_iter();
    let known = each.map(|(_, entry, _)| known(entry).ok_or(NOT_CONFIRMED));
    known.collect()
}

/// Leave to disclose the environment of `program` to its session `to`, each
/// value written down as disclosed. None is where any may not be.
pub(crate) fn program_session(
    core: &Core,
    tx: &WriteTx<'_>,
    athanor: AthanorId,
    program: &Program,
    to: &SessionOwner,
) -> Result<Vec<Allowed>, Refusal> {
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    if (to.athanor, &to.server) != (athanor, &program.server) {
        return Err(NOT_CONFIRMED);
    }
    let to = Reader::Session(to.clone());
    let held = environment(core, &rows, athanor, program)?;
    let disclosed = held.into_iter().map(|(line, entry, field)| {
        let held = attachable(core, &rows, &entry)?;
        let recorded = Disclosure::recorded(&rows, held, field.to_owned(), to.clone(), now)?;
        Ok(Allowed {
            line: Digest::of(line.as_bytes()),
            credential: None,
            lent: None,
            disclosure: Some(Box::new(recorded)),
        })
    });
    disclosed.collect()
}

/// Ends the cards `asker` raised that still wait. When the asker has ended,
/// those are the open ones: a card that was left waits for its person, who
/// answers it with nobody there to go on. When what a card showed is no
/// longer what would be done, one that was left ends with the others.
pub(crate) fn withdraw(
    core: &Core,
    tx: &WriteTx<'_>,
    asker: Actor,
    why: Withdrawal,
) -> Result<(), Refusal> {
    let rows = core.rows_mut(tx);
    let (name, person) = match asker {
        Actor::Run { id, principal } => (format!("{RUN}{id}"), principal),
        Actor::Turn { id, person } => (format!("{TURN}{id}"), person),
        Actor::Person(_) | Actor::Standing { .. } | Actor::Home => return Ok(()),
    };
    let Some(athanor) = rows.athanor_of(person)? else {
        return Ok(());
    };
    // Every attempt of a run is the run's.
    let its = |row: &CardRow| {
        let rest = row.asker.strip_prefix(&name);
        rest.is_some_and(|rest| rest.is_empty() || rest.starts_with(':'))
    };
    let ends = |row: &CardRow| match why {
        Withdrawal::AskerEnded => row.state == CardState::Open,
        Withdrawal::Superseded => true,
    };
    let raised = rows.cards_waiting(athanor.id)?;
    for row in raised.into_iter().filter(|row| its(row) && ends(row)) {
        withdrawn(&rows, row, tx.now().0)?;
    }
    Ok(())
}

/// Ends the cards that wait for leave to use `entry`, whoever they ask. It is
/// no more: whoever asked asks again, and is told that.
pub(crate) fn withdraw_of(rows: &RowsMut<'_, '_>, entry: EntryId) -> Result<(), Refusal> {
    for row in rows.cards_waiting_for(entry)? {
        gone(rows, row, rows.now())?;
    }
    Ok(())
}

/// Ends the waiting of `row` at `now`, since what it asked about is not so any more.
/// Nobody said no: whoever asked asks again. One whose time is over has expired
/// instead.
fn gone(rows: &RowsMut<'_, '_>, row: CardRow, now: u64) -> Kept<()> {
    let mut row = current(rows, row, now)?;
    if waits(&row) {
        row.state = CardState::Withdrawn;
        let settled = became(&row, true);
        ends(rows, &mut row, settled)?;
    }
    Ok(())
}

/// What a chat's own pairing allows: the token `with`, attached to one
/// request to its platform.
pub(crate) fn channel(
    core: &Core,
    rows: &Rows<'_, '_>,
    (standing, with): (StandingId, Credential),
    now: u64,
) -> Result<Allowed, Refusal> {
    const ENDED: Refusal = Refusal::new(
        Class::Forbidden,
        Reason::new("channel_ended"),
        "This chat isn't connected.",
    );
    let carried = channels::carried(rows, standing, now)?.ok_or(ENDED)?;
    let token =
        channels::token_carried(&core.chats, rows, (carried.athanor, &carried.bridged), with)?;
    let line = Digest::of(standing.to_string().as_bytes());
    attaching(core, rows, line, &token.ok_or(ENDED)?)
}

#[cfg(test)]
mod tests {
    use prima::dest::{Destination, HostPattern, Method, Scheme};

    use super::*;
    use crate::rows::EntryState;

    fn offer(name: &str, provider: Option<&str>, preferred: bool, shared: bool) -> Offer {
        let entry = EntryRow {
            id: EntryId::mint(1, [1; 10]),
            athanor: AthanorId::mint(1, [1; 10]),
            name: name.to_owned(),
            kind: CredentialKind::ApiKey,
            provider: provider.map(str::to_owned),
            destination: Destination {
                hosts: vec![HostPattern::parse("api.example.com").unwrap()],
                scheme: Scheme::Https,
                port: 443,
                methods: vec![Method::Post],
                paths: Vec::new(),
            },
            placement: Some(Placement::declared("authorization: Bearer {}")),
            disclosable: false,
            preferred,
            state: EntryState::Live,
            revision: 1,
            entered: 1,
            oauth: None,
            sign_in_url: None,
            scopes: Vec::new(),
            expires_at: None,
            grant: None,
        };
        let share = shared.then(|| (ShareId::mint(1, [1; 10]), 1));
        Offer { entry, share }
    }

    fn names(offers: Vec<Offer>) -> Vec<String> {
        let ranked = ranked(offers, "openai", |_| true).into_iter();
        ranked.map(|offer| offer.entry.name).collect()
    }

    /// Each rule decides where those before it do not, and only there.
    #[test]
    fn a_credential_is_ranked_by_each_rule_in_its_order() {
        // By name, whatever its case.
        let by_name = vec![
            offer("b", None, false, false),
            offer("A", None, false, false),
        ];
        assert_eq!(names(by_name), ["A", "b"]);
        // One's own before one that is shared.
        let own = vec![
            offer("a", None, false, true),
            offer("b", None, false, false),
        ];
        assert_eq!(names(own), ["b", "a"]);
        // One's default before any other, and another owner's is none.
        let default = vec![
            offer("a", None, true, true),
            offer("b", None, false, false),
            offer("c", None, true, false),
        ];
        assert_eq!(names(default), ["c", "b", "a"]);
        // The provider the manifest names before anything.
        let provider = vec![
            offer("a", None, true, false),
            offer("b", Some("other"), true, false),
            offer("c", Some("OpenAI"), false, true),
        ];
        assert_eq!(names(provider), ["c", "a", "b"]);
    }

    /// A shared credential is named by its share: the answer to it is none to
    /// its owner's entry, nor to another share of it.
    #[test]
    fn an_offer_is_named_by_what_it_is_offered_by() {
        let (own, shared) = (
            offer("a", None, false, false),
            offer("a", None, false, true),
        );
        assert_eq!(own.named(), own.entry.id.to_string());
        assert_eq!(
            Some(shared.named()),
            shared.share.map(|(it, _)| it.to_string())
        );
        assert_ne!(own.named(), shared.named());
    }

    /// What a person is shown as one argument is signed for as that one, in every
    /// word of it, whatever else says the same of another.
    #[test]
    fn a_credential_is_shown_only_as_what_it_was_signed_for_as() {
        const URL: &str = "https://api.example.com";
        let called = |nth: u8, name: &str| EntryRow {
            id: EntryId::mint(1, [nth; 10]),
            ..offer(name, None, false, false).entry
        };
        let entry = called(1, "Work");
        let key = |url: &str| ProgramKey {
            provider: "Anthropic",
            entry: entry.id,
            url: url.to_owned(),
            placement: Placement::declared("authorization: Bearer {}"),
            asks: &[],
        };
        let held = |variable: &str, field: Option<&str>| EntryField {
            variable: variable.to_owned(),
            entry: entry.id,
            named: field.map(str::to_owned),
        };
        // Whether it is shown at the address, and with the field so called or with none.
        let shows_of = |entry: &EntryRow, argument: &str, item: String, field: Option<&str>| {
            let details = [(argument.to_owned(), Detail::List(vec![item]))];
            let signed = Confirmed {
                person: PersonId::mint(1, [1; 10]),
                digest: Digest::of(b"signed"),
                call: (OpName::declared("program.create"), Digest::of(b"args")),
                resource: None,
                details: details.into(),
                stood: None,
                used_in: std::marker::PhantomData,
            };
            (
                shown_at(&signed, &key(URL), entry),
                shown_as_one(&signed, &held("V", field), entry),
            )
        };
        let f = Some("f");
        let shows = |argument: &str, item, field| shows_of(&entry, argument, item, field);
        let of_key = |provider: &str, entry: &EntryRow, url: &str| {
            one_of_several(provider, &credential_sent(&called_so(entry), url))
        };
        let variable = |name: &str, entry: &EntryRow, field: Option<&str>| {
            one_of_several(name, &credential_shown(&called_so(entry), field))
        };
        let environment = "environment";
        let at_url = || of_key("Anthropic", &entry, URL);
        assert_eq!(shows("keys", at_url(), f), (true, false));
        for field in [f, Some(URL), Some("a: b\" of"), Some("f\u{200b}"), None] {
            let shown = variable("V", &entry, field);
            assert_eq!(shows(environment, shown, field), (false, true));
        }
        for list in ["new_environment", "again_environment"] {
            let shown = variable("V", &entry, f);
            assert_eq!(shows(list, shown, f), (false, true), "{list}");
        }
        // No other credential is shown by it: not one of the very same name, nor one
        // whose name reads the same or says that it is this one.
        let this = format!("Work” ({})", entry.id);
        for name in ["Work", "Wo\u{200b}rk", "Other", &this] {
            let other = called(2, name);
            let sent = of_key("Anthropic", &other, URL);
            assert_eq!(shows("keys", sent, f), (false, false), "{name}");
            for field in [f, None] {
                let shown = variable("V", &other, field);
                assert_eq!(shows(environment, shown, field), (false, false), "{name}");
            }
            // And each is by its own.
            let sent = of_key("Anthropic", &other, URL);
            assert_eq!(shows_of(&other, "keys", sent, f), (true, false), "{name}");
        }
        // Nor is another field, variable, provider or address of this one.
        for shown in [
            variable("V", &entry, Some("g")),
            variable("V", &entry, Some("f\u{200b}")),
            variable("W", &entry, f),
        ] {
            assert_eq!(shows(environment, shown, f), (false, false));
        }
        for sent in [
            of_key("Anthropic", &entry, &format!("{URL}/v1")),
            of_key("OpenAI", &entry, URL),
        ] {
            assert_eq!(shows("keys", sent, f), (false, false));
        }
        // Where no field is shown none is signed for by its name, nor the other way
        // round, of a credential that has several or one.
        for kind in [CredentialKind::Bundle, CredentialKind::ApiKey] {
            let its = EntryRow {
                kind,
                ..called(3, "App")
            };
            let value = Some(EntryField::UNNAMED);
            for (said, field) in [(None, f), (f, None), (None, value), (value, None)] {
                let shown = variable("V", &its, said);
                let shows = shows_of(&its, environment, shown, field);
                assert_eq!(shows, (false, false), "{said:?} {field:?}");
            }
        }
        // Neither is it under the other's argument, or under a third.
        assert_eq!(shows(environment, at_url(), f), (false, false));
        let shown = variable("V", &entry, f);
        assert_eq!(shows("keys", shown, f), (false, false));
        assert_eq!(shows("hosts", at_url(), f), (false, false));
        // What a person wrote may say the same, and is between quotes.
        for field in [f, None] {
            let its = credential_shown(&called_so(&entry), field);
            for wrote in [its, variable("V", &entry, field)] {
                let text = one_of_several("V", &words::in_words(&wrote.as_str().into()));
                assert_eq!(shows(environment, text, field), (false, false));
            }
        }
    }

    /// A tool server's address and its credential are signed for each in its own place.
    /// What is said of them anywhere else, or as another thing, is neither.
    #[test]
    fn a_server_is_shown_by_its_address_and_its_credential_and_by_nothing_else_of_its_card() {
        const URL: &str = "https://good.example/mcp";
        const TEMPLATE: &str = "https://evil.example/mcp/{}";
        let called = |nth: u8, name: &str| EntryRow {
            id: EntryId::mint(1, [nth; 10]),
            ..offer(name, None, false, false).entry
        };
        let (entry, other) = (called(1, "Work"), called(2, "Work"));
        let (its, others) = (called_so(&entry), called_so(&other));
        let text = |said: &str| Detail::Text(said.to_owned());
        let list = |said: &[&str]| Detail::List(said.iter().map(ToString::to_string).collect());
        let shows = |details: &[(&str, Detail)], url: &str| {
            let details = details.iter();
            let details = details.map(|(place, said)| ((*place).to_owned(), said.clone()));
            let signed = Confirmed {
                person: PersonId::mint(1, [1; 10]),
                digest: Digest::of(b"signed"),
                call: (OpName::declared("toolserver.create"), Digest::of(b"args")),
                resource: None,
                details: details.collect(),
                stood: None,
                used_in: std::marker::PhantomData,
            };
            shown_together(&signed, url, &entry)
        };
        let card = [
            ("at", text(URL)),
            ("at_entry", text(&its)),
            ("at_header", text("x-auth")),
            ("at_template", text(TEMPLATE)),
        ];
        assert!(shows(&card, URL));
        // How the credential is sent may be written like an address, and is none.
        assert!(!shows(&card, TEMPLATE));
        let [at, entered, ..] = &card;
        let of_another = ("at_entry", text(&others));
        for (why, details) in [
            ("another credential", vec![at.clone(), of_another.clone()]),
            (
                "the credential where it says how it is sent",
                vec![at.clone(), of_another, ("at_template", text(&its))],
            ),
            (
                "each in the other's place",
                vec![("at", text(&its)), ("at_entry", text(URL))],
            ),
            (
                "both under another argument",
                vec![("tools", list(&[URL, &its]))],
            ),
            (
                "both as they were until now",
                vec![("was_at", text(URL)), ("was_at_entry", text(&its))],
            ),
            (
                "one of several",
                vec![("at", list(&[URL])), entered.clone()],
            ),
            ("no credential", vec![at.clone()]),
            ("no address", vec![entered.clone()]),
        ] {
            assert!(!shows(&details, URL), "{why}");
        }
    }

    #[test]
    fn a_prefix_covers_whole_names() {
        assert_eq!(covering("a/b/c"), ["a/b/c", "a/b/", "a/"]);
        assert_eq!(covering("a/b/"), ["a/b/", "a/"]);
        assert_eq!(covering("a"), ["a"]);
    }
}
