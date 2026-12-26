// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Sanctum for another crate's tests: real witnesses of rights a test hands
//! out, and real refusals where it hands out none.
//!
//! A handler is written against `Admitted` once. What differs between a test
//! and a home is who decided.

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use arca::testkit::{Clock, clock, opening_with_domains};
use arca::{
    AthanorRead, Delivery, DomainSpec, Lane, Quota, ReadTx, ScopedRead, StandingRev, WallTime,
    WriteTx,
};
use prima::confirm::Preview;
use prima::dest::{Destination, HostPattern, Method, Scheme};
use prima::digest::Digest;
use prima::identity::grammar::Home;
use prima::limits::CapacityCeiling;
use prima::task::{BoxFuture, Canceller, Exit, Tasks, Token, Work};
use prima::teller::{
    Answer, Binding, CredentialKind, End, Envelope, Exchange, Flow, Frame, FrameKind, Job,
    MAX_FRAME_BYTES, WireRefusal,
};
use prima::{
    AthanorId, CardId, Catalog, Class, EntryId, EntryRef, GateRejection, Generation, Ingress,
    OpDecl, Operation, PersonId, Reason, Refusal, Revision, RunId, ScopeId, SessionId, ShareId,
    SharedThreadId, Stage, StandingId, StreamDecl, TurnId,
};

use crate::cards::{
    Allowed, Also, Arguments, Attachable, Checked, Confirmed, Line, LineKind, preview, unshowable,
};
use crate::custody::{Courier, MacScheme, NOT_ITS_ANSWER, PresentedMac, Reply};
use crate::gate::{
    Admission, Basis, Caller, Decided, Ended, Execution, Found, Going, Judge, KEY_TAKEN, Met,
    NOT_KNOWN, Named, PersonCaller, RawCall, Reach, RecordId, Recorded, STILL_AT_WORK, Session,
    StandingCaller,
};
use crate::live::Live;
use crate::ports::{
    DirectoryTransport, Dispatch, EntryFacts, ExecutionFences, FrameFacts, Handlers, Ports,
    Subscribe, ToolFacts, ToolProxy,
};
use crate::rows::StandingState;
use crate::source::{Items, Source};
use crate::standings::Ceiling;
use crate::tables::Rows;

use crate::{Admitted, Core, Custody, Foundation, Outcome, Sanctum, Subscription};

mod account;

pub use account::{Account, Directory, alice, bob, request};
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
    fn sits(&self, person: PersonId, thread: SharedThreadId) -> bool {
        let seats = if thread == self.thread { 3 } else { 2 };
        (thread == self.thread || thread == self.pair) && self.seated[..seats].contains(&person)
    }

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
    };
    let caller = PersonCaller {
        person,
        ingress: Ingress::Loopback,
        session: Some(session),
        frame: None,
    };
    (caller, canceller)
}

/// `person`, by a chat they paired.
pub fn channel(standing: prima::StandingId, person: PersonId) -> Caller {
    Caller::Standing(StandingCaller { standing, person })
}

/// What a guarded call is answered in a test.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LineAnswer {
    /// Allowed, with a credential when the line names one.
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
    unseated: BTreeSet<(PersonId, SharedThreadId)>,
    /// What is cancelled, and whose standing or seat it stands on.
    open: Vec<(PersonId, Option<SharedThreadId>, Canceller)>,
    /// The standings a test has act, each for its person under its ceiling.
    standings: BTreeMap<StandingId, (PersonId, Ceiling)>,
    /// The shares a test made, each with its owner and whom it is shared
    /// with.
    shares: BTreeMap<ShareId, (PersonId, BTreeSet<PersonId>)>,
}

impl Rights {
    /// The home lets `person` in no more. Every stream of theirs ends, and
    /// so does what they started.
    pub fn deny(&self, person: PersonId) {
        let mut taken = lock(&self.0);
        taken.denied.insert(person);
        taken.end(|whose, _| whose == person);
    }

    /// `person` leaves `thread`. Every stream they have of it ends.
    pub fn unseat(&self, person: PersonId, thread: SharedThreadId) {
        let mut taken = lock(&self.0);
        taken.unseated.insert((person, thread));
        taken.end(|whose, of| whose == person && of == Some(thread));
    }

    /// `person` is added to `thread` again. What ended with their seat stays
    /// ended.
    pub fn seat_again(&self, person: PersonId, thread: SharedThreadId) {
        lock(&self.0).unseated.remove(&(person, thread));
    }

    /// Has `standing` act for `person` under `ceiling`: `Standings::hold`
    /// finds it live for as long as the home lets them in, and until a
    /// test ends it.
    pub fn stand(&self, standing: StandingId, person: PersonId, ceiling: Ceiling) {
        let mut taken = lock(&self.0);
        taken.standings.insert(standing, (person, ceiling));
    }

    /// `standing` acts no more.
    pub fn end_standing(&self, standing: StandingId) {
        lock(&self.0).standings.remove(&standing);
    }

    /// Has `owner` share `share` with each of `with`: `Shares::enter` lets
    /// them into the owner's athanor by it, and nobody else.
    pub fn share(&self, share: ShareId, owner: PersonId, with: impl IntoIterator<Item = PersonId>) {
        let mut taken = lock(&self.0);
        taken
            .shares
            .insert(share, (owner, with.into_iter().collect()));
    }

    /// `share` is revoked.
    pub fn end_share(&self, share: ShareId) {
        lock(&self.0).shares.remove(&share);
    }

    fn opened(&self, person: PersonId, thread: Option<SharedThreadId>) -> Token {
        let (canceller, token) = Token::new();
        lock(&self.0).open.push((person, thread, canceller));
        token
    }
}

impl Taken {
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

/// The attempts and the steps a test holds open, each its person's. Clones
/// are the same ones, and none is open until a test says so.
#[derive(Clone, Default)]
pub struct Fences(Arc<Mutex<Open>>);

type Open = BTreeMap<(ScopeId, Holder), Generation>;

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
        lock(&self.0).insert((scope, holder), fence);
    }

    /// The run or the turn of `execution` ends.
    pub fn end(&self, person: PersonId, execution: Execution) {
        let (holder, _) = Holder::of(execution);
        let scope = ScopeId::Athanor(athanor_of(person));
        lock(&self.0).remove(&(scope, holder));
    }
}

impl ExecutionFences for Fences {
    fn holds(&self, rows: &AthanorRead<'_, '_>, execution: Execution) -> Result<bool, Refusal> {
        let (holder, fence) = Holder::of(execution);
        Ok(lock(&self.0).get(&(rows.scope(), holder)) == Some(&fence))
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
    /// One that is not signed yet is asked for again by the same card, and
    /// any other call by a card of its own.
    fn hold(
        &self,
        person: PersonId,
        decl: &'static OpDecl,
        met: &Met,
        asked: Arguments<'_>,
        also: Vec<Also>,
    ) -> Result<(), GateRejection> {
        let mut cards = lock(&self.0);
        let same =
            |it: &&Raised| it.person == person && it.named == met.named && it.digest == met.digest;
        let mut waiting = cards.iter().filter(same);
        if let Some(named) = met.confirmation
            && waiting
                .clone()
                .any(|it| it.card == named && it.state != Signing::Open)
        {
            return Ok(());
        }
        if let Some(open) = waiting.find(|it| it.state == Signing::Open) {
            return Err(GateRejection::confirm(open.card));
        }
        let home = Home::parse(HOME).expect("a test's home is one");
        let preview =
            preview(home, ATHANOR.to_owned(), decl, asked, also).map_err(|why| unshowable(&why))?;
        let card = CardId::mint(1, numbered(cards.len() as u64));
        cards.push(Raised {
            card,
            person,
            named: met.named.clone(),
            digest: met.digest,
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
    named: Named,
    digest: Digest,
    idem: Option<String>,
    /// Whether the Gate let it through. Only such a call holds its key: one
    /// that waited for a card is made again under the same.
    admitted: bool,
    ended: Option<Result<(), Refusal>>,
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
                    .map(|ended| ended.map_err(|why| why.class)),
            })
            .collect()
    }

    fn record(
        &self,
        core: &Core,
        met: &Met,
        decided: &Decided<'_>,
    ) -> Result<Recorded, GateRejection> {
        let mut rows = lock(&self.0);
        let mut row = Row {
            person: met.caller.person(),
            named: met.named.clone(),
            digest: met.digest,
            idem: met.idem.clone(),
            admitted: false,
            ended: None,
        };
        let written = match decided {
            Decided::Refused(why) => Err(why.refusal().clone()),
            Decided::Admitted(_) => {
                let of_its_key =
                    |it: &Row| it.admitted && it.person == row.person && it.idem == row.idem;
                let earlier = rows.iter().position(of_its_key).filter(|_| met.once);
                match earlier.and_then(|at| Some((RecordId(at as u64), rows.get(at)?))) {
                    None => Ok(()),
                    Some((_, it)) if it.named != row.named || it.digest != row.digest => {
                        Err(KEY_TAKEN)
                    }
                    Some((record, Row { ended: None, .. })) if core.at_work.has(record) => {
                        Err(STILL_AT_WORK)
                    }
                    Some((_, Row { ended: None, .. })) => Err(NOT_KNOWN),
                    Some((
                        _,
                        Row {
                            ended: Some(Err(why)),
                            ..
                        },
                    )) => Err(why.clone()),
                    Some(_) => return Ok(Recorded::Again),
                }
            }
        };
        row.admitted = written.is_ok();
        row.ended = written.as_ref().err().cloned().map(Err);
        rows.push(row);
        let record = RecordId(rows.len() as u64 - 1);
        match (decided, written) {
            // Whoever refused it says so. This wrote it down.
            (Decided::Refused(_), _) => Ok(Recorded::First(None)),
            // At work before anyone else can read the row.
            (Decided::Admitted(_), Ok(())) => Ok(Recorded::First(Some(core.at_work.begin(record)))),
            (Decided::Admitted(_), Err(why)) => Err(why.into()),
        }
    }

    fn finish(&self, record: RecordId, ended: Ended) {
        let at = usize::try_from(record.0).unwrap_or(usize::MAX);
        if let Some(row) = lock(&self.0).get_mut(at) {
            // Refused in the transaction it entered, it holds its key no
            // more.
            row.admitted = !ended.frees_key();
            row.ended = Some(ended.refused.map_or(Ok(()), Err));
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
        self.people.sits(person, thread)
            && !lock(&self.rights.0).unseated.contains(&(person, thread))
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
    fn answers(&self, _name: &prima::OpName) -> bool {
        true
    }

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
        found: &'a Found,
        asked: Arguments<'a>,
    ) -> BoxFuture<'a, Result<(), GateRejection>> {
        let signed = match &self.signatures {
            None => Ok(()),
            // A card shows what a home's own does: what its owner makes of
            // the arguments beside them.
            Some(signatures) => crate::handlers::shown_too(core, found, decl, asked)
                .map_err(GateRejection::from)
                .and_then(|also| signatures.hold(found.person, decl, met, asked, also)),
        };
        Box::pin(async { signed })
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
        taken.or(&core.rights.of(person, via))
    }

    fn record<'a>(
        &'a self,
        core: &'a Arc<Core>,
        met: &'a Met,
        decided: Decided<'a>,
    ) -> BoxFuture<'a, Result<Recorded, GateRejection>> {
        let recorded = self.decisions.record(core, met, &decided);
        Box::pin(async { recorded })
    }

    fn finish<'a>(
        &'a self,
        _core: &'a Arc<Core>,
        record: RecordId,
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
            standing: REV,
        })
    }

    fn stands(&self, _rows: &Rows<'_, '_>, basis: &Basis) -> Result<StandingRev, Refusal> {
        let found = &basis.found;
        if lock(&self.rights.0).denied.contains(&found.person) {
            Err(NOBODY.at(Stage::Whose))
        } else {
            Ok(found.standing)
        }
    }

    fn seated(
        &self,
        _rows: &Rows<'_, '_>,
        person: PersonId,
        thread: SharedThreadId,
    ) -> Result<StandingRev, Refusal> {
        if self.sits(person, thread) {
            Ok(REV)
        } else {
            Err(NOT_SEATED)
        }
    }

    fn confirmed(
        &self,
        _core: &Core,
        _tx: &WriteTx<'_>,
        admission: &Admission,
    ) -> Result<Confirmed, Refusal> {
        let (person, digest) = match &self.signatures {
            // Where nobody signs, every change is one its caller confirmed.
            None => (admission.basis.found.person, admission.digest),
            Some(signatures) => signatures.spend(admission.confirmation).ok_or(NOT_SIGNED)?,
        };
        Ok(Confirmed { person, digest })
    }

    fn leave(&self, _core: &Core, _tx: &WriteTx<'_>, _card: CardId) -> Result<(), Refusal> {
        Ok(())
    }

    fn registry(
        &self,
        core: &Core,
        _rows: &Rows<'_, '_>,
        athanor: AthanorId,
        entry: EntryId,
    ) -> Result<Allowed, Refusal> {
        let kind = CredentialKind::Registry;
        let credential = attachable(core, athanor, entry, kind, None);
        Ok(Allowed {
            line: Digest::of(entry.to_string().as_bytes()),
            credential: Some(Box::new(credential)),
        })
    }

    fn hold(&self, _rows: &Rows<'_, '_>, id: StandingId) -> Result<(Found, Ceiling), Refusal> {
        let taken = lock(&self.rights.0);
        let held = taken.standings.get(&id);
        let held = held.filter(|(person, _)| !taken.denied.contains(person));
        let (person, ceiling) = held.ok_or(NOBODY.at(Stage::Whose))?;
        let found = Found {
            person: *person,
            athanor: athanor_of(*person),
            via: Some(id),
            standing: REV,
        };
        Ok((found, ceiling.clone()))
    }

    fn shared(
        &self,
        _rows: &Rows<'_, '_>,
        person: PersonId,
        share: ShareId,
    ) -> Result<Found, Refusal> {
        let taken = lock(&self.rights.0);
        let held = taken.shares.get(&share).filter(|(owner, with)| {
            with.contains(&person)
                && !taken.denied.contains(owner)
                && !taken.denied.contains(&person)
        });
        let (owner, _) = held.ok_or(NOT_SEATED)?;
        Ok(Found {
            person: *owner,
            athanor: athanor_of(*owner),
            via: None,
            standing: REV,
        })
    }

    fn line(&self, core: &Core, _tx: &WriteTx<'_>, line: Line) -> Result<Checked, Refusal> {
        let answer = match &self.lines {
            None => LineAnswer::Allow,
            Some(script) => lock(script)
                .pop_front()
                .unwrap_or(LineAnswer::Refuse(ABSENT)),
        };
        Ok(match answer {
            LineAnswer::Allow => Checked::Allowed(allow(core, line)),
            LineAnswer::Ask(card) => Checked::Asked(card),
            LineAnswer::Refuse(why) => Checked::Refused(why),
        })
    }
}

/// A credential no teller sealed, as one is handed to the teller: of
/// `athanor`, bound to `destination`, or to one address where a test names
/// none.
fn attachable(
    core: &Core,
    athanor: AthanorId,
    entry: EntryId,
    kind: CredentialKind,
    destination: Option<Destination>,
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
        binding: Binding {
            home: core.store.home(),
            athanor,
            entry,
            revision: 1,
            kind,
            destination: destination.unwrap_or_else(anywhere),
            disclosable: false,
            oauth: None,
        },
        envelope: Envelope("test".to_owned()),
    }
}

/// Permission for `line`. A credential it names is one no teller sealed.
fn allow(core: &Core, line: Line) -> Allowed {
    let person = line.by.person().unwrap_or_else(|| people().administrator);
    let credential = match line.kind {
        LineKind::Credential { destination, .. } => {
            let (athanor, entry) = (athanor_of(person), EntryId::mint(1, [1; 10]));
            let kind = CredentialKind::ApiKey;
            let held = attachable(core, athanor, entry, kind, Some(destination));
            Some(Box::new(held))
        }
        LineKind::Http { .. }
        | LineKind::Storage { .. }
        | LineKind::Secret { .. }
        | LineKind::Ask { .. }
        | LineKind::Tool { .. }
        | LineKind::Aloud { .. } => None,
    };
    Allowed {
        line: line.digest,
        credential,
    }
}

/// Refuses everything, always so.
struct Refuse {
    why: Refusal,
    decisions: Decisions,
}

impl Judge for Refuse {
    fn answers(&self, _name: &prima::OpName) -> bool {
        true
    }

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
        _found: &'a Found,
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
        decided: Decided<'a>,
    ) -> BoxFuture<'a, Result<Recorded, GateRejection>> {
        let recorded = self.decisions.record(core, met, &decided);
        Box::pin(async { recorded })
    }

    fn finish<'a>(
        &'a self,
        _core: &'a Arc<Core>,
        record: RecordId,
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

    fn stands(&self, _rows: &Rows<'_, '_>, _basis: &Basis) -> Result<StandingRev, Refusal> {
        Err(self.why.clone())
    }

    fn seated(
        &self,
        _rows: &Rows<'_, '_>,
        _person: PersonId,
        _thread: SharedThreadId,
    ) -> Result<StandingRev, Refusal> {
        Err(self.why.clone())
    }

    fn confirmed(
        &self,
        _core: &Core,
        _tx: &WriteTx<'_>,
        _admission: &Admission,
    ) -> Result<Confirmed, Refusal> {
        Err(self.why.clone())
    }

    fn line(&self, _core: &Core, _tx: &WriteTx<'_>, _line: Line) -> Result<Checked, Refusal> {
        Ok(Checked::Refused(self.why.clone()))
    }

    fn leave(&self, _core: &Core, _tx: &WriteTx<'_>, _card: CardId) -> Result<(), Refusal> {
        Err(self.why.clone())
    }

    fn registry(
        &self,
        _core: &Core,
        _rows: &Rows<'_, '_>,
        _athanor: AthanorId,
        _entry: EntryId,
    ) -> Result<Allowed, Refusal> {
        Err(self.why.clone())
    }

    fn hold(&self, _rows: &Rows<'_, '_>, _id: StandingId) -> Result<(Found, Ceiling), Refusal> {
        Err(self.why.clone())
    }

    fn shared(
        &self,
        _rows: &Rows<'_, '_>,
        _person: PersonId,
        _share: ShareId,
    ) -> Result<Found, Refusal> {
        Err(self.why.clone())
    }
}

/// A Sanctum whose Gate lets everyone of `people()` do what they ask, and
/// whose guarded calls are all allowed until a test scripts them. Each part
/// is a handle a test keeps to look or to act while the Gate is at work.
///
/// It reads none of Sanctum's rows: what `deny`, `archive` and `stop` end is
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

/// Settles the card a scripted line raised for `person`: whoever asked is
/// owed the record of it, as they are when a home's own card is answered.
pub async fn settle(sanctum: &Sanctum, person: PersonId, card: CardId, allowed: bool) {
    let core = sanctum.core.clone();
    let settled = sanctum.core.store.write(Lane::Normal, move |tx| {
        let said = crate::CardSettled { card, allowed };
        let record = arca::OutboxRecord {
            kind: crate::CARD_SETTLED,
            source_id: card.to_string(),
            source_revision: Revision(1),
            payload: serde_json::to_value(said).map_err(|_| arca::StoreError::Internal)?,
        };
        core.rows_mut(tx).emit(athanor_of(person), record)
    });
    settled.await.expect("the card's record is written");
}

impl AllowGate {
    pub fn sanctum(self, parts: Parts) -> Sanctum {
        let lines = self.lines.map(|lines| Mutex::new(lines.into()));
        parts.assemble(Box::new(Allow {
            people: people(),
            rights: self.rights,
            decisions: self.decisions,
            signatures: self.signatures,
            lines,
        }))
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

/// Every decision `sanctum` has written, in order.
pub async fn decided(sanctum: &Sanctum) -> Vec<Written> {
    let core = sanctum.core.clone();
    let read = sanctum.core.store.read(move |tx| {
        let rows = core.rows(tx);
        let mut written = Vec::new();
        for id in 1..=rows.last_decision()? {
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
/// to their row, and to what they opened or started.
pub async fn deny(sanctum: &Sanctum, person: PersonId) {
    let core = sanctum.core.clone();
    let denied = sanctum.core.store.write(Lane::Control, move |tx| {
        let rows = core.rows_mut(tx);
        if let Some(mut row) = rows.person(person)? {
            row.admitted = false;
            row.rev += 1;
            rows.set_person(&row)?;
        }
        core.rights.end_person(tx, person);
        Ok::<_, Refusal>(())
    });
    denied.await.expect("the person's row is written");
}

/// `person`'s athanor is archived, as it is when they are denied and when
/// they leave.
pub async fn archive(sanctum: &Sanctum, person: PersonId) {
    let core = sanctum.core.clone();
    let archived = sanctum.core.store.write(Lane::Control, move |tx| {
        let rows = core.rows_mut(tx);
        if let Some(mut row) = rows.athanor_of(person)? {
            row.live = false;
            row.rev += 1;
            rows.set_athanor(&row)?;
        }
        core.rights.end_person(tx, person);
        Ok::<_, Refusal>(())
    });
    archived.await.expect("the athanor's row is written");
}

/// `standing` acts no more: paused, or revoked when it is `for_good`. What
/// it opened or started ends.
pub async fn stop(sanctum: &Sanctum, standing: StandingId, for_good: bool) {
    let core = sanctum.core.clone();
    let stopped = sanctum.core.store.write(Lane::Control, move |tx| {
        let rows = core.rows_mut(tx);
        if let Some(mut row) = rows.standing(standing)? {
            row.state = if for_good {
                StandingState::Revoked
            } else {
                StandingState::Suspended("paused".to_owned())
            };
            row.rev += 1;
            rows.set_standing(&row)?;
        }
        core.rights.end_standing(tx, standing);
        Ok::<_, Refusal>(())
    });
    stopped.await.expect("the standing's row is written");
}

/// Hands Sanctum's own consumer the next record it is owed.
pub async fn react(sanctum: &Sanctum) -> Result<Delivery, arca::StoreError> {
    let consumer = Arc::new(crate::deck::FrameCalls);
    sanctum.core.store.deliver(&consumer).await
}

/// What a test's Sanctum is given. Each part does nothing until the test
/// puts its own in its place.
pub struct Parts {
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
    pub directory: Arc<dyn DirectoryTransport>,
    pub custody: Custody,
    pub tasks: Arc<dyn Tasks>,
}

impl Default for Parts {
    fn default() -> Self {
        Self {
            clock: clock(),
            domains: Vec::new(),
            catalog: crate::ops::declare(Catalog::default()),
            handlers: Arc::new(Nothing),
            fences: Arc::new(Fences::default()),
            entries: Arc::new(Nothing),
            tools: Arc::new(Nothing),
            directory: Arc::new(Nothing),
            custody: FakeCustody::default().custody(),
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
            handlers: self.handlers,
            directory: self.directory,
            custody: self.custody,
            tasks: self.tasks,
        }
    }

    fn assemble(self, judge: Box<dyn Judge>) -> Sanctum {
        let opening = opening_with_domains(&self.clock, &self.domains());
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
    fn manifest(
        &self,
        _rows: &arca::AthanorRead<'_, '_>,
        _entry: &EntryRef,
    ) -> Result<Option<Digest>, Refusal> {
        Ok(None)
    }

    fn frame(
        &self,
        _rows: &arca::AthanorRead<'_, '_>,
        _entry: &EntryRef,
    ) -> Result<Option<FrameFacts>, Refusal> {
        Ok(None)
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

impl DirectoryTransport for Nothing {
    fn log(&self, _account: &str, _from: u64) -> BoxFuture<'_, Result<Vec<u8>, Refusal>> {
        Box::pin(async { Err(ABSENT) })
    }
}

/// No ceiling on anyone.
pub struct NoQuota;

impl Quota for NoQuota {
    fn ceiling(&self, _payer: AthanorId) -> BoxFuture<'_, Result<CapacityCeiling, Refusal>> {
        Box::pin(async { Ok(CapacityCeiling::Unlimited) })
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
    /// What each body that is next asked about is said to be, in order.
    /// One past them is signed.
    signed: Arc<Mutex<VecDeque<Result<bool, Refusal>>>>,
}

/// A job, and the body that came behind it.
pub type Asked = (Job, Vec<u8>);

enum Scripted {
    Answers(Result<Answer, Refusal>, Vec<Vec<u8>>),
    /// Never answered, or only so far.
    Stalls(Option<(Answer, Vec<Vec<u8>>)>, Held),
}

/// Kept by a job whose end never comes, and says when whoever asked it has
/// let go of it.
struct Held(Canceller);

impl Drop for Held {
    fn drop(&mut self) {
        self.0.cancel();
    }
}

/// These pieces, and then nothing more for as long as it is held.
struct Stalls(
    VecDeque<Vec<u8>>,
    #[expect(dead_code, reason = "dropped")] Held,
);

impl Items<Result<Vec<u8>, Refusal>> for Stalls {
    fn next(&mut self) -> BoxFuture<'_, Option<Result<Vec<u8>, Refusal>>> {
        let next = self.0.pop_front();
        Box::pin(async {
            match next {
                Some(piece) => Some(Ok(piece)),
                None => std::future::pending().await,
            }
        })
    }
}

const UNSCRIPTED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("credentials_unavailable"),
    "Credentials cannot be used just now.",
);

impl FakeCustody {
    /// Says of the next body `Custody::verify` asks about whether its
    /// standing's secret signed it, or that the teller could not be asked.
    /// A body nothing was said of is signed.
    pub fn verifies(self, signed: Result<bool, Refusal>) -> Self {
        lock(&self.signed).push_back(signed);
        self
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

    /// Goes silent over the next job: after what it has `begun` to answer,
    /// if anything. What is answered beside is cancelled once whoever asked
    /// has let go of the job.
    pub fn stalls(self, begun: Option<(Answer, Vec<Vec<u8>>)>) -> (Self, Token) {
        let (held, let_go) = Token::new();
        lock(&self.script).push_back(Scripted::Stalls(begun, Held(held)));
        (self, let_go)
    }

    pub fn custody(&self) -> Custody {
        Custody {
            courier: Arc::new(self.clone()),
        }
    }

    /// Every job so far, in order.
    pub fn asked(&self) -> Vec<Asked> {
        lock(&self.asked).clone()
    }

    /// The answer, or what is held where there will be none.
    fn answer(&self, job: Job, body: &[u8]) -> Result<Result<Reply, Held>, Refusal> {
        let mut wire = Wire::default();
        let asked = wire.job(job, body).map_err(|_| NOT_ITS_ANSWER)?;
        lock(&self.asked).push(asked);
        let (answer, body, held) = match lock(&self.script).pop_front().ok_or(UNSCRIPTED)? {
            Scripted::Answers(answer, body) => (answer?, body, None),
            Scripted::Stalls(Some((answer, body)), held) => (answer, body, Some(held)),
            Scripted::Stalls(None, held) => return Ok(Err(held)),
        };
        let (answer, body) = wire.answer(answer, body).map_err(|_| NOT_ITS_ANSWER)?;
        let body = match held {
            None => Source::new(Listed(body.into_iter().map(Ok).collect())),
            Some(held) => Source::new(Stalls(body.into(), held)),
        };
        Ok(Ok(Reply { answer, body }))
    }
}

impl Courier for FakeCustody {
    fn verify<'a>(
        &'a self,
        _of: StandingId,
        _scheme: MacScheme,
        _body: &'a [u8],
        _given: &'a PresentedMac,
    ) -> BoxFuture<'a, Result<bool, Refusal>> {
        let said = lock(&self.signed).pop_front().unwrap_or(Ok(true));
        Box::pin(async { said })
    }

    fn job(&self, job: Job, body: Vec<u8>) -> BoxFuture<'_, Result<Reply, Refusal>> {
        let reply = self.answer(job, &body);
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
        for chunk in piece.chunks(MAX_FRAME_BYTES) {
            if let Frame::Data(bytes) = self.cross(from, Frame::Data(chunk.to_vec()))? {
                let bytes_taken = bytes.len() as u64;
                self.cross(to, Flow::Ack { bytes: bytes_taken }.into())?;
                taken.extend(bytes);
            }
        }
        Ok(taken)
    }

    fn job(&mut self, job: Job, body: &[u8]) -> Result<Asked, WireRefusal> {
        let has_body = matches!(job, Job::Send { .. });
        let read = self.cross(End::Home, job.into())?;
        let taken = self.data(End::Home, body)?;
        if has_body {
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

    fn answer(
        &mut self,
        answer: Answer,
        body: Vec<Vec<u8>>,
    ) -> Result<(Answer, Vec<Vec<u8>>), WireRefusal> {
        let read = self.cross(End::Teller, answer.into())?;
        let pieces = body.iter().map(|piece| self.data(End::Teller, piece));
        let body = pieces.collect::<Result<_, _>>()?;
        if !self.home.done() {
            self.cross(End::Teller, Flow::End.into())?;
        }
        match read {
            Frame::Control(control) => match *control {
                prima::teller::Control::Answer(answer) => Ok((answer, body)),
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
