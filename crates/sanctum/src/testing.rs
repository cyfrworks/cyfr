// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Sanctum for another crate's tests: real witnesses of rights a test hands
//! out, and real refusals where it hands out none.
//!
//! A handler is written against `Admitted` once. What differs between a test
//! and a home is who decided.

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::net::SocketAddr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use arca::testkit::{Clock, clock, opening_of};
use arca::{
    AthanorRead, Delivery, DomainSpec, Lane, Quota, ReadTx, ScopedRead, StandingRev,
    StorageCeiling, WallTime, WriteTx,
};
use prima::chat::Platform;
use prima::confirm::Preview;
use prima::dest::{Destination, HostPattern, Method, Scheme};
use prima::digest::Digest;
use prima::identity::grammar::Home;
use prima::limits::CapacityCeiling;
use prima::net::FRAMING_HEADERS;
use prima::op::CameTo;
use prima::placement::Placement;
use prima::task::{BoxFuture, Canceller, Computing, Exit, Tasks, Token, Work};
use prima::teller::{
    Answer, Binding, CredentialKind, End, Envelope, Exchange, Flow, Frame, FrameKind, GrantCode,
    Held, Job, MAX_DATA_BYTES, Sealed, TellerRefusal, WireRefusal,
};
use prima::{
    Actor, AthanorId, CardId, Catalog, Class, EntryId, EntryRef, GateRejection, Generation,
    Ingress, Mark, OpDecl, OpName, Operation, PersonId, Reason, Refusal, Revision, RunId, ScopeId,
    ScopeSet, Seq, SessionId, ShareId, SharedThreadId, Stage, StandingId, StreamDecl, TurnId,
};

use crate::cards::{
    Allowed, Arguments, Attachable, Checked, Confirmed, Content, Defining, Disclosure, Line,
    LineKind, preview, unshowable,
};
use crate::custody::{
    Attempt, Begun, Body, Courier, Exchanged, GrantStep, Granted, Kept, NOT_ITS_ANSWER, Raw,
    Reader, Renewal, Reply, Rest, SOCKET_OVER, Said, refusal,
};
use crate::deck;
use crate::events::StandingChange;
use crate::gate::{
    Admission, Basis, Caller, Ended, Execution, Footing, Found, GoOn, Going,
    IDEMPOTENCY_RETENTION_MS, Judge, KEY_TAKEN, MISDECLARED, Met, NOT_KNOWN, Named, PersonCaller,
    RawCall, Reach, RecordId, Recorded, STILL_AT_WORK, Session, StandingCaller,
};
use crate::live::Live;
use crate::people::Freshness;
use crate::ports::{
    Chats, Credentials, Definitions, DirectoryTransport, Dispatch, EntryFacts, ExecutionFences,
    Handlers, Logged, Naming, Place, Ports, Subscribe, ToolFacts, ToolProxy,
};
use crate::rows::{AthanorState, StandingState};
use crate::source::{Items, Source};
use crate::standings::{PAUSED, Turn};
use crate::tables::Rows;
use crate::tally::Unsaid;
use crate::ways::Opened;
use crate::witness::{Next, Reductions, Witness};

use crate::{Admitted, Core, Custody, Foundation, Outcome, Sanctum, Subscription, VaultEntry};

mod account;
mod cards;
mod conformance;
mod consumers;
mod devices;
mod flow;
pub mod orders;
mod outside;
mod rates;
mod reactions;
pub mod recipient;
mod restore;
mod seats;
mod shares;
mod standings;
mod threads;
mod vault;

pub use account::{Account, Directory, alice, bob, carol, is_set_up, request, signs_in};
#[cfg(test)]
pub(crate) use restore::a_card;
pub use restore::{Filled, beneath, fill};
pub use standings::{StandingFacts, standing, stores, suspend_all};
pub use threads::{
    KeptThread, account, by_device, cap, closed_pairs, erasing, kept_threads, neighbour,
    neighbours_account, revision, unseated,
};

pub use cards::{
    Shown, allows_once, answers_kept, attached, chat_of, chats_of, defined, disclosed, ends_at,
    enters_anew, gives_more, gives_to, holds_back, lasts_until, lets, lets_in, makes, may_do,
    places, renames, renews, revokes, stood, suspends,
};
pub use conformance::{
    CODE, Decision, Made, card_stands, card_state, decisions, last_decision, lodger, stands,
};
pub use devices::{connected, has_device, home_key, is_shown, linked, nonce, vouched};

pub use consumers::{entry_changed, sealed, shown_to, work_ended};
pub use outside::Outside;
pub use rates::unhurried;
pub use seats::{closes, known, sits, titles};
pub use shares::{
    lend, lends_to, let_in, pauses, pauses_from_outside, read_before, resident, resumes, seat,
    unseat,
};
pub use vault::store;

const REV: StandingRev = StandingRev(Revision(1));

/// A home's people: an administrator and three others. Two of them are a
/// pair, and all but the administrator sit in one shared thread.
#[derive(Debug, Clone)]
pub struct People {
    pub administrator: PersonId,
    pub seated: [PersonId; 3],
    pub thread: SharedThreadId,
    /// Of the first two seated.
    pub pair: SharedThreadId,
}

pub fn people() -> People {
    let person = |n: u8| PersonId::mint(1, [n; 10]);
    let thread = |n: u8| SharedThreadId::mint(1, [n; 10]);
    People {
        administrator: person(0),
        seated: [person(1), person(2), person(3)],
        thread: thread(1),
        pair: thread(2),
    }
}

impl People {
    fn all(&self) -> impl Iterator<Item = PersonId> {
        [self.administrator].into_iter().chain(self.seated)
    }
}

/// The one athanor of `person`.
pub fn athanor_of(person: PersonId) -> AthanorId {
    let text = person
        .to_string()
        .replacen(PersonId::PREFIX, AthanorId::PREFIX, 1);
    AthanorId::parse(&text).expect("an id under another prefix is an id")
}

/// The random part of the `number`th id a test makes of a kind: another for
/// every number there is.
pub fn numbered(number: u64) -> [u8; 10] {
    let mut bytes = [0; 10];
    // The first of them are where an id says its version.
    bytes[2..].copy_from_slice(&number.to_be_bytes());
    bytes
}

/// `person`, signed in on this machine.
pub fn person(person: PersonId) -> Caller {
    signed_in(person).0.into()
}

/// How long a test's session lasts from when a test's clock starts.
pub const SESSION_MS: u64 = 60 * 60 * 1_000;

/// `person` in a session of their own, and what ends it before its time.
pub fn signed_in(person: PersonId) -> (PersonCaller, Canceller) {
    static MADE: AtomicU64 = AtomicU64::new(0);
    let number = MADE.fetch_add(1, Ordering::Relaxed);
    let (canceller, ended) = Token::new();
    let going = Going::until(WallTime(arca::testkit::EPOCH.0 + SESSION_MS));
    let session = Session {
        id: SessionId::mint(1, numbered(number)),
        going: Arc::new(Going {
            revoked: going.revoked.or(&ended),
            ..going
        }),
        at_latest: None,
    };
    let caller = PersonCaller {
        person,
        ingress: Ingress::Loopback,
        session: Some(session),
        device: None,
    };
    (caller, canceller)
}

/// `person`, by a chat they paired.
pub fn channel(standing: prima::StandingId, person: PersonId) -> Caller {
    Caller::Standing(StandingCaller {
        standing,
        person,
        ingress: None,
    })
}

/// What a guarded call is answered in a test.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LineAnswer {
    /// Allowed, with a credential when the line names one: to attach, or to
    /// disclose a field of.
    Allow,
    /// A card is raised, of this id.
    Ask(CardId),
    Refuse(Refusal),
}

fn lock<T>(held: &Mutex<T>) -> MutexGuard<'_, T> {
    held.lock().unwrap_or_else(PoisonError::into_inner)
}

/// What a test takes away from the people of `people()` while they are at
/// work. Clones are the same rights.
#[derive(Clone, Default)]
pub struct Rights(Arc<Mutex<Taken>>);

#[derive(Default)]
struct Taken {
    denied: BTreeSet<PersonId>,
    /// Who has called as often as they may.
    too_often: BTreeSet<PersonId>,
    /// Who sits where.
    threads: threads::Threads,
    /// Who has their Aqua listen, and in which thread: as in a home, nobody
    /// does who has not said so.
    listens: BTreeSet<(PersonId, SharedThreadId)>,
    /// What is cancelled, and whose standing or seat it stands on.
    open: Vec<(PersonId, Option<SharedThreadId>, Canceller)>,
    /// The standings a test has act or has made, each its person's.
    standings: BTreeMap<StandingId, standings::Stood>,
    /// The chats a test tells of, each by the hash of its token.
    tokens: Vec<(Digest, StandingId)>,
    /// The credentials a test keeps, each with its owner.
    vault: BTreeMap<EntryId, (PersonId, VaultEntry)>,
}

impl Rights {
    /// The home lets `person` in no more. Every stream of theirs ends, and
    /// so does what they started.
    pub fn deny(&self, person: PersonId) {
        let mut taken = lock(&self.0);
        taken.denied.insert(person);
        taken.end(|whose, _| whose == person);
    }

    /// `person` leaves `thread`, and every stream they have of it ends. The
    /// record that says so is of the thread's revision that is answered.
    pub fn unseat(&self, person: PersonId, thread: SharedThreadId) -> Revision {
        let mut taken = lock(&self.0);
        let left = taken.threads.unseat(person, thread);
        taken.end(|whose, of| whose == person && of == Some(thread));
        left
    }

    /// `person` is added to `thread` again. What ended with their seat stays
    /// ended.
    pub fn seat_again(&self, person: PersonId, thread: SharedThreadId) {
        lock(&self.0).threads.seat(person, thread);
    }

    /// `person` has their Aqua listen in `thread`, or no more.
    pub fn listens(&self, person: PersonId, thread: SharedThreadId, listens: bool) {
        lock(&self.0).hears(person, thread, listens);
    }

    fn opened(&self, person: PersonId, thread: Option<SharedThreadId>) -> Token {
        let (canceller, token) = Token::new();
        lock(&self.0).open.push((person, thread, canceller));
        token
    }
}

impl Taken {
    fn hears(&mut self, person: PersonId, thread: SharedThreadId, listens: bool) {
        if listens {
            self.listens.insert((person, thread));
        } else {
            self.listens.remove(&(person, thread));
        }
    }

    fn end(&mut self, whose: impl Fn(PersonId, Option<SharedThreadId>) -> bool) {
        let (ended, open) = std::mem::take(&mut self.open)
            .into_iter()
            .partition(|(person, thread, _)| whose(*person, *thread));
        self.open = open;
        let ended: Vec<(PersonId, Option<SharedThreadId>, Canceller)> = ended;
        ended
            .iter()
            .for_each(|(_, _, canceller)| canceller.cancel());
    }
}

/// The attempts and the steps a test holds open, each its person's, with
/// what each has read. Clones are the same ones, and none is open until a
/// test says so.
#[derive(Clone, Default)]
pub struct Fences(Arc<Mutex<Open>>);

type Open = BTreeMap<(ScopeId, Holder), At>;

/// The attempt or the step that is open.
#[derive(Clone)]
struct At {
    fence: Generation,
    read: ScopeSet,
    place: Option<Place>,
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Holder {
    Run(RunId),
    Turn(TurnId),
}

impl Holder {
    fn of(execution: Execution) -> (Self, Generation) {
        match execution {
            Execution::Run { run, attempt } => (Self::Run(run), attempt),
            Execution::Turn { turn, fence } => (Self::Turn(turn), fence),
        }
    }
}

impl Fences {
    /// `execution` is the one open for `person`, in the place of any other
    /// attempt of its run or step of its turn.
    pub fn open(&self, person: PersonId, execution: Execution) {
        let (holder, fence) = Holder::of(execution);
        let scope = ScopeId::Athanor(athanor_of(person));
        let at = At {
            fence,
            read: ScopeSet::from_iter([scope]),
            place: None,
        };
        lock(&self.0).insert((scope, holder), at);
    }

    /// The open `execution` of `person`, a step of a turn, may act at
    /// `place`. One of which no test says so has none, and is refused by an
    /// owner that asks for it. An attempt of a run never has one.
    pub fn acts_at(&self, person: PersonId, execution: Execution, place: Place) {
        let (holder, _) = Holder::of(execution);
        let scope = ScopeId::Athanor(athanor_of(person));
        if let Some(at) = lock(&self.0).get_mut(&(scope, holder)) {
            at.place = Some(place);
        }
    }

    /// The open `execution` of `person` has read `scopes` too.
    pub fn reads(&self, person: PersonId, execution: Execution, scopes: &ScopeSet) {
        let (holder, _) = Holder::of(execution);
        let scope = ScopeId::Athanor(athanor_of(person));
        if let Some(at) = lock(&self.0).get_mut(&(scope, holder)) {
            at.read.absorb(scopes);
        }
    }

    /// The run or the turn of `execution` ends.
    pub fn end(&self, person: PersonId, execution: Execution) {
        let (holder, _) = Holder::of(execution);
        let scope = ScopeId::Athanor(athanor_of(person));
        lock(&self.0).remove(&(scope, holder));
    }

    fn at(&self, rows: &AthanorRead<'_, '_>, execution: Execution) -> Option<At> {
        let (holder, fence) = Holder::of(execution);
        let open = lock(&self.0).get(&(rows.scope(), holder)).cloned();
        open.filter(|at| at.fence == fence)
    }
}

impl ExecutionFences for Fences {
    fn holds(&self, rows: &AthanorRead<'_, '_>, execution: Execution) -> Result<bool, Refusal> {
        Ok(self.at(rows, execution).is_some())
    }

    fn read_scopes(
        &self,
        rows: &AthanorRead<'_, '_>,
        execution: Execution,
    ) -> Result<Option<ScopeSet>, Refusal> {
        Ok(self.at(rows, execution).map(|at| at.read))
    }

    fn place(
        &self,
        rows: &AthanorRead<'_, '_>,
        execution: Execution,
    ) -> Result<Option<Place>, Refusal> {
        // An attempt of a run is in no thread, whatever a test says of it.
        match execution {
            Execution::Run { .. } => Ok(None),
            Execution::Turn { .. } => Ok(self.at(rows, execution).and_then(|at| at.place)),
        }
    }
}

/// Where a test's home is reached, as its cards say.
pub const HOME: &str = "https://home.example";
/// What everyone of `people()` calls their athanor.
pub const ATHANOR: &str = "Household";

/// The confirmations a test's Gate asked for, and what a test signed.
/// Clones are the same cards.
#[derive(Clone, Default)]
pub struct Signatures(Arc<Mutex<Vec<Raised>>>);

/// One card, and the one call it is for.
struct Raised {
    card: CardId,
    person: PersonId,
    named: Named,
    digest: Digest,
    preview: Preview,
    state: Signing,
}

impl Raised {
    /// Whether it was raised for the very call `met`.
    fn is_for(&self, person: PersonId, met: &Met) -> bool {
        self.person == person && self.named == met.named && Some(self.digest) == met.digest
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Signing {
    Open,
    Signed,
    Spent,
}

impl Signatures {
    /// Its person signs `card`. False when no such card waits.
    pub fn sign(&self, card: CardId) -> bool {
        let mut cards = lock(&self.0);
        let waiting = cards
            .iter_mut()
            .find(|it| it.card == card && it.state == Signing::Open);
        waiting.map(|it| it.state = Signing::Signed).is_some()
    }

    /// Every card raised so far, in order.
    pub fn raised(&self) -> Vec<CardId> {
        lock(&self.0).iter().map(|it| it.card).collect()
    }

    /// What the person is shown on `card`.
    pub fn preview(&self, card: CardId) -> Option<Preview> {
        let cards = lock(&self.0);
        let raised = cards.iter().find(|it| it.card == card);
        raised.map(|it| it.preview.clone())
    }

    /// Whether `met` is the very call its card was signed for, used or not.
    fn lets_on(&self, person: PersonId, met: &Met) -> bool {
        lock(&self.0).iter().any(|it| {
            it.is_for(person, met) && Some(it.card) == met.confirmation && it.state != Signing::Open
        })
    }

    /// A call that is not signed for yet is asked for again by the same card,
    /// and any other by a card of its own.
    fn hold(
        &self,
        person: PersonId,
        decl: &'static OpDecl,
        met: &Met,
        asked: Content<'_>,
    ) -> Result<(), GateRejection> {
        let mut cards = lock(&self.0);
        let waits = |it: &&Raised| it.is_for(person, met) && it.state == Signing::Open;
        if let Some(open) = cards.iter().find(waits) {
            return Err(GateRejection::confirm(open.card));
        }
        let home = Home::parse(HOME).expect("a test's home is one");
        let preview =
            preview(home, ATHANOR.to_owned(), decl, asked).map_err(|why| unshowable(&why))?;
        let card = CardId::mint(1, numbered(cards.len() as u64));
        cards.push(Raised {
            card,
            person,
            named: met.named.clone(),
            digest: met.digest.ok_or(MISDECLARED)?,
            preview,
            state: Signing::Open,
        });
        Err(GateRejection::confirm(card))
    }

    /// Uses up the signature on `card`, which is good once.
    fn spend(&self, card: Option<CardId>) -> Option<(PersonId, Digest)> {
        let mut cards = lock(&self.0);
        let signed = cards
            .iter_mut()
            .find(|it| Some(it.card) == card && it.state == Signing::Signed)?;
        signed.state = Signing::Spent;
        Some((signed.person, signed.digest))
    }
}

/// One decision as a test's Gate wrote it down.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Written {
    /// The name of the operation or the stream.
    pub named: String,
    /// The key it was called under.
    pub idem: Option<String>,
    /// How it ended: none while it has not, `Ok` once it was answered.
    pub ended: Option<Result<(), Class>>,
}

/// What a test's Gate wrote down, in order. Clones are the same record.
#[derive(Clone, Default)]
pub struct Decisions(Arc<Mutex<Vec<Row>>>);

struct Row {
    person: Option<PersonId>,
    actor: Option<Actor>,
    named: Named,
    digest: Option<Digest>,
    idem: Option<String>,
    /// Whether the Gate let it through. Only such a call holds its key: one
    /// that waited for a card is made again under the same.
    admitted: bool,
    /// When it came: it holds its key for as long as any call does.
    at: WallTime,
    /// Once it was answered, with what the answer was read from, or refused,
    /// with what that was told from.
    ended: Option<Result<ScopeSet, (Refusal, ScopeSet)>>,
}

impl Decisions {
    pub fn written(&self) -> Vec<Written> {
        lock(&self.0)
            .iter()
            .map(|row| Written {
                named: match &row.named {
                    Named::Operation(name) => name.to_string(),
                    Named::Stream(name) => name.to_string(),
                },
                idem: row.idem.clone(),
                ended: row
                    .ended
                    .clone()
                    .map(|ended| ended.map(drop).map_err(|(why, _)| why.class)),
            })
            .collect()
    }

    fn row(core: &Core, met: &Met) -> Row {
        Row {
            person: met.caller.person(),
            actor: met.caller.actor(),
            named: met.named.clone(),
            digest: met.digest,
            idem: met.idem.as_ref().map(|key| key.as_str().to_owned()),
            admitted: true,
            at: core.store.now(),
            ended: None,
        }
    }

    fn record(&self, core: &Core, met: &Met) -> Result<Recorded, GateRejection> {
        let mut rows = lock(&self.0);
        let row = Self::row(core, met);
        let of_its_key = |(at, it): (usize, &Row)| {
            let is_over = row.at.0.saturating_sub(it.at.0) >= IDEMPOTENCY_RETENTION_MS;
            let holds = !is_over || core.at_work.has(RecordId(at as u64));
            it.admitted && holds && it.person == row.person && it.idem == row.idem
        };
        let earlier = rows.iter().enumerate().position(of_its_key);
        let earlier = earlier.filter(|_| met.once);
        if let Some((at, it)) = earlier.and_then(|at| Some((at, rows.get(at)?))) {
            let record = RecordId(at as u64);
            if it.named != row.named || it.digest != row.digest {
                return Err(KEY_TAKEN.into());
            }
            return match &it.ended {
                None if core.at_work.has(record) => Err(STILL_AT_WORK.into()),
                None => Err(NOT_KNOWN.into()),
                Some(Err(_)) if it.actor != row.actor => Err(KEY_TAKEN.into()),
                Some(Err((why, read))) => {
                    Err(GateRejection::from(why.clone()).told_from(read.clone()))
                }
                Some(Ok(read)) => Ok(Recorded::Again(record, read.clone())),
            };
        }
        if met.is_forgotten(row.at) {
            return Err(NOT_KNOWN.into());
        }
        rows.push(row);
        // At work before anyone else can read the row.
        let record = RecordId(rows.len() as u64 - 1);
        Ok(Recorded::First(Some(core.at_work.begin(record))))
    }

    fn keep(&self, core: &Core, met: &Met, ended: Result<(), &Refusal>) {
        lock(&self.0).push(Row {
            admitted: ended.is_ok(),
            ended: Some(
                ended
                    .map(|()| ScopeSet::new())
                    .map_err(|why| (why.clone(), ScopeSet::new())),
            ),
            ..Self::row(core, met)
        });
    }

    fn finish(&self, record: RecordId, ended: Ended) {
        let at = usize::try_from(record.0).unwrap_or(usize::MAX);
        if let Some(row) = lock(&self.0).get_mut(at) {
            // Refused in the transaction it entered, it holds its key no
            // more.
            row.admitted = !ended.frees_key();
            row.ended = Some(match ended.refused {
                Some(why) => Err((why, ended.read)),
                None => Ok(ended.read),
            });
        }
    }
}

/// Lets every known person do whatever they ask, in their own athanor and
/// where they sit.
struct Allow {
    people: People,
    rights: Rights,
    decisions: Decisions,
    /// Who signs changes. Without one no change waits for a signature.
    signatures: Option<Signatures>,
    lines: Option<Mutex<VecDeque<LineAnswer>>>,
}

impl Allow {
    fn sits(&self, person: PersonId, thread: SharedThreadId) -> bool {
        lock(&self.rights.0).threads.sits(person, thread)
    }

    /// The steps before a signature is asked for.
    fn found(&self, met: &Met) -> Result<Found, Refusal> {
        let known = met
            .caller
            .person()
            .filter(|person| self.people.all().any(|it| it == *person));
        let person = known.ok_or(NOBODY)?;
        let found = Found {
            person,
            athanor: athanor_of(person),
            via: met.caller.standing(),
            through: None,
            standing: REV,
        };
        if lock(&self.rights.0).denied.contains(&person) {
            return Err(NOBODY.at(Stage::Whose));
        }
        match met.reach {
            Some(Reach::Shared(thread)) if !self.sits(person, thread) => {
                Err(NOT_SEATED.at(Stage::Where))
            }
            Some(Reach::Own | Reach::Shared(_) | Reach::Unscoped) | None => Ok(found),
        }
    }
}

const NOBODY: Refusal = Refusal::new(
    Class::Unauthenticated,
    Reason::new("not_signed_in"),
    "Sign in first.",
)
.at(Stage::Who);
const NOT_SEATED: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("not_found"),
    "There is nothing here.",
);
const NOT_SIGNED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("confirmation_used"),
    "This confirmation was already used.",
);

impl Judge for Allow {
    fn admit(
        &self,
        _core: &Core,
        _tx: &ReadTx<'_>,
        _decl: &'static OpDecl,
        met: &Met,
    ) -> Result<Found, Refusal> {
        self.found(met)
    }

    fn fresh<'a>(
        &'a self,
        core: &'a Arc<Core>,
        decl: &'static OpDecl,
        met: &'a Met,
        basis: &'a Basis,
        asked: Arguments<'a>,
    ) -> BoxFuture<'a, Result<(), GateRejection>> {
        let Some(signatures) = &self.signatures else {
            return Box::pin(async { Ok(()) });
        };
        Box::pin(async move {
            let found = &basis.found;
            // The very call that was signed for goes on, as in a home.
            if signatures.lets_on(found.person, met) {
                return Ok(());
            }
            // A card shows what a home's own does: what its owner makes of
            // the arguments beside them.
            let also = crate::handlers::shown_too(core, found, decl, asked)?;
            let (held, basis, members) = (core.clone(), basis.clone(), asked.0.clone());
            let first = core
                .store
                .read(move |tx| deck::defining(&held, tx, &basis, decl, Arguments(&members)));
            let asked = Content {
                args: asked,
                called: &crate::handlers::plainly(decl, asked),
                first: first.await?.said,
                also,
            };
            signatures.hold(found.person, decl, met, asked)
        })
    }

    fn open(
        &self,
        _core: &Core,
        _tx: &ReadTx<'_>,
        _decl: &'static StreamDecl,
        met: &Met,
    ) -> Result<Found, Refusal> {
        self.found(met)
    }

    fn watch(
        &self,
        core: &Core,
        person: PersonId,
        via: Option<StandingId>,
        thread: Option<SharedThreadId>,
    ) -> Token {
        let taken = self.rights.opened(person, thread);
        taken.or(&core.rights.of(person, via, thread))
    }

    fn record<'a>(
        &'a self,
        core: &'a Arc<Core>,
        met: &'a Met,
        _basis: &'a Basis,
        _footing: &'a Arc<Footing>,
    ) -> BoxFuture<'a, Result<Recorded, GateRejection>> {
        let recorded = self.decisions.record(core, met);
        Box::pin(async { recorded })
    }

    fn keep<'a>(
        &'a self,
        core: &'a Arc<Core>,
        met: &'a Met,
        ended: Result<Option<CameTo>, &'a Refusal>,
    ) -> BoxFuture<'a, ()> {
        self.decisions.keep(core, met, ended.map(drop));
        Box::pin(async {})
    }

    /// Every call that is let in has its row here.
    fn unsaid(&self, _core: &Arc<Core>, _met: &Met) -> Option<Unsaid> {
        None
    }

    fn finish<'a>(
        &'a self,
        _core: &'a Arc<Core>,
        record: RecordId,
        _lane: Lane,
        ended: Ended,
    ) -> BoxFuture<'a, ()> {
        self.decisions.finish(record, ended);
        Box::pin(async {})
    }

    fn whose(
        &self,
        _rows: &Rows<'_, '_>,
        person: PersonId,
        via: Option<StandingId>,
    ) -> Result<Found, Refusal> {
        let known = self.people.all().any(|it| it == person);
        if !known || lock(&self.rights.0).denied.contains(&person) {
            return Err(NOBODY.at(Stage::Whose));
        }
        Ok(Found {
            person,
            athanor: athanor_of(person),
            via,
            through: None,
            standing: REV,
        })
    }

    fn may_go_on(
        &self,
        rows: &Rows<'_, '_>,
        person: PersonId,
        via: Option<StandingId>,
        record: Seq,
    ) -> Result<GoOn, Refusal> {
        let is_over = via.is_some_and(|via| {
            let taken = lock(&self.rights.0);
            taken
                .standings
                .get(&via)
                .is_some_and(standings::Stood::is_over)
        });
        let found = if is_over {
            Err(NOBODY.at(Stage::Whose))
        } else {
            self.whose(rows, person, via)
        };
        crate::live::go_on(found, rows, person, via, record)
    }

    /// The one of `people()` who does, and nothing that stands for them.
    fn administers(&self, _rows: &Rows<'_, '_>, found: &Found) -> Result<bool, Refusal> {
        Ok(found.person == self.people.administrator && found.via.is_none())
    }

    fn stands(&self, rows: &Rows<'_, '_>, basis: &Basis) -> Result<StandingRev, Refusal> {
        let found = &basis.found;
        if !basis.reduces {
            crate::people::unpaused(rows, found.person, found.via)?;
        }
        if lock(&self.rights.0).denied.contains(&found.person) {
            Err(NOBODY.at(Stage::Whose))
        } else {
            Ok(found.standing)
        }
    }
}

/// A credential no teller sealed, as one is handed to the teller: of
/// `athanor`, bound to `destination`, or to one address where a test names
/// none, and to go in `placement`.
fn attachable(
    core: &Core,
    athanor: AthanorId,
    entry: EntryId,
    kind: CredentialKind,
    destination: Option<Destination>,
    placement: Option<Placement>,
) -> Attachable {
    let anywhere = || Destination {
        hosts: vec![HostPattern::parse("registry.example").expect("a host's name")],
        scheme: Scheme::Https,
        port: 443,
        methods: vec![Method::Get],
        paths: Vec::new(),
    };
    Attachable {
        generation: core.store.generation(),
        bound: Digest::of(b"as it stands"),
        binding: Binding {
            home: core.store.home(),
            athanor,
            entry,
            revision: 1,
            kind,
            destination: destination.unwrap_or_else(anywhere),
            placement,
            disclosable: false,
            oauth: None,
        },
        envelope: Envelope("test".to_owned()),
        ends_by: None,
    }
}

/// Permission for `line`. A credential it names is one no teller sealed, and
/// a secret's is one its person lets code see.
fn allow(core: &Core, line: Line) -> Allowed {
    let person = line.by.person().unwrap_or_else(|| people().administrator);
    let held = |destination, placement| {
        let (athanor, entry) = (athanor_of(person), EntryId::mint(1, [1; 10]));
        let kind = CredentialKind::ApiKey;
        attachable(core, athanor, entry, kind, destination, placement)
    };
    let mut allowed = Allowed {
        line: line.digest,
        credential: None,
        lent: None,
        disclosure: None,
    };
    match line.kind {
        LineKind::Credential {
            destination,
            placement,
            ..
        } => {
            allowed.credential = Some(Box::new(held(Some(destination), Some(placement))));
        }
        LineKind::Secret { field, to, .. } => {
            let mut held = held(None, None);
            held.binding.disclosable = true;
            allowed.disclosure = Some(Box::new(Disclosure::unrecorded(held, field, to)));
        }
        LineKind::Http { .. }
        | LineKind::Storage { .. }
        | LineKind::Move { .. }
        | LineKind::Operation { .. }
        | LineKind::Ask { .. }
        | LineKind::Tool { .. }
        | LineKind::Aloud { .. } => {}
    }
    allowed
}

/// Refuses everything, always so.
struct Refuse {
    why: Refusal,
    decisions: Decisions,
}

impl Judge for Refuse {
    fn admit(
        &self,
        _core: &Core,
        _tx: &ReadTx<'_>,
        _decl: &'static OpDecl,
        _met: &Met,
    ) -> Result<Found, Refusal> {
        Err(self.why.clone())
    }

    fn fresh<'a>(
        &'a self,
        _core: &'a Arc<Core>,
        _decl: &'static OpDecl,
        _met: &'a Met,
        _basis: &'a Basis,
        _asked: Arguments<'a>,
    ) -> BoxFuture<'a, Result<(), GateRejection>> {
        Box::pin(async { Err(self.why.clone().into()) })
    }

    fn open(
        &self,
        _core: &Core,
        _tx: &ReadTx<'_>,
        _decl: &'static StreamDecl,
        _met: &Met,
    ) -> Result<Found, Refusal> {
        Err(self.why.clone())
    }

    /// Nobody has a right here that could end.
    fn watch(
        &self,
        _core: &Core,
        _person: PersonId,
        _via: Option<StandingId>,
        _thread: Option<SharedThreadId>,
    ) -> Token {
        Token::default()
    }

    fn record<'a>(
        &'a self,
        core: &'a Arc<Core>,
        met: &'a Met,
        _basis: &'a Basis,
        _footing: &'a Arc<Footing>,
    ) -> BoxFuture<'a, Result<Recorded, GateRejection>> {
        let recorded = self.decisions.record(core, met);
        Box::pin(async { recorded })
    }

    fn keep<'a>(
        &'a self,
        core: &'a Arc<Core>,
        met: &'a Met,
        ended: Result<Option<CameTo>, &'a Refusal>,
    ) -> BoxFuture<'a, ()> {
        self.decisions.keep(core, met, ended.map(drop));
        Box::pin(async {})
    }

    /// Every call that is let in has its row here.
    fn unsaid(&self, _core: &Arc<Core>, _met: &Met) -> Option<Unsaid> {
        None
    }

    fn finish<'a>(
        &'a self,
        _core: &'a Arc<Core>,
        record: RecordId,
        _lane: Lane,
        ended: Ended,
    ) -> BoxFuture<'a, ()> {
        self.decisions.finish(record, ended);
        Box::pin(async {})
    }

    fn whose(
        &self,
        _rows: &Rows<'_, '_>,
        _person: PersonId,
        _via: Option<StandingId>,
    ) -> Result<Found, Refusal> {
        Err(self.why.clone())
    }

    fn may_go_on(
        &self,
        _rows: &Rows<'_, '_>,
        _person: PersonId,
        _via: Option<StandingId>,
        _record: Seq,
    ) -> Result<GoOn, Refusal> {
        Err(self.why.clone())
    }

    fn administers(&self, _rows: &Rows<'_, '_>, _found: &Found) -> Result<bool, Refusal> {
        Err(self.why.clone())
    }

    fn stands(&self, _rows: &Rows<'_, '_>, _basis: &Basis) -> Result<StandingRev, Refusal> {
        Err(self.why.clone())
    }
}

/// A Sanctum whose Gate lets everyone of `people()` do what they ask, and
/// whose guarded calls are all allowed until a test scripts them. Each part
/// is a handle a test keeps to look or to act while the Gate is at work.
///
/// It reads none of Sanctum's rows but whether somebody waits until their
/// account is read again (`pauses`): what `deny`, `archive` and `stop` end is
/// told to whoever waits for it, and the Gate lets them in all the same.
/// `Rights::deny` has it refuse them too.
#[derive(Default)]
pub struct AllowGate {
    pub rights: Rights,
    pub decisions: Decisions,
    /// Given, every change of the confirmation table waits for a signature.
    pub signatures: Option<Signatures>,
    /// Given, guarded calls are answered so, in this order, and any past
    /// them refused.
    pub lines: Option<Vec<LineAnswer>>,
}

/// A Sanctum whose Gate refuses everyone, as told.
pub struct RefuseGate(pub Refusal);

/// One admitted call, and the Sanctum it is good in.
pub struct Admittance<O: Operation> {
    pub sanctum: Sanctum,
    pub call: Admitted<O>,
}

/// A Gate that lets everyone of `people()` in and answers guarded calls as
/// `script` says, in its order: allowed, asked on a card, or refused. Any
/// past the script are refused. A card it raised is settled on a test's cue
/// (`settle`).
pub fn lines(script: impl IntoIterator<Item = LineAnswer>) -> AllowGate {
    AllowGate {
        lines: Some(script.into_iter().collect()),
        ..AllowGate::default()
    }
}

/// Says that nobody answered the card a scripted line raised for `person`, as
/// they are told whose card ran out.
pub async fn runs_out(sanctum: &Sanctum, person: PersonId, card: CardId) {
    let (allowed, gone) = (false, false);
    let said = crate::CardSettled {
        card,
        allowed,
        gone,
        expired: true,
    };
    owes(sanctum, athanor_of(person), said).await;
}

/// Settles the card a scripted line raised for `person`: whoever asked is
/// owed the record of it, as they are when a home's own card is answered.
pub async fn settle(sanctum: &Sanctum, person: PersonId, card: CardId, allowed: bool) {
    let gone = false;
    let said = crate::CardSettled {
        card,
        allowed,
        gone,
        expired: false,
    };
    owes(sanctum, athanor_of(person), said).await;
}

/// Tells whoever asked `person` on `card` that the credential it was for is no
/// more, in a home that keeps them.
pub async fn credential_gone(sanctum: &Sanctum, person: PersonId, card: CardId) {
    let (allowed, gone) = (false, true);
    let said = crate::CardSettled {
        card,
        allowed,
        gone,
        expired: false,
    };
    owes(sanctum, athanor_kept(sanctum, person).await, said).await;
}

/// Owes whoever asked in `athanor` the record that says `said` of a card.
async fn owes(sanctum: &Sanctum, athanor: AthanorId, said: crate::CardSettled) {
    let core = sanctum.core.clone();
    let settled = sanctum.core.store.write(Lane::Normal, move |tx| {
        let record = arca::OutboxRecord {
            kind: crate::CARD_SETTLED,
            source_id: said.card.to_string(),
            source_revision: Revision(1),
            payload: serde_json::to_value(said).map_err(|_| arca::StoreError::Internal)?,
        };
        core.rows_mut(tx).emit(athanor, record)
    });
    settled.await.expect("the card's record is written");
}

impl AllowGate {
    pub fn sanctum(self, parts: Parts) -> Sanctum {
        parts.assemble(self.judge())
    }

    /// The same over `base`, for a home that is kept in a folder.
    pub fn over(self, base: Foundation, parts: Parts) -> Sanctum {
        Sanctum::assemble(base, self.judge(), parts.ports())
    }

    fn judge(self) -> Box<dyn Judge> {
        let lines = self.lines.map(|lines| Mutex::new(lines.into()));
        Box::new(Allow {
            people: people(),
            rights: self.rights,
            decisions: self.decisions,
            signatures: self.signatures,
            lines,
        })
    }

    /// One admitted call of `O` by `caller`, in a home of its own. An attempt
    /// or a step that calls is open in it.
    pub async fn admit<O: Operation>(caller: &Caller, args: &O::Args) -> Admittance<O>
    where
        O::Args: serde::Serialize,
    {
        let fences = Fences::default();
        if let (Some(person), Some(execution)) = (caller.person(), caller.execution()) {
            fences.open(person, execution);
        }
        let sanctum = Self::default().sanctum(Parts {
            catalog: Catalog::default().with::<O>(),
            fences: Arc::new(fences),
            ..Parts::default()
        });
        let raw = RawCall::of(args).expect("a test's arguments are written");
        let admitted = sanctum.gate().admit(caller, raw).await;
        let call = admitted.unwrap_or_else(|why| panic!("{}: {why}", O::NAME));
        Admittance { sanctum, call }
    }
}

impl RefuseGate {
    pub fn sanctum(self, parts: Parts) -> Sanctum {
        parts.assemble(Box::new(Refuse {
            why: self.0,
            decisions: Decisions::default(),
        }))
    }
}

/// A Sanctum whose Gate decides as a home's does, by its own rows: who
/// signed in, what they confirmed, which cards they answered. The rows are
/// those of a home of `Parts::domains`, in memory.
pub struct LiveGate;

impl LiveGate {
    pub fn sanctum(self, parts: Parts) -> Sanctum {
        parts.assemble(Box::new(Live))
    }
}

/// Every decision `sanctum` keeps, in order.
pub async fn decided(sanctum: &Sanctum) -> Vec<Written> {
    let core = sanctum.core.clone();
    let read = sanctum.core.store.read(move |tx| {
        let rows = core.rows(tx);
        let mut written = Vec::new();
        for id in 1..=rows.last_decision(None)?.unwrap_or_default() {
            let Some(row) = rows.decision(id)? else {
                continue;
            };
            let refused = row.refusal.as_deref().map(|text| {
                let refusal: Result<Refusal, _> = serde_json::from_str(text);
                refusal.map_or(Class::Internal, |refusal| refusal.class)
            });
            written.push(Written {
                named: row.named,
                idem: row.idem,
                ended: row.ended_at.map(|_| refused.map_or(Ok(()), Err)),
            });
        }
        Ok::<_, Refusal>(written)
    });
    read.await.expect("the decisions are read")
}

/// The home lets `person` in no more: what an administrator's denial does
/// to their row, and to what they opened or started, with the record of it.
pub async fn deny(sanctum: &Sanctum, person: PersonId) {
    let core = sanctum.core.clone();
    let denied = sanctum.core.store.write(Lane::Control, move |tx| {
        let rows = core.rows_mut(tx);
        if let Some(mut row) = rows.person(person)? {
            row.admitted = false;
            row.rev += 1;
            rows.set_person(&row)?;
            if let Some(athanor) = rows.athanor_of(person)? {
                crate::door::place_changed(&rows, &row, athanor.id, StandingChange::Suspended)?;
            }
        }
        core.rights.end_person(tx, person);
        Ok::<_, Refusal>(())
    });
    denied.await.expect("the person's row is written");
}

/// The home lets `person` in again, as an administrator's change does to
/// their row, with the record of it. What was denied them meanwhile stays so.
pub async fn readmit(sanctum: &Sanctum, person: PersonId) {
    let core = sanctum.core.clone();
    let let_in = sanctum.core.store.write(Lane::Control, move |tx| {
        let rows = core.rows_mut(tx);
        if let Some(mut row) = rows.person(person)? {
            row.admitted = true;
            row.rev += 1;
            rows.set_person(&row)?;
            if let Some(athanor) = rows.athanor_of(person)? {
                crate::door::place_changed(&rows, &row, athanor.id, StandingChange::Reenabled)?;
            }
        }
        Ok::<_, Refusal>(())
    });
    let_in.await.expect("the person's row is written");
}

/// The athanor of `person` as a home's own rows have it.
pub async fn athanor_kept(sanctum: &Sanctum, person: PersonId) -> AthanorId {
    let core = sanctum.core.clone();
    let read = sanctum.core.store.read(move |tx| {
        let athanor = core.rows(tx).athanor_of(person)?.ok_or(ABSENT)?;
        Ok::<_, Refusal>(athanor.id)
    });
    read.await.expect("the person has an athanor")
}

/// Changes a row in `tx` that is nobody's, in the place of what a call's owner
/// changes there.
pub fn changes(sanctum: &Sanctum, tx: &WriteTx<'_>) -> Result<(), Refusal> {
    sanctum.core.rows_mut(tx).skip_decision()?;
    Ok(())
}

/// The home lets `person` in no more from here on in `tx`: all of what the
/// door ends when it removes someone.
pub fn departs(sanctum: &Sanctum, tx: &WriteTx<'_>, person: PersonId) -> Result<(), Refusal> {
    crate::door::depart(&sanctum.core, tx, person)
}

/// `person` administers the home from here on in `tx`, or does no more.
pub fn administers(
    sanctum: &Sanctum,
    tx: &WriteTx<'_>,
    person: PersonId,
    administers: bool,
) -> Result<(), Refusal> {
    let row = sanctum.core.rows(tx).person(person)?.ok_or(NOBODY)?;
    crate::door::administers(&sanctum.core, tx, &row.account, administers).map(drop)
}

/// `person`'s athanor is archived, as it is when they are denied and when
/// they leave.
pub async fn archive(sanctum: &Sanctum, person: PersonId) {
    let core = sanctum.core.clone();
    let archived = sanctum.core.store.write(Lane::Control, move |tx| {
        let rows = core.rows_mut(tx);
        if let Some(mut row) = rows.athanor_of(person)? {
            row.state = AthanorState::Archived;
            row.archived_at = Some(tx.now().0);
            row.rev += 1;
            rows.set_athanor(&row)?;
        }
        core.rights.end_person(tx, person);
        Ok::<_, Refusal>(())
    });
    archived.await.expect("the athanor's row is written");
}

/// `standing` acts no more: paused, or revoked when it is `for_good`. What
/// it opened or started ends, and the record of it is owed.
pub async fn stop(sanctum: &Sanctum, standing: StandingId, for_good: bool) {
    let core = sanctum.core.clone();
    let stopped = sanctum.core.store.write(Lane::Control, move |tx| {
        let rows = core.rows_mut(tx);
        let turn = if for_good {
            Turn::Revoke
        } else {
            Turn::Suspend(PAUSED)
        };
        match rows.standing(standing)? {
            Some(row) => crate::standings::change(&core, tx, row, turn),
            None => {
                core.rights.end_standing(tx, standing);
                Ok(())
            }
        }
    });
    stopped.await.expect("the standing's row is written");
}

/// Hands the consumer that erases what is being erased the next record it is
/// owed.
pub async fn erase(sanctum: &Sanctum) -> Result<Delivery, arca::StoreError> {
    let consumer = Arc::new(crate::purge::Purge {
        core: sanctum.core.clone(),
    });
    sanctum.core.store.deliver(&consumer).await
}

/// Has that consumer give up on the next record it is owed.
pub async fn gives_up_erasing(sanctum: &Sanctum) -> prima::Seq {
    arca::testkit::gives_up::<crate::purge::Purge>(&sanctum.core.store).await
}

/// Begins erasing `person`'s athanor, whoever they are.
pub async fn purging(sanctum: &Sanctum, person: PersonId) {
    let core = sanctum.core.clone();
    let begun = sanctum.core.store.write(Lane::Control, move |tx| {
        let rows = core.rows_mut(tx);
        match rows.athanor_of(person)? {
            Some(athanor) => crate::purge::begin(&rows, athanor),
            None => Ok(()),
        }
    });
    begun.await.expect("the athanor's row is written");
}

/// `person`'s athanor has been archived since `at`: as long as a home keeps
/// one before it may be erased, where a test says so.
pub async fn archived_since(sanctum: &Sanctum, person: PersonId, at: u64) {
    let core = sanctum.core.clone();
    let written = sanctum.core.store.write(Lane::Control, move |tx| {
        let rows = core.rows_mut(tx);
        if let Some(mut row) = rows.athanor_of(person)? {
            row.archived_at = Some(at);
            rows.set_athanor(&row)?;
        }
        Ok::<_, Refusal>(())
    });
    written.await.expect("the athanor's row is written");
}

/// A reading of `person`'s whole account `log` reaches the home now, however
/// long ago it was asked for. It answers how far the home has read after.
pub async fn reading_arrives(sanctum: &Sanctum, person: PersonId, log: &[String]) -> u64 {
    reading_of(sanctum, person, log, sanctum.core.store.now()).await
}

/// The same of a reading that was asked for at `at`.
pub async fn reading_of(sanctum: &Sanctum, person: PersonId, log: &[String], at: WallTime) -> u64 {
    let arrived = crate::people::arrives(&sanctum.core, person, log, at).await;
    arrived.expect("the log is one of the account's")
}

/// Reads `account`, `person`'s, for whoever is at `origin`, and keeps what
/// that comes to.
pub async fn reads(
    sanctum: &Sanctum,
    person: PersonId,
    account: &str,
    origin: &str,
) -> Result<(), Refusal> {
    let home = Home::parse(origin).expect("the address of a home");
    crate::people::reads(&sanctum.core, person, account, &home).await
}

/// Closes `account` in `tx`, as its directory says it is.
pub fn closes_account(sanctum: &Sanctum, tx: &WriteTx<'_>, account: &str) -> Result<(), Refusal> {
    crate::people::close(&sanctum.core, tx, account)
}

/// When the home last read `person`'s account.
pub async fn read_at(sanctum: &Sanctum, person: PersonId) -> WallTime {
    let core = sanctum.core.clone();
    let read = sanctum.core.store.read(move |tx| {
        let row = core.rows(tx).person(person)?;
        Ok::<_, Refusal>(row.map(|row| WallTime(row.read_at)))
    });
    let read = read.await.expect("the person's row is read");
    read.expect("the home knows them")
}

/// Reads once the log of every account a session or a device goes on for.
pub async fn follow_all(sanctum: &Sanctum) {
    let followed = crate::people::follow_all(&sanctum.core).await;
    followed.expect("the accounts are looked for");
}

/// The accounts of those the home follows by now, in the order of their ids.
pub async fn followed(sanctum: &Sanctum) -> Vec<String> {
    let core = sanctum.core.clone();
    let here = sanctum.core.store.read(move |tx| {
        let here = core.rows(tx).people_here(tx.now().0);
        here.map_err(Refusal::from)
    });
    let here = here.await.expect("the people are looked for").into_iter();
    here.map(|person| person.account).collect()
}

/// Has `person` be someone the home follows from here on: theirs is a
/// session that goes on, opened as no door opens one.
pub async fn comes(sanctum: &Sanctum, person: PersonId) {
    let core = sanctum.core.clone();
    let opened = sanctum.core.store.write(Lane::Normal, move |tx| {
        let (now, of) = (tx.now().0, Digest::of(person.to_string().as_bytes()));
        let mut drawn = [0; 10];
        drawn.copy_from_slice(&of.as_bytes()[..10]);
        core.rows_mut(tx).add_session(&crate::rows::SessionRow {
            id: SessionId::mint(now, drawn),
            token: of,
            person,
            address: "http://localhost".to_owned(),
            signer: of,
            ingress: Ingress::Loopback,
            device: None,
            opened_at: now,
            expires_at: now + 365 * 24 * 60 * 60 * 1_000,
            at_latest: None,
            ended: false,
        })?;
        Ok::<_, Refusal>(())
    });
    opened.await.expect("the session is written");
}

/// Ends every session of `person`: the home follows them no more.
pub async fn goes(sanctum: &Sanctum, person: PersonId) {
    let core = sanctum.core.clone();
    let ended = sanctum.core.store.write(Lane::Control, move |tx| {
        crate::people::end_sessions(&core, tx, person)
    });
    ended.await.expect("the sessions are ended");
}

/// Looks once for the names that are due, as the home does by itself.
pub async fn reads_names(sanctum: &Sanctum) {
    let looked = crate::names::look(&sanctum.core).await;
    looked.expect("the names are looked for");
}

/// Follows those logs as an open home does, until it is dropped.
pub async fn follows(sanctum: &Sanctum) {
    let (_open, token) = Token::new();
    crate::people::follows(sanctum.core.clone(), token).await;
}

/// Looks once for the shared threads that were kept long enough, and says
/// how many it began to erase.
pub async fn sweep(sanctum: &Sanctum) -> usize {
    let swept = crate::purge::sweep(&sanctum.core).await;
    swept.expect("the threads are looked for")
}

/// Tells the home's witness of what was taken away, as an open home does, until
/// it has all of it or does not answer, and says which.
pub async fn tells(sanctum: &Sanctum) -> bool {
    let reductions = Arc::new(Reductions(sanctum.core.clone()));
    loop {
        match reductions.once().await {
            Next::Again => {}
            Next::Wait => return true,
            Next::Later | Next::Over => return false,
        }
    }
}

/// Looks once for the decisions that were kept long enough, and says how many
/// it dropped.
pub async fn forget(sanctum: &Sanctum) -> usize {
    let dropped = crate::purge::forget(&sanctum.core, &Token::default()).await;
    dropped.expect("the decisions are looked for")
}

/// Writes down what was only counted, as an open home does every hour, and says
/// how many rows that made.
pub async fn tallied(sanctum: &Sanctum) -> usize {
    let written = sweeps_tallies(sanctum).await;
    written.expect("what was counted is written")
}

/// The same, or why it is not written yet.
pub async fn sweeps_tallies(sanctum: &Sanctum) -> Result<usize, Refusal> {
    crate::tally::write(&sanctum.core, Lane::Audit).await
}

/// Does what an open home does every hour until `token` says that it closes,
/// and then what it does last. It says how that ended.
pub async fn sweeps_until(sanctum: &Sanctum, token: Token) -> Exit {
    crate::purge::sweeps(sanctum.core.clone(), token).await
}

/// Ends each card at its time, as an open home does, until `token` says that it
/// closes.
pub async fn ends_cards(sanctum: &Sanctum, token: Token) -> Exit {
    crate::overdue::watches(sanctum.core.clone(), token).await
}

/// The last of that alone.
pub async fn sweeps_last(sanctum: &Sanctum) -> Exit {
    let (closes, token) = Token::new();
    closes.cancel();
    sweeps_until(sanctum, token).await
}

/// What a test's Sanctum is given. Each part does nothing until the test
/// puts its own in its place.
pub struct Parts {
    /// The usual one, until a test has more than that.
    pub home: prima::HomeId,
    pub clock: Clock,
    /// The domains whose tables the test's home has beside Sanctum's own, in
    /// layer order.
    pub domains: Vec<DomainSpec>,
    /// Sanctum's own operations and streams, until a test adds its crate's
    /// (`ops::declare`).
    pub catalog: Catalog,
    pub handlers: Arc<dyn Handlers>,
    /// No attempt and no step is open, until a test gives its own.
    pub fences: Arc<dyn ExecutionFences>,
    pub entries: Arc<dyn EntryFacts>,
    pub tools: Arc<dyn ToolProxy>,
    /// Every change shows its arguments alone, until a test gives its
    /// crate's.
    pub definitions: Arc<dyn Definitions>,
    pub directory: Arc<dyn DirectoryTransport>,
    /// The usual, until a test says another.
    pub freshness: Freshness,
    pub custody: Custody,
    /// Every platform has a bridge, which needs nothing of a token until a
    /// test says what.
    pub chats: Chats,
    /// How the home is reached: nobody is told a way to one of a test's, where
    /// that says none.
    pub ways: Opened,
    /// One that answers at once, until a test says otherwise.
    pub witness: Arc<dyn Witness>,
    pub tasks: Arc<dyn Tasks>,
}

impl Default for Parts {
    fn default() -> Self {
        Self {
            home: arca::testkit::home(),
            clock: clock(),
            domains: Vec::new(),
            catalog: crate::ops::declare(Catalog::default()),
            handlers: Arc::new(Nothing),
            fences: Arc::new(Fences::default()),
            entries: Arc::new(Nothing),
            tools: Arc::new(Nothing),
            definitions: Arc::new(Nothing),
            directory: Arc::new(Nothing),
            freshness: Freshness::default(),
            custody: FakeCustody::default().custody(),
            chats: Platform::ALL.map(|platform| (platform, Vec::new())).into(),
            ways: Opened::default(),
            witness: Arc::new(FakeWitness::default()),
            tasks: Arc::new(Inline::default()),
        }
    }
}

impl Parts {
    /// The same parts for a home that has these domains' tables too: a
    /// crate above Sanctum names its own, and those of the crates below it.
    pub fn with_domains(mut self, domains: &[DomainSpec]) -> Self {
        self.domains.extend(domains);
        self
    }

    /// Every domain of the test's home, as it is opened with them: Sanctum's
    /// own first.
    pub fn domains(&self) -> Vec<DomainSpec> {
        let own = [crate::DOMAIN].into_iter();
        own.chain(self.domains.iter().copied()).collect()
    }

    /// The ports alone, for a test that opens a real `Foundation`.
    pub fn ports(self) -> Ports {
        Ports {
            catalog: self.catalog,
            fences: self.fences,
            entries: self.entries,
            tools: self.tools,
            definitions: self.definitions,
            handlers: self.handlers,
            directory: self.directory,
            freshness: self.freshness,
            custody: self.custody,
            chats: self.chats,
            ways: self.ways,
            witness: self.witness,
            tasks: self.tasks,
        }
    }

    fn assemble(self, judge: Box<dyn Judge>) -> Sanctum {
        let opening = opening_of(self.home, &self.clock, &self.domains());
        let base = Foundation::new(opening.store, opening.cap);
        Sanctum::assemble(base, judge, self.ports())
    }
}

/// A part of the home that is not there.
pub struct Nothing;

const ABSENT: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("not_in_this_test"),
    "There is nothing here.",
);

impl Handlers for Nothing {
    fn call(&self, _call: Dispatch) -> BoxFuture<'_, Outcome> {
        Box::pin(async { Err(ABSENT.into()) })
    }

    fn subscribe(&self, _subscribe: Subscribe) -> BoxFuture<'_, Result<Subscription, Refusal>> {
        Box::pin(async { Err(ABSENT) })
    }
}

impl EntryFacts for Nothing {
    fn in_use(
        &self,
        _rows: &arca::AthanorRead<'_, '_>,
        _entry: &EntryRef,
    ) -> Result<Option<crate::cards::Code>, Refusal> {
        Ok(None)
    }

    fn makers(
        &self,
        _rows: &arca::AthanorRead<'_, '_>,
        _entry: &EntryRef,
    ) -> Result<Vec<(Digest, String)>, Refusal> {
        Ok(Vec::new())
    }
}

impl ToolProxy for Nothing {
    fn tool(
        &self,
        _rows: &arca::AthanorRead<'_, '_>,
        _server: &str,
        _tool: &str,
    ) -> Result<Option<ToolFacts>, Refusal> {
        Ok(None)
    }
}

impl Definitions for Nothing {
    fn shows(
        &self,
        _rows: &arca::AthanorRead<'_, '_>,
        _operation: &OpName,
        _args: &str,
        _credentials: &Credentials<'_>,
    ) -> Result<Defining, Refusal> {
        Ok(Defining::default())
    }
}

impl DirectoryTransport for Nothing {
    fn log(&self, _account: &str, _from: u64) -> BoxFuture<'_, Result<Logged, Refusal>> {
        Box::pin(async { Err(ABSENT) })
    }

    fn name(&self, _account: &str) -> BoxFuture<'_, Result<Naming, Refusal>> {
        Box::pin(async { Err(ABSENT) })
    }
}

const NOT_ITS_OWN: Refusal = Refusal::new(
    Class::NotOwner,
    Reason::new("witness_refused"),
    "The witness is another home's.",
);

/// A witness that keeps what it is told in memory, and says nothing or that
/// this home is none of its own while a test has it do so.
#[derive(Default)]
pub struct FakeWitness {
    kept: Mutex<Option<Mark>>,
    told: Mutex<Vec<Mark>>,
    fails: Mutex<Option<Refusal>>,
}

impl FakeWitness {
    /// One that has `mark` already, as an opening leaves it.
    pub fn having(mark: Mark) -> Self {
        Self {
            kept: Mutex::new(Some(mark)),
            ..Self::default()
        }
    }

    pub fn is_silent(&self) {
        *self.fails.lock().unwrap() = Some(ABSENT);
    }

    pub fn refuses(&self) {
        *self.fails.lock().unwrap() = Some(NOT_ITS_OWN);
    }

    pub fn answers(&self) {
        *self.fails.lock().unwrap() = None;
    }

    /// Everything it was told, whether or not it answered.
    pub fn told(&self) -> Vec<Mark> {
        self.told.lock().unwrap().clone()
    }
}

impl Witness for FakeWitness {
    fn kept(&self) -> Option<Mark> {
        *self.kept.lock().unwrap()
    }

    fn keeps(&self, mark: Mark) -> BoxFuture<'_, Result<Mark, Refusal>> {
        self.told.lock().unwrap().push(mark);
        let answer = if let Some(why) = self.fails.lock().unwrap().clone() {
            Err(why)
        } else {
            let mut kept = self.kept.lock().unwrap();
            let has = kept.map_or(mark, |kept| kept.furthest(mark));
            Ok(*kept.insert(has))
        };
        Box::pin(async { answer })
    }
}

/// No ceiling on anyone.
pub struct NoQuota;

impl Quota for NoQuota {
    fn ceiling(&self, _payer: AthanorId) -> BoxFuture<'_, Result<StorageCeiling, Refusal>> {
        Box::pin(async { Ok(CapacityCeiling::Unlimited.into()) })
    }
}

/// Work a test was handed. It starts none of it: a test takes what it wants
/// and awaits it.
#[derive(Default)]
pub struct Inline {
    effects: Mutex<VecDeque<(&'static str, BoxFuture<'static, ()>)>>,
    running: Mutex<Vec<(&'static str, Canceller, BoxFuture<'static, Exit>)>>,
}

impl Inline {
    /// Awaits every effect started so far, and those they start, and
    /// answers their names.
    pub async fn settle(&self) -> Vec<&'static str> {
        let mut done = Vec::new();
        loop {
            let next = self
                .effects
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .pop_front();
            let Some((name, work)) = next else {
                return done;
            };
            work.await;
            done.push(name);
        }
    }

    /// Takes the long-lived work started as `name`, and what cancels it.
    pub fn take(&self, name: &str) -> Option<(Canceller, BoxFuture<'static, Exit>)> {
        let mut running = self.running.lock().unwrap_or_else(PoisonError::into_inner);
        let at = running.iter().position(|(started, ..)| *started == name)?;
        let (_, canceller, work) = running.remove(at);
        Some((canceller, work))
    }
}

impl Tasks for Inline {
    fn effect(&self, name: &'static str, work: BoxFuture<'static, ()>) {
        self.effects
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push_back((name, work));
    }

    /// At once: whoever starts it waits for what it comes to.
    fn computes(&self, _name: &'static str, work: Computing) {
        work();
    }

    fn run(&self, name: &'static str, work: Work) {
        let (canceller, token) = Token::new();
        let work = work(token);
        let mut running = self.running.lock().unwrap_or_else(PoisonError::into_inner);
        running.push((name, canceller, work));
    }
}

/// A teller that holds no key. It answers each job from its script, in
/// order, and remembers what it was asked. It proves nothing about custody.
///
/// Every frame crosses as the socket's do: written, read back and passed
/// through both ends' `Exchange`. A script the wire has no place for is
/// answered as a teller that broke it.
#[derive(Clone, Default)]
pub struct FakeCustody {
    script: Arc<Mutex<VecDeque<Scripted>>>,
    asked: Arc<Mutex<Vec<Asked>>>,
    heard: Arc<Mutex<Vec<Frame>>>,
    /// What each body that is next asked about is said to be, in order.
    /// One past them is signed.
    signed: Arc<Mutex<VecDeque<Result<bool, Refusal>>>>,
    /// What it says of the key that answers for the home. Else that it does, for
    /// a day from when every test's home begins.
    vouches: Arc<Mutex<Option<Vouches>>>,
}

type Vouches = Box<dyn FnMut(&Job) -> Result<Answer, Refusal> + Send>;

/// A job, and the body that came behind it.
pub type Asked = (Job, Vec<u8>);

enum Scripted {
    Answers(Result<Answer, Refusal>, Vec<Vec<u8>>),
    /// What its job says decides the answer.
    Goes(Goes, Vec<Vec<u8>>),
    /// Never answered, or only so far.
    Stalls(Option<(Answer, Vec<Vec<u8>>)>, LetGo),
}

type Goes = Box<dyn FnOnce(&Job) -> Answer + Send>;

/// Kept by a job whose end never comes, and says when whoever asked it has
/// let go of it.
struct LetGo(Canceller);

impl Drop for LetGo {
    fn drop(&mut self) {
        self.0.cancel();
    }
}

/// What a script has behind an answer: these pieces, and then the end, or
/// nothing more for as long as it is held.
struct Played {
    wire: Wire,
    pieces: VecDeque<Vec<u8>>,
    /// The most bytes of them its job lets through, as the teller does.
    left: u64,
    held: Option<LetGo>,
    /// What is to be masked. All of it is taken before the end is said.
    raw: Option<Source<Raw>>,
    heard: Arc<Mutex<Vec<Frame>>>,
}

impl Played {
    /// Hears one frame of what the home says once it was answered.
    fn hear(&mut self, frame: Frame) -> Result<(), Refusal> {
        let heard = match frame {
            Frame::Data(bytes) => Frame::Data(
                self.wire
                    .data(End::Home, &bytes)
                    .map_err(|_| NOT_ITS_ANSWER)?,
            ),
            flow @ Frame::Control(_) => self
                .wire
                .cross(End::Home, flow)
                .map_err(|_| NOT_ITS_ANSWER)?,
        };
        lock(&self.heard).push(heard);
        Ok(())
    }

    async fn piece(&mut self) -> Result<Option<Vec<u8>>, Refusal> {
        if self.wire.home.done() {
            return Ok(None);
        }
        if let Some(piece) = self.pieces.pop_front() {
            let Some(left) = self.left.checked_sub(piece.len() as u64) else {
                let (why, sent) = (TellerRefusal::TooLarge, true);
                let refused = Answer::Refused { why, sent };
                let ended = self.wire.cross(End::Teller, refused.into());
                return ended
                    .map_err(|_| NOT_ITS_ANSWER)
                    .and(Err(refusal(why, sent)));
            };
            self.left = left;
            let read = self.wire.data(End::Teller, &piece);
            return read.map(Some).map_err(|_| NOT_ITS_ANSWER);
        }
        if self.held.is_some() {
            std::future::pending::<()>().await;
        }
        while let Some(raw) = &mut self.raw {
            let frame = match raw.next().await {
                Some(Raw::Data(bytes)) => Frame::Data(bytes),
                Some(Raw::Cut) => Flow::Cut.into(),
                None => Flow::End.into(),
            };
            if matches!(frame, Frame::Control(_)) {
                self.raw = None;
            }
            self.hear(frame)?;
        }
        let end = self.wire.cross(End::Teller, Flow::End.into());
        end.map(|_| None).map_err(|_| NOT_ITS_ANSWER)
    }
}

impl Rest for Played {
    fn next(&mut self) -> BoxFuture<'_, Option<Result<Vec<u8>, Refusal>>> {
        Box::pin(async { self.piece().await.transpose() })
    }

    fn say(&mut self, said: Said) -> BoxFuture<'_, Result<(), Refusal>> {
        let frame = match said {
            Said::Data(bytes) => Frame::Data(bytes),
            Said::Inject => Flow::Inject.into(),
            Said::End => Flow::End.into(),
        };
        let said = self.hear(frame).map_err(|_| SOCKET_OVER);
        Box::pin(async { said })
    }
}

/// What a home's rows would say of every standing, reader and entry alike.
/// The envelopes are none a teller sealed, until a test gives its own.
#[derive(Clone)]
pub struct FakeKept {
    pub generation: Generation,
    pub signing: Held,
    pub disclosed: Vec<Held>,
    pub client: Held,
    pub account: Held,
    /// An attempt at the account's grant, and where its person comes back.
    pub attempt: Envelope,
    pub redirect_uri: String,
}

impl Default for FakeKept {
    fn default() -> Self {
        let held = |n: u8, kind| Held {
            binding: Box::new(Binding {
                home: prima::HomeId::mint([1; 10]),
                athanor: AthanorId::mint(1, [1; 10]),
                entry: EntryId::mint(1, [n; 10]),
                revision: 1,
                kind,
                destination: Destination {
                    hosts: vec![HostPattern::parse("kept.example").expect("a host's name")],
                    scheme: Scheme::Https,
                    port: 443,
                    methods: vec![Method::Post],
                    paths: Vec::new(),
                },
                placement: matches!(kind, CredentialKind::ApiKey | CredentialKind::Oauth)
                    .then(|| Placement::declared("authorization: Bearer {}")),
                disclosable: matches!(kind, CredentialKind::ApiKey),
                oauth: None,
            }),
            envelope: Envelope("test".to_owned()),
        };
        Self {
            generation: Generation::FIRST,
            signing: held(1, CredentialKind::Signing),
            disclosed: vec![held(2, CredentialKind::ApiKey)],
            client: held(3, CredentialKind::OauthClient),
            account: held(4, CredentialKind::Oauth),
            attempt: Envelope("attempt".to_owned()),
            redirect_uri: "https://home.example/back".to_owned(),
        }
    }
}

impl Kept for FakeKept {
    fn generation(&self) -> Generation {
        self.generation
    }

    fn signing(&self, _of: StandingId) -> BoxFuture<'_, Result<Held, Refusal>> {
        Box::pin(async { Ok(self.signing.clone()) })
    }

    fn disclosed(&self, _to: Reader) -> BoxFuture<'_, Result<Vec<Held>, Refusal>> {
        Box::pin(async { Ok(self.disclosed.clone()) })
    }

    fn client(&self, _of: EntryId) -> BoxFuture<'_, Result<Held, Refusal>> {
        Box::pin(async { Ok(self.client.clone()) })
    }

    fn renewal(&self, _of: EntryId, _revision: u64) -> BoxFuture<'_, Result<Renewal, Refusal>> {
        Box::pin(async {
            Ok(Renewal {
                client: self.client.clone(),
                account: self.account.clone(),
            })
        })
    }
}

/// What only Sanctum itself asks of the teller, for a test that has a client
/// and no home around it.
pub mod custody {
    use super::*;

    /// Has `kept` stand in for a home's rows, where none are bound yet.
    pub fn keeps(custody: &Custody, kept: FakeKept) {
        custody.keeps(Arc::new(kept));
    }

    /// Permission to use `held` once, as a card would give it.
    pub fn allowed(generation: Generation, held: &Held) -> Allowed {
        Allowed {
            line: Digest::of(held.binding.entry.to_string().as_bytes()),
            credential: Some(Box::new(Attachable {
                generation,
                bound: Digest::of(b"as it stands"),
                binding: (*held.binding).clone(),
                envelope: held.envelope.clone(),
                ends_by: None,
            })),
            lent: None,
            disclosure: None,
        }
    }

    /// Sends `request` under `allowed`, as the one request that leave was
    /// given for.
    pub fn sends(
        custody: &Custody,
        allowed: Allowed,
        request: crate::Attach,
    ) -> impl std::future::Future<Output = Result<crate::Attached, Refusal>> + use<> {
        let custody = custody.clone();
        let request = crate::Attach {
            line: allowed.line(),
            ..request
        };
        async move { custody.send(allowed, request).await }
    }

    /// Leave to show `reader` one `field` of `held`, as a card would give
    /// it.
    pub fn disclosing(
        generation: Generation,
        held: &Held,
        field: &str,
        reader: &Reader,
    ) -> Allowed {
        let shown = Attachable {
            generation,
            bound: Digest::of(b"as it stands"),
            binding: (*held.binding).clone(),
            envelope: held.envelope.clone(),
            ends_by: None,
        };
        let leave = Disclosure::unrecorded(shown, field.to_owned(), reader.clone());
        Allowed {
            line: Digest::of(held.binding.entry.to_string().as_bytes()),
            credential: None,
            lent: None,
            disclosure: Some(Box::new(leave)),
        }
    }

    pub async fn seal(
        custody: &Custody,
        generation: Generation,
        binding: Binding,
        sealed: Sealed,
    ) -> Result<Envelope, Refusal> {
        custody.seal(generation, binding, sealed).await
    }

    pub async fn rewrap(
        custody: &Custody,
        generation: Generation,
        held: Held,
        narrower: Binding,
    ) -> Result<Envelope, Refusal> {
        custody.rewrap(generation, held, narrower).await
    }

    fn answered(granted: Granted) -> (Answer, Option<Binding>) {
        let answer = Answer::Granted {
            envelope: granted.account.envelope,
            expires_at: granted.expires_at,
            scopes: granted.scopes,
        };
        (answer, Some(*granted.account.binding))
    }

    /// Trades `code` in the attempt that `kept` has. What comes of it is said
    /// as `exchange` does.
    pub async fn trade(
        custody: &Custody,
        kept: &FakeKept,
        code: GrantCode,
        address: SocketAddr,
    ) -> Result<(Answer, Option<Binding>), Refusal> {
        let attempt = Attempt {
            client: kept.client.clone(),
            envelope: kept.attempt.clone(),
            redirect_uri: kept.redirect_uri.clone(),
            account: kept.account.binding.clone(),
        };
        custody.trade(attempt, code, address).await.map(answered)
    }

    /// What a step of a grant came to, as the teller answered it, beside the
    /// binding the account's tokens are now sealed for.
    pub async fn exchange(
        custody: &Custody,
        entry: EntryId,
        step: GrantStep,
    ) -> Result<(Answer, Option<Binding>), Refusal> {
        Ok(match custody.exchange(entry, step).await? {
            Exchanged::Begun(Begun { attempt, challenge }) => {
                (Answer::Begun { attempt, challenge }, None)
            }
            Exchanged::Granted(granted) => answered(granted),
        })
    }
}

const UNSCRIPTED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("credentials_unavailable"),
    "Credentials can't be used right now. Try again in a moment.",
);

impl FakeCustody {
    /// Says of the next body `Custody::verify` asks about whether its
    /// standing's secret signed it, or that the teller could not be asked.
    /// A body nothing was said of is signed.
    pub fn verifies(self, signed: Result<bool, Refusal>) -> Self {
        lock(&self.signed).push_back(signed);
        self
    }

    /// Answers by `vouches` from now on whenever it is asked which key answers for
    /// the home.
    pub fn vouches_by(
        &self,
        vouches: impl FnMut(&Job) -> Result<Answer, Refusal> + Send + 'static,
    ) {
        *lock(&self.vouches) = Some(Box::new(vouches));
    }

    /// Forgets every answer it was told to give and no job has asked for.
    pub fn forgets(&self) {
        lock(&self.script).clear();
    }

    /// Answers the next job without an answer so.
    pub fn answers(self, answer: Result<Answer, Refusal>) -> Self {
        self.answers_with(answer, Vec::new())
    }

    /// The same, with a body behind the answer, chunk by chunk.
    pub fn answers_with(self, answer: Result<Answer, Refusal>, body: Vec<Vec<u8>>) -> Self {
        lock(&self.script).push_back(Scripted::Answers(answer, body));
        self
    }

    /// The same, with what `goes` makes of the job: a socket is opened by the
    /// key it was asked for with.
    pub fn goes_by(
        self,
        goes: impl FnOnce(&Job) -> Answer + Send + 'static,
        body: Vec<Vec<u8>>,
    ) -> Self {
        lock(&self.script).push_back(Scripted::Goes(Box::new(goes), body));
        self
    }

    /// Goes silent over the next job: after what it has `begun` to answer,
    /// if anything. What is answered beside is cancelled once whoever asked
    /// has let go of the job.
    pub fn stalls(self, begun: Option<(Answer, Vec<Vec<u8>>)>) -> (Self, Token) {
        let (held, let_go) = Token::new();
        lock(&self.script).push_back(Scripted::Stalls(begun, LetGo(held)));
        (self, let_go)
    }

    /// Its client, for a test whose home keeps no standing's secret and no
    /// disclosure: `FakeKept` says what each is.
    pub fn custody(&self) -> Custody {
        let custody = self.unkept();
        custody.keeps(Arc::new(FakeKept::default()));
        custody
    }

    /// Its client, for a home whose own rows say what they keep.
    pub fn unkept(&self) -> Custody {
        Custody::over(Arc::new(self.clone()))
    }

    /// All that the home said over a mask or an open socket once it was
    /// answered: the bytes, and where among them the message was asked for
    /// and the end was said.
    pub fn heard(&self) -> Vec<Frame> {
        lock(&self.heard).clone()
    }

    /// Every job so far, in order.
    pub fn asked(&self) -> Vec<Asked> {
        lock(&self.asked).clone()
    }

    /// The answer, or what is held where there will be none.
    fn answer(&self, job: Job, body: Body) -> Result<Result<Reply, LetGo>, Refusal> {
        let mut wire = Wire::default();
        let (whole, raw) = match body {
            Body::None => (None, None),
            Body::Whole(bytes) => (Some(bytes), None),
            Body::Comes(raw) => (None, Some(raw)),
        };
        let asked = wire
            .job(job, whole.as_deref())
            .map_err(|_| NOT_ITS_ANSWER)?;
        let is_verify = matches!(asked.0, Job::Verify { .. });
        let job = asked.0.clone();
        // Every home asks for its teller's word, and no test is about that.
        let vouched = devices::vouched(&job, arca::testkit::EPOCH.0).map(|usual| {
            let mut vouches = lock(&self.vouches);
            vouches.as_mut().map_or(Ok(usual), |vouches| vouches(&job))
        });
        if vouched.is_none() {
            lock(&self.asked).push(asked);
        }
        let next = if let Some(vouched) = vouched {
            Scripted::Answers(vouched, Vec::new())
        } else if is_verify {
            let valid = lock(&self.signed).pop_front().unwrap_or(Ok(true));
            Scripted::Answers(valid.map(|valid| Answer::Verified { valid }), Vec::new())
        } else {
            lock(&self.script).pop_front().ok_or(UNSCRIPTED)?
        };
        let (answer, pieces, held) = match next {
            Scripted::Answers(answer, pieces) => (answer?, pieces, None),
            Scripted::Goes(goes, pieces) => (goes(&job), pieces, None),
            Scripted::Stalls(Some((answer, pieces)), held) => (answer, pieces, Some(held)),
            Scripted::Stalls(None, held) => return Ok(Err(held)),
        };
        let answer = wire.answer(answer).map_err(|_| NOT_ITS_ANSWER)?;
        // Nothing follows an answer that is whole.
        if wire.home.done() && !pieces.is_empty() {
            return Err(NOT_ITS_ANSWER);
        }
        let rest = Box::new(Played {
            wire,
            pieces: pieces.into(),
            left: match &job {
                Job::Send { limits, .. } => limits.response_bytes,
                _ => u64::MAX,
            },
            held,
            raw,
            heard: self.heard.clone(),
        });
        Ok(Ok(Reply { answer, rest }))
    }
}

impl Courier for FakeCustody {
    fn job(&self, job: Job, body: Body) -> BoxFuture<'_, Result<Reply, Refusal>> {
        let reply = self.answer(job, body);
        Box::pin(async {
            match reply? {
                Ok(reply) => Ok(reply),
                Err(_held) => std::future::pending().await,
            }
        })
    }
}

/// Both ends of one connection, with nothing between them.
#[derive(Default)]
struct Wire {
    home: Exchange,
    teller: Exchange,
}

impl Wire {
    /// `frame` as the other end reads what `from` wrote.
    fn cross(&mut self, from: End, frame: Frame) -> Result<Frame, WireRefusal> {
        let (here, there) = match from {
            End::Home => (&mut self.home, &mut self.teller),
            End::Teller => (&mut self.teller, &mut self.home),
        };
        here.pass(from, &frame)?;
        let bytes = frame.write()?;
        let (head, payload) = bytes.split_first_chunk().ok_or(WireRefusal::Malformed)?;
        let (kind, _) = FrameKind::read(*head)?;
        let read = Frame::read(kind, payload.to_vec())?;
        there.pass(from, &read)?;
        Ok(read)
    }

    /// One piece of `from`'s body, a frame at a time, each acknowledged as
    /// soon as it is taken.
    fn data(&mut self, from: End, piece: &[u8]) -> Result<Vec<u8>, WireRefusal> {
        let to = match from {
            End::Home => End::Teller,
            End::Teller => End::Home,
        };
        let mut taken = Vec::new();
        for chunk in piece.chunks(MAX_DATA_BYTES) {
            if let Frame::Data(bytes) = self.cross(from, Frame::Data(chunk.to_vec()))? {
                let bytes_taken = bytes.len() as u64;
                self.cross(to, Flow::Ack { bytes: bytes_taken }.into())?;
                taken.extend(bytes);
            }
        }
        Ok(taken)
    }

    fn job(&mut self, job: Job, body: Option<&[u8]>) -> Result<Asked, WireRefusal> {
        let read = self.cross(End::Home, job.into())?;
        let mut taken = Vec::new();
        if let Some(body) = body {
            taken = self.data(End::Home, body)?;
            self.cross(End::Home, Flow::End.into())?;
        }
        match read {
            Frame::Control(control) => match *control {
                prima::teller::Control::Job(job) => Ok((job, taken)),
                _ => Err(WireRefusal::OutOfOrder),
            },
            Frame::Data(_) => Err(WireRefusal::OutOfOrder),
        }
    }

    fn answer(&mut self, answer: Answer) -> Result<Answer, WireRefusal> {
        if let Answer::Head { headers, .. } = &answer {
            let framing = |name: &String| FRAMING_HEADERS.contains(&&*name.to_ascii_lowercase());
            let framing = headers.iter().find(|(name, _)| framing(name));
            assert!(framing.is_none(), "the teller hands on no {framing:?}");
        }
        match self.cross(End::Teller, answer.into())? {
            Frame::Control(control) => match *control {
                prima::teller::Control::Answer(answer) => Ok(answer),
                _ => Err(WireRefusal::OutOfOrder),
            },
            Frame::Data(_) => Err(WireRefusal::OutOfOrder),
        }
    }
}

/// These items, in order, and then no more.
pub struct Listed<T>(pub VecDeque<T>);

impl<T: Send> Items<T> for Listed<T> {
    fn next(&mut self) -> BoxFuture<'_, Option<T>> {
        let next = self.0.pop_front();
        Box::pin(async { next })
    }
}
