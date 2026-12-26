// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The cards as rows: how one is raised, what it shows, who may answer it
//! with what, and what becomes of it.

use arca::{
    Consumer, ConsumerSpec, Delivered, Head, OutboxRecord, Reaction, RecordKind, ReserveState,
    StoreError, WriteTx,
};
use prima::chat::Platform;
use prima::confirm::{Detail, Preview, Record, Reference};
use prima::dest::Target;
use prima::digest::Digest;
use prima::identity::grammar::{Address, Home};
use prima::identity::sign_in::{LIFETIME_MS, Purpose, Request, fragment};
use prima::json;
use prima::op::Reduces;
use prima::teller::{Binding, CredentialKind};
use prima::{
    Actor, AthanorId, CardId, Catalog, Class, EntryId, GateRejection, OpDecl, OpName, Reason,
    Refusal, Revision, SessionId, Stage, StandingId,
};
use serde::{Deserialize, Serialize};

use crate::Core;
use crate::authority;
use crate::cards::{
    Allowed, Arguments, Attachable, Checked, Confirmed, Fact, Line, LineKind, Withdrawal, preview,
    unshowable,
};
use crate::entropy;
use crate::gate::{Admission, Found};
use crate::live::whose;
use crate::ops::system::{self, Verdict};
use crate::people::RETURN_PATH;
use crate::rows::{
    AnswerRow, CardEvent, CardKind, CardRow, CardState, EntryRow, Kept, StandingState,
};
use crate::standings;
use crate::tables::{Rows, RowsMut, SanctumTables};

/// Rises with every change to any card: whoever shows cards looks again.
pub(crate) const CARDS: Head = Head::new("sanctum.card.raised");

/// Owed whenever a card stops waiting: it was settled, it expired or it was
/// withdrawn. Whoever asked reads the card again and goes on, or ends.
pub const CARD_SETTLED: RecordKind = RecordKind::new("sanctum.card.settled");

/// What a `CARD_SETTLED` record says.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct CardSettled {
    pub card: CardId,
    /// Whether its person said yes. One that was denied, was cancelled,
    /// expired or was withdrawn allows nothing.
    pub allowed: bool,
}

/// What is owed a frame whose request its person answered: the call the
/// card holds, made once. No card of this home holds one, since no frame
/// asks its person for anything yet, so every record is passed.
pub(crate) struct FrameCalls;

impl Consumer for FrameCalls {
    type Domain = SanctumTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "sanctum.frame_call",
        subscribes: &[CARD_SETTLED],
        cursors: "sanctum_cursors",
        parked: "sanctum_parked",
    };

    fn react<'x>(&self, _tx: &WriteTx<'x>, _record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        Ok(Reaction::Done)
    }
}

/// How long a confirmation waits for its signature.
const SIGN_MS: u64 = LIFETIME_MS;
/// How long a signature waits for the change it was given for.
const USE_MS: u64 = 120_000;

/// The most characters of what a surface is handed to have signed.
const MAX_SIGNING_CHARS: usize = 16_384;
pub(crate) const MAX_FACTS: usize = 32;
const MAX_LABEL_CHARS: usize = 80;
pub(crate) const MAX_VALUE_CHARS: usize = 512;

const NOT_FOUND: Refusal = Refusal::new(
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
    "This cannot be answered so from here. Open CYFR to answer it.",
);
const NOT_SIGNED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("confirmation_not_signed"),
    "This was not confirmed.",
);
const USED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("confirmation_used"),
    "This confirmation was already used.",
);
// The rules have a call that needs a signature wait on a card whoever made
// it. A card's request is addressed to the session's home, and one is made
// for a session only: a key or a chat that makes such a call is refused with
// this, which is a part not built and no rule of the tables.
const NO_SESSION: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("confirmation_needs_session"),
    "Sign in to this home to confirm this.",
)
.at(Stage::Fresh);
const DENIED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("line_denied"),
    "This was not allowed.",
);
const ANOTHER: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("line_number_reused"),
    "This call's number was used for another.",
);
const NOT_A_LINE: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("line_without_asker"),
    "Only a run or a turn asks this.",
);
const NO_CREDENTIAL: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("no_credential_fits"),
    "No credential here fits this request.",
);
const NOT_ASKED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("line_not_asked_here"),
    "This CYFR cannot ask about that yet.",
);
const UNSHOWN: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("line_not_shown"),
    "This cannot be shown before it is allowed.",
);

/// What a card of a line shows.
#[derive(Serialize, Deserialize)]
pub(crate) struct Shown {
    pub(crate) title: String,
    pub(crate) facts: Vec<ShownFact>,
}

#[derive(Serialize, Deserialize)]
pub(crate) struct ShownFact {
    pub(crate) label: String,
    pub(crate) value: String,
    pub(crate) untrusted: bool,
}

/// From where a card is answered, and what is so there.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Surface {
    pub(crate) of: authority::Surface,
    /// Whether a chat's person enabled it to allow once.
    pub(crate) allows_once: bool,
}

impl Surface {
    /// The home's own kernel, with its person signed in.
    pub(crate) const KERNEL: Self = Self {
        of: authority::Surface::Kernel,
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
        Ok(Self {
            of,
            allows_once: channel.is_some_and(|channel| channel.allow_once),
        })
    }
}

/// The card of the settlement tables that a card of `kind` is answered as.
/// No line this home asks discloses a secret.
const fn answered_as(kind: CardKind) -> authority::Card {
    match kind {
        CardKind::Line => authority::Card::Line,
        CardKind::Ask => authority::Card::Ask,
        CardKind::FrameRequest => authority::Card::FrameRequest,
        CardKind::Fresh => authority::Card::FreshConfirmation,
        CardKind::RestoreChecklist => authority::Card::RestoreChecklist,
    }
}

/// Whether the change a card waits for only takes authority away: a
/// confirmation of an operation its catalog file says so of.
fn reduces(catalog: &Catalog, row: &CardRow) -> bool {
    let asked = OpName::parse(&row.asker).and_then(|name| catalog.operation(&name));
    row.kind == CardKind::Fresh && asked.is_some_and(|decl| decl.reduces_authority == Reduces::Yes)
}

/// What is so as `surface` answers `row`, with the home's storage as it was
/// last found.
fn circumstances(core: &Core, row: &CardRow, surface: Surface) -> authority::Circumstances {
    authority::Circumstances {
        channel_allows_once: surface.allows_once,
        depleted: core.store.reserve() == ReserveState::Depleted,
        reduces_authority: reduces(&core.catalog, row),
    }
}

/// Every verdict `surface` may give the waiting card `row` now, as
/// `contracts/authority.json` lists them. One that is not here is refused,
/// whoever sends it.
pub(crate) fn verdicts(core: &Core, row: &CardRow, surface: Surface) -> Vec<Verdict> {
    let now = circumstances(core, row, surface);
    authority::tables().verdicts(answered_as(row.kind), surface.of, now)
}

/// What a chat app is called to a person, by the word a call names it with.
fn platform_name(word: &str) -> Option<&'static str> {
    match word {
        "telegram" => Some(Platform::Telegram.name()),
        _ => None,
    }
}

/// What a person is told of the change a signed record is for: its
/// operation's own sentence. A pairing's names the chat app that reads what
/// passes through it.
fn sentence_of(catalog: &Catalog, record: &Record) -> Option<String> {
    const THE_APP: &str = "The chat app";
    let decl = catalog.operation(&record.operation)?;
    let sentence = decl.sentence?;
    let app = match record.preview.details.get("platform") {
        Some(Detail::Text(word)) => platform_name(word),
        Some(Detail::List(_)) | None => None,
    };
    Some(sentence.replacen(THE_APP, app.unwrap_or(THE_APP), 1))
}

/// Which of the lines a card of a line is, by the word its row begins
/// with.
fn line_of(named: &str) -> Option<system::CardLine> {
    match named.split(':').next()? {
        "http" => Some(system::CardLine::Http),
        "credential" => Some(system::CardLine::Credential),
        _ => None,
    }
}

fn waits(row: &CardRow) -> bool {
    matches!(row.state, CardState::Open | CardState::Left)
}

/// Whether `row`'s time is up: a card's to be answered in, and a
/// signature's to be used in.
fn lapsed(row: &CardRow, now: u64) -> bool {
    row.deadline.is_some_and(|deadline| now >= deadline)
}

/// Whether an open card has waited past its time. One that was left for its
/// person waits for them, and no deadline ends it.
fn late(row: &CardRow, now: u64) -> bool {
    row.state == CardState::Open && lapsed(row, now)
}

/// Keeps a new card, and its raising as the first change to it.
pub(crate) fn raise(rows: &RowsMut<'_, '_>, row: &mut CardRow) -> Kept<()> {
    row.seq = rows.last_card_seq()? + 1;
    rows.add_card(row)?;
    rows.add_card_event(&CardEvent::of(row))?;
    rows.signal(CARDS);
    Ok(())
}

/// Keeps a change to `row`, at the next place among all of them. What it
/// was before stays where it was: whoever reads on from an earlier place
/// is told each change in its order.
fn keep(rows: &RowsMut<'_, '_>, row: &mut CardRow) -> Kept<()> {
    row.revision += 1;
    row.seq = rows.last_card_seq()? + 1;
    rows.set_card(row)?;
    rows.add_card_event(&CardEvent::of(row))?;
    rows.signal(CARDS);
    Ok(())
}

/// Keeps a change that ends `row`'s waiting, and owes whoever asked a
/// reaction to it.
pub(crate) fn close(rows: &RowsMut<'_, '_>, row: &mut CardRow) -> Kept<()> {
    keep(rows, row)?;
    let answered = matches!(row.state, CardState::Settled | CardState::Spent);
    let settled = CardSettled {
        card: row.id,
        allowed: answered
            && matches!(
                row.verdict,
                Some(Verdict::AllowOnce | Verdict::AllowAlways | Verdict::Approve | Verdict::Sign)
            ),
    };
    let record = OutboxRecord {
        kind: CARD_SETTLED,
        source_id: row.id.to_string(),
        source_revision: Revision(row.revision),
        payload: serde_json::to_value(settled).map_err(|_| arca::StoreError::Internal)?,
    };
    rows.emit(row.athanor, record)
}

/// `row` as it is at `now`: one that waited past its time has expired, and
/// the rows say so from here on.
fn current(rows: &RowsMut<'_, '_>, mut row: CardRow, now: u64) -> Kept<CardRow> {
    if late(&row, now) {
        row.state = CardState::Expired;
        close(rows, &mut row)?;
    }
    Ok(row)
}

fn request_of(row: &CardRow) -> Result<Request, Refusal> {
    let unread = || Refusal::from(arca::StoreError::Corrupt { statement: "CARD" });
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
        Purpose::Confirm { record: None, .. } | Purpose::SignIn => {
            Err(arca::StoreError::Corrupt { statement: "CARD" }.into())
        }
    }
}

fn fact(label: &str, value: String) -> system::Fact {
    system::Fact {
        label: label.to_owned(),
        untrusted: false,
        value,
    }
}

/// What a confirmation shows: the resource and every labelled detail of
/// its preview, in the order the catalog gives them. A list that is longer
/// than one fact holds is shown item by item.
fn confirmation_facts(preview: &Preview) -> Vec<system::Fact> {
    let mut facts = Vec::new();
    if let Some(resource) = &preview.resource {
        facts.push(fact("On", resource.clone()));
    }
    for (name, label) in &preview.labels {
        match preview.details.get(name) {
            Some(Detail::Text(text)) => facts.push(fact(label, text.clone())),
            Some(Detail::List(items)) => {
                let joined = items.join(", ");
                if joined.chars().count() <= MAX_VALUE_CHARS {
                    facts.push(fact(label, joined));
                } else {
                    facts.extend(items.iter().map(|item| fact(label, item.clone())));
                }
            }
            None => {}
        }
    }
    facts
}

/// Whether a card can show `facts`: no more of them, and none longer, than
/// a card holds.
fn shows(facts: &[system::Fact]) -> bool {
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

/// The card of `event` as `surface` is shown that change. What may be
/// answered is said of a card's last change alone: an earlier one is what
/// was, and nobody answers it. Whoever shows a card read, on the same
/// snapshot, that none that waits has waited past its time (`times`).
pub(crate) fn item(
    core: &Core,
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
        verdicts(core, row, surface)
    } else {
        Vec::new()
    };
    let catalog = &core.catalog;
    let (kind, title, sentence, facts, signing) = match row.kind {
        // Each keeps its words and its facts in the same shape.
        CardKind::Line | CardKind::Ask | CardKind::FrameRequest | CardKind::RestoreChecklist => {
            let unread = |_| Refusal::from(arca::StoreError::Corrupt { statement: "CARD" });
            let shown: Shown = serde_json::from_str(&row.shown).map_err(unread)?;
            let facts = shown.facts.into_iter().map(|fact| system::Fact {
                label: fact.label,
                untrusted: fact.untrusted,
                value: fact.value,
            });
            let kind = match row.kind {
                CardKind::Ask => system::CardKind::Ask,
                CardKind::FrameRequest => system::CardKind::FrameRequest,
                CardKind::RestoreChecklist => system::CardKind::RestoreChecklist,
                CardKind::Line | CardKind::Fresh => system::CardKind::Line,
            };
            (kind, shown.title, None, facts.collect(), None)
        }
        CardKind::Fresh => {
            let (request, record) = signing(row)?;
            let title = match &request.purpose {
                Purpose::Confirm {
                    title: Some(title), ..
                } => title.clone(),
                Purpose::Confirm { title: None, .. } | Purpose::SignIn => String::new(),
            };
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
    Ok(system::Card {
        app: None,
        card: row.id,
        deadline: row.deadline,
        facts,
        kind,
        line: row.line.as_deref().and_then(line_of),
        link: None,
        operation: None,
        payload: None,
        revision: row.revision,
        sentence,
        signing,
        state,
        title,
        verdict: row.verdict,
        verdicts: may,
    })
}

/// What `fresh` is told of the call it decides.
pub(crate) struct Change {
    pub(crate) decl: &'static OpDecl,
    pub(crate) digest: Digest,
    pub(crate) found: Found,
    pub(crate) session: Option<SessionId>,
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

/// Step 8. The card its person signed for this very call lets it on,
/// whether or not the signature was used since. Any other call is answered
/// with the card that waits for it, raised here when none does.
pub(crate) fn fresh(
    core: &Core,
    tx: &WriteTx<'_>,
    change: &Change,
    asked: Arguments<'_>,
) -> Result<(), GateRejection> {
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    let Change { decl, found, .. } = change;
    let fresh = decl.fresh.ok_or(NOT_SIGNED.at(Stage::Fresh))?;
    let of_this_call = |row: &CardRow| {
        row.athanor == found.athanor
            && row.kind == CardKind::Fresh
            && row.asker == decl.name.as_str()
            && row.digest == change.digest
    };
    let read = |why| GateRejection::from(Refusal::from(why).at(Stage::Fresh));
    if let Some(named) = change.confirmation {
        let row = rows.card(named).map_err(read)?.filter(of_this_call);
        if let Some(row) = row {
            let signed = row.state == CardState::Settled && row.verdict == Some(Verdict::Sign);
            if signed || row.state == CardState::Spent {
                return Ok(());
            }
        }
    }
    let waiting = rows.cards_waiting(found.athanor).map_err(read)?;
    for row in waiting.into_iter().filter(of_this_call) {
        let row = current(&rows, row, now).map_err(read)?;
        if waits(&row) {
            return Err(GateRejection::confirm(row.id));
        }
    }
    let session = change.session.ok_or(NO_SESSION)?;
    let session = rows.session(session).map_err(read)?.ok_or(NO_SESSION)?;
    let home = Home::parse(&session.address).ok_or(NO_SESSION)?;
    let athanor = rows.athanor(found.athanor).map_err(read)?;
    let athanor = athanor.ok_or(NO_SESSION)?;
    let also = crate::handlers::shown_too(core, found, decl, asked)?;
    let shown =
        preview(home.clone(), athanor.name, decl, asked, also).map_err(|why| unshowable(&why))?;
    if !shows(&confirmation_facts(&shown)) {
        let too_long = prima::confirm::Unconfirmable::TooLong(None);
        return Err(unshowable(&too_long).into());
    }
    let card = CardId::mint(now, change.drawn.card);
    let (action, title) = (fresh.word(), decl.title);
    let deadline = now + SIGN_MS;
    let record = Record {
        id: Reference::of(&card.to_string()),
        rp_id: home.host().to_owned(),
        home: home.clone(),
        athanor: found.athanor,
        person: found.person,
        operation: decl.name.clone(),
        args_digest: change.digest,
        action: action.to_owned(),
        preview: shown,
        challenge: change.drawn.challenge,
        expires_at: deadline,
    };
    let return_to = Address::parse(&format!("{}{RETURN_PATH}", home.as_str()));
    let request = Request {
        audience: home,
        challenge: change.drawn.challenge,
        expires_at: deadline,
        return_to: return_to.ok_or(NO_SESSION)?,
        purpose: Purpose::Confirm {
            subject: record.digest(),
            record: Some(Box::new(record)),
            title: Some(title.to_owned()),
        },
    };
    let request = request.to_json();
    if fragment(&request).len() > MAX_SIGNING_CHARS {
        let too_long = prima::confirm::Unconfirmable::TooLong(None);
        return Err(unshowable(&too_long).into());
    }
    let mut row = CardRow {
        id: card,
        athanor: found.athanor,
        kind: CardKind::Fresh,
        asker: decl.name.to_string(),
        number: None,
        digest: change.digest,
        manifest: None,
        line: None,
        entry: None,
        shown: json::write(&request),
        stored_call: None,
        frame: None,
        thread: None,
        audience_rev: None,
        revision: 0,
        state: CardState::Open,
        verdict: None,
        deadline: Some(deadline),
        seq: 0,
    };
    raise(&rows, &mut row).map_err(read)?;
    Err(GateRejection::confirm(card))
}

/// Uses up the signature `admission` was repeated with: the card its
/// person signed for this very call, which nothing has used.
pub(crate) fn confirmed(
    core: &Core,
    tx: &WriteTx<'_>,
    admission: &Admission,
) -> Result<Confirmed, Refusal> {
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    let found = &admission.basis.found;
    let named = admission.confirmation.ok_or(NOT_SIGNED)?;
    let row = rows.card(named)?.filter(|row| {
        row.athanor == found.athanor
            && row.kind == CardKind::Fresh
            && row.asker == admission.named.as_str()
            && row.digest == admission.digest
    });
    let mut row = row.ok_or(NOT_SIGNED)?;
    if row.state == CardState::Spent {
        return Err(USED);
    }
    let signed = row.state == CardState::Settled && row.verdict == Some(Verdict::Sign);
    if !signed || lapsed(&row, now) {
        return Err(NOT_SIGNED);
    }
    let (request, _) = signing(&row)?;
    let Purpose::Confirm { subject, .. } = request.purpose else {
        return Err(NOT_SIGNED);
    };
    row.state = CardState::Spent;
    keep(&rows, &mut row)?;
    Ok(Confirmed {
        person: found.person,
        digest: subject,
    })
}

/// The standing answer that allowing `row` for good leaves: to the line it
/// kept, asked by `caller`, named for its person by what the card said.
fn standing_answer(row: &CardRow, caller: Digest, line: String) -> AnswerRow {
    let key = format!("{}\n{caller}\n{line}", row.athanor);
    let id = Digest::of(key.as_bytes()).to_string();
    let id = id.rsplit(':').next().unwrap_or_default();
    let kind = line.split(':').next().unwrap_or_default().to_owned();
    let title = json::read(row.shown.as_bytes()).ok();
    let title = title
        .as_ref()
        .and_then(|shown| shown.get("title")?.as_text());
    AnswerRow {
        id: format!("ans_{}", &id[..id.len().min(32)]),
        athanor: row.athanor,
        caller: Some(caller),
        kind,
        allow: true,
        entry: row.entry,
        share: None,
        thread: row.thread,
        audience_rev: row.audience_rev,
        named: row.asker.clone(),
        about: title.unwrap_or(&line).to_owned(),
        line,
        until: None,
    }
}

/// What a standing answer to `kind` names, with the credential it would
/// attach: `shown`, where a card has asked about it already, and no other.
fn named(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    kind: &LineKind,
    shown: Option<EntryId>,
) -> Result<(String, Option<EntryRow>), Refusal> {
    match kind {
        // What this home asks no card about yet is refused, and the call
        // with it.
        LineKind::Storage { .. }
        | LineKind::Secret { .. }
        | LineKind::Ask { .. }
        | LineKind::Tool { .. }
        | LineKind::Aloud { .. } => Err(NOT_ASKED),
        LineKind::Http { host } => Ok((format!("http:{host}"), None)),
        LineKind::Credential {
            need,
            destination,
            to,
        } => {
            // Its person may have bound it to less than the manifest asks
            // for: it fits every request it covers, and no other.
            let target = Target {
                scheme: destination.scheme,
                host: &to.host,
                port: destination.port,
                method: to.method,
                path: &to.path,
            };
            let fits = |entry: &EntryRow| {
                entry.live()
                    && entry.kind == CredentialKind::ApiKey
                    && shown.is_none_or(|shown| entry.id == shown)
                    && entry.destination.covers(&target)
            };
            let entries: Vec<_> = rows.entries(athanor)?.into_iter().filter(fits).collect();
            let wanted = entries.iter().position(|entry| entry.name == *need);
            let entry = entries.into_iter().nth(wanted.unwrap_or(0));
            let entry = entry.ok_or(NO_CREDENTIAL)?;
            let to = serde_json::to_string(destination).map_err(|_| UNSHOWN)?;
            let line = format!("credential:{}:{}", entry.id, Digest::of(to.as_bytes()));
            Ok((line, Some(entry)))
        }
    }
}

/// Permission for one call, with the credential of `entry` as the teller
/// is handed it.
fn allow(
    core: &Core,
    rows: &Rows<'_, '_>,
    line: Digest,
    entry: Option<&EntryRow>,
) -> Result<Allowed, Refusal> {
    let credential = match entry {
        None => None,
        Some(entry) => {
            let envelope = rows.envelope(entry.id, entry.revision)?;
            Some(Box::new(Attachable {
                generation: core.store.generation(),
                binding: Binding {
                    home: core.store.home(),
                    athanor: entry.athanor,
                    entry: entry.id,
                    revision: entry.revision,
                    kind: entry.kind,
                    destination: entry.destination.clone(),
                    disclosable: entry.disclosable,
                    oauth: None,
                },
                envelope: envelope.ok_or(NO_CREDENTIAL)?,
            }))
        }
    };
    Ok(Allowed { line, credential })
}

/// What a card of `line` shows, held to what a card may show.
fn shown(line: &Line, entry: Option<&EntryRow>) -> Result<String, Refusal> {
    let title = match line.kind {
        LineKind::Http { .. } => "Send a request",
        LineKind::Credential { .. } => "Use a credential",
        LineKind::Storage { .. }
        | LineKind::Secret { .. }
        | LineKind::Ask { .. }
        | LineKind::Tool { .. }
        | LineKind::Aloud { .. } => return Err(NOT_ASKED),
    };
    let of = |fact: &Fact| ShownFact {
        label: fact.label.clone(),
        value: fact.value.clone(),
        untrusted: fact.untrusted,
    };
    let mut facts: Vec<_> = line.facts.iter().map(of).collect();
    if let Some(entry) = entry {
        facts.push(ShownFact {
            label: "Credential".to_owned(),
            value: entry.name.clone(),
            untrusted: false,
        });
    }
    let bounded = |fact: &ShownFact| {
        let label = fact.label.chars().count();
        (1..=MAX_LABEL_CHARS).contains(&label) && fact.value.chars().count() <= MAX_VALUE_CHARS
    };
    if facts.len() > MAX_FACTS || !facts.iter().all(bounded) {
        return Err(UNSHOWN);
    }
    let shown = Shown {
        title: title.to_owned(),
        facts,
    };
    serde_json::to_string(&shown).map_err(|_| UNSHOWN)
}

/// Decides one guarded call: by a standing answer, by what was answered to
/// this very question, or by a card raised here. A call a card was raised for
/// is decided of the credential that card showed: once it no longer covers
/// the request the call is refused, whatever else would.
pub(crate) fn line(core: &Core, tx: &WriteTx<'_>, line: Line) -> Result<Checked, Refusal> {
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    let asker = match line.by {
        Actor::Run { id, .. } => format!("run:{id}"),
        Actor::Turn { id, .. } => format!("turn:{id}"),
        Actor::Person(_) | Actor::Standing { .. } | Actor::Home => {
            return Ok(Checked::Refused(NOT_A_LINE));
        }
    };
    let Some(person) = line.by.person() else {
        return Ok(Checked::Refused(NOT_A_LINE));
    };
    // The person the asker acts for, as the rows have them now.
    let found = match whose(&rows, person, None) {
        Ok(found) => found,
        Err(why) => return Ok(Checked::Refused(why)),
    };
    let asked = rows.card_asked(found.athanor, &asker, line.number)?;
    if asked.as_ref().is_some_and(|row| row.digest != line.digest) {
        return Ok(Checked::Refused(ANOTHER));
    }
    let of_card = asked.as_ref().and_then(|row| row.entry);
    let (named, entry) = match named(&rows, found.athanor, &line.kind, of_card) {
        Ok(named) => named,
        Err(why) => return Ok(Checked::Refused(why)),
    };
    let standing = rows.answer(found.athanor, Some(&line.manifest), &named)?;
    let stands = |answer: &AnswerRow| {
        answer.until.is_none_or(|until| now < until)
            && answer.entry == entry.as_ref().map(|entry| entry.id)
    };
    if let Some(answer) = standing.filter(stands) {
        return Ok(if answer.allow {
            Checked::Allowed(allow(core, &rows, line.digest, entry.as_ref())?)
        } else {
            Checked::Refused(DENIED)
        });
    }
    if let Some(row) = asked {
        let mut row = current(&rows, row, now)?;
        let allowed = matches!(row.verdict, Some(Verdict::AllowOnce | Verdict::AllowAlways));
        return Ok(match row.state {
            CardState::Open | CardState::Left => Checked::Asked(row.id),
            CardState::Settled if allowed => {
                let allowed = allow(core, &rows, line.digest, entry.as_ref())?;
                // What it allowed is done once.
                row.state = CardState::Spent;
                keep(&rows, &mut row)?;
                Checked::Allowed(allowed)
            }
            CardState::Settled | CardState::Spent | CardState::Expired | CardState::Withdrawn => {
                Checked::Refused(DENIED)
            }
        });
    }
    let shown = match shown(&line, entry.as_ref()) {
        Ok(shown) => shown,
        Err(why) => return Ok(Checked::Refused(why)),
    };
    let mut row = CardRow {
        id: CardId::mint(now, entropy::bytes()?),
        athanor: found.athanor,
        kind: CardKind::Line,
        asker,
        number: Some(line.number),
        digest: line.digest,
        manifest: Some(line.manifest),
        line: Some(named),
        entry: entry.map(|entry| entry.id),
        shown,
        stored_call: None,
        frame: None,
        thread: None,
        audience_rev: None,
        revision: 0,
        state: CardState::Open,
        verdict: None,
        deadline: None,
        seq: 0,
    };
    raise(&rows, &mut row)?;
    Ok(Checked::Asked(row.id))
}

/// One answer to one card, as `system.settle` was called with it.
#[derive(Clone, Copy)]
pub(crate) struct Settlement {
    pub(crate) card: CardId,
    pub(crate) revision: u64,
    pub(crate) verdict: Verdict,
}

const fn verdict_word(verdict: Verdict) -> &'static str {
    match verdict {
        Verdict::Deny => "deny",
        Verdict::AllowOnce => "allow_once",
        Verdict::AllowAlways => "allow_always",
        Verdict::Approve => "approve",
        Verdict::Cancel => "cancel",
        Verdict::Sign => "sign",
        Verdict::Dismiss => "dismiss",
    }
}

/// What a card that waits no more answers whoever answers it again: what
/// became of it, by the verdict it was given.
fn answered(row: &CardRow) -> Refusal {
    let message = match (row.state, row.verdict) {
        (CardState::Settled | CardState::Spent, Some(verdict)) => {
            format!("This card was already answered: {}.", verdict_word(verdict)).into()
        }
        (CardState::Withdrawn, _) => "This card was withdrawn.".into(),
        (CardState::Expired, _) => "This card has expired.".into(),
        (CardState::Open | CardState::Left | CardState::Settled | CardState::Spent, _) => {
            SETTLED.message
        }
    };
    Refusal { message, ..SETTLED }
}

/// The card `athanor`'s person is about to answer: theirs, waiting, and the
/// one they were shown. Anyone else's is not found, as one that never was.
pub(crate) fn waiting(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    settlement: &Settlement,
    now: u64,
) -> Result<CardRow, Refusal> {
    let row = rows.card(settlement.card)?;
    let row = row.filter(|row| row.athanor == athanor).ok_or(NOT_FOUND)?;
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

/// Settles a card with a verdict its surface may give. The first answer
/// wins, and a later one is told what that was. A card that has waited past
/// its time expires here, in a write that is kept though the answer is
/// refused. A signature was verified by whoever calls this with `Sign`.
pub(crate) fn settle(
    core: &Core,
    tx: &WriteTx<'_>,
    found: &Found,
    settlement: &Settlement,
) -> Result<Result<u64, Refusal>, Refusal> {
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    let own = |row: &CardRow| row.athanor == found.athanor;
    if let Some(row) = rows.card(settlement.card)?.filter(own) {
        current(&rows, row, now)?;
    }
    let mut row = match waiting(&rows, found.athanor, settlement, now) {
        Ok(row) => row,
        Err(why) => return Ok(Err(why)),
    };
    let surface = Surface::of(&rows, found.via)?;
    let so = circumstances(core, &row, surface);
    let (tables, card) = (authority::tables(), answered_as(row.kind));
    if !tables.settles(card, surface.of, settlement.verdict, so) {
        // What the surface may give and a depleted home does not take is
        // refused as anything is that would take more on.
        let room = authority::Circumstances {
            depleted: false,
            ..so
        };
        let taken = tables.settles(card, surface.of, settlement.verdict, room);
        return Ok(Err(if taken {
            StoreError::Depleted.into()
        } else {
            NOT_HERE
        }));
    }
    row.state = CardState::Settled;
    row.verdict = Some(settlement.verdict);
    match settlement.verdict {
        Verdict::Sign => row.deadline = Some(now + USE_MS),
        Verdict::AllowAlways => {
            let (Some(caller), Some(line)) = (row.manifest, row.line.clone()) else {
                return Ok(Err(NOT_HERE));
            };
            rows.put_answer(&standing_answer(&row, caller, line))?;
        }
        Verdict::Deny
        | Verdict::AllowOnce
        | Verdict::Approve
        | Verdict::Cancel
        | Verdict::Dismiss => {}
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
            CardKind::FrameRequest | CardKind::Fresh | CardKind::RestoreChecklist => false,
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

/// What a person's own pull or push allows: the credential they keep for
/// a registry, attached to one request to it.
pub(crate) fn registry(
    core: &Core,
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    entry: EntryId,
) -> Result<Allowed, Refusal> {
    let kept = rows
        .entry(entry)?
        .filter(|row| row.live() && row.athanor == athanor && row.kind == CredentialKind::Registry);
    let kept = kept.ok_or(NO_CREDENTIAL)?;
    allow(
        core,
        rows,
        Digest::of(entry.to_string().as_bytes()),
        Some(&kept),
    )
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
        Actor::Run { id, principal } => (format!("run:{id}"), principal),
        Actor::Turn { id, person } => (format!("turn:{id}"), person),
        Actor::Person(_) | Actor::Standing { .. } | Actor::Home => return Ok(()),
    };
    let Some(athanor) = rows.athanor_of(person)? else {
        return Ok(());
    };
    let ends = |row: &CardRow| match why {
        Withdrawal::AskerEnded => row.state == CardState::Open,
        Withdrawal::Superseded => true,
    };
    let raised = rows.cards_waiting(athanor.id)?;
    for mut row in raised
        .into_iter()
        .filter(|row| row.asker == name && ends(row))
    {
        row.state = CardState::Withdrawn;
        close(&rows, &mut row)?;
    }
    Ok(())
}

/// What a chat's own pairing allows: its bot's token, attached to one
/// request to its platform.
pub(crate) fn channel(
    core: &Core,
    rows: &Rows<'_, '_>,
    standing: StandingId,
    now: u64,
) -> Result<Allowed, Refusal> {
    const ENDED: Refusal = Refusal::new(
        Class::Forbidden,
        Reason::new("channel_ended"),
        "This chat is not paired.",
    );
    let row = rows.standing(standing)?.ok_or(ENDED)?;
    let channel = rows.channel(standing)?.ok_or(ENDED)?;
    let waits = channel
        .code
        .as_ref()
        .is_some_and(|code| now < code.expires_at);
    let carried = match row.state {
        StandingState::Active => true,
        StandingState::Suspended(_) => waits,
        StandingState::Revoked => false,
    };
    let bot = rows.entry(channel.bot)?.filter(|entry| {
        entry.live() && entry.athanor == row.athanor && entry.kind == CredentialKind::Chat
    });
    let (true, Some(bot)) = (carried, bot) else {
        return Err(ENDED);
    };
    allow(
        core,
        rows,
        Digest::of(standing.to_string().as_bytes()),
        Some(&bot),
    )
}
