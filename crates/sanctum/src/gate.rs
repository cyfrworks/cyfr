// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The Gate: a caller's proof and a name in, one use of that right out.

use std::collections::BTreeSet;
use std::fmt;
use std::marker::PhantomData;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock, PoisonError};

use arca::{
    AthanorGrant, EitherRead, Lane, ReadTx, SeatCheck, StandingRev, Store, Tx, WallTime, WriteTx,
};
use prima::digest::Digest;
use prima::json::{self, Members};
use prima::op::{
    Bound, Bounded, CameTo, IdempotencyKey, Measure, Misread, OutOfBounds, Reduces, Replay,
    ScopeClass,
};
use prima::task::{BoxFuture, Canceller, Token};
use prima::words::quoted;
use prima::{
    Actor, AthanorId, CardId, Catalog, Class, EntryId, GateRejection, Generation, Ingress, OpDecl,
    OpName, Operation, PersonId, Plane, Reason, Refusal, Revision, RunId, ScopeId, ScopeSet, Seq,
    SessionId, SharedThreadId, Stage, StandingId, Stream, StreamDecl, StreamName, ThreadRef,
    TurnId,
};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::value::RawValue;

use crate::Core;
use crate::cards::{Arguments, Confirmed};
use crate::deck;
use crate::devices::Connection;
use crate::live::{Holder, goes_on, holder};
use crate::ports::{Dispatch, Handlers, Place, Subscribe};
use crate::rates::{Counting, Tried};
use crate::room;
use crate::rows::{DecisionRow, Through};
use crate::source::{Event, Source, as_json};
use crate::tables::Rows;
use crate::taken::{self, Taking};
use crate::tally::Unsaid;

/// Who is calling. Every caller but an anonymous one is exactly one person's.
/// Sanctum itself found the person or the standing, and only it makes those.
/// An attempt and a step say who they are, and the Gate holds each to its
/// owner's rows.
#[derive(Clone)]
pub enum Caller {
    Anonymous(Ingress),
    /// A session or a device, with its person present.
    Person(PersonCaller),
    /// A chat, which acts for a person who is not there.
    Standing(StandingCaller),
    /// An open attempt of a run.
    Run(RunClaim),
    /// An open step of a turn.
    Turn(TurnClaim),
}

/// A person who is there: by the session of their browser, or by a device
/// that signs for them.
#[derive(Clone)]
pub struct PersonCaller {
    pub(crate) person: PersonId,
    pub(crate) ingress: Ingress,
    /// None for a device's own call.
    pub(crate) session: Option<Session>,
    /// The device that calls over a connection of its own.
    pub(crate) device: Option<Connection>,
}

impl PersonCaller {
    pub fn person(&self) -> PersonId {
        self.person
    }

    pub fn ingress(&self) -> Ingress {
        self.ingress
    }

    /// The session the call came in: what a kernel is told when it connects.
    pub fn session(&self) -> Option<&Session> {
        self.session.as_ref()
    }

    /// The device that calls, for one that does.
    pub fn device(&self) -> Option<&Connection> {
        self.device.as_ref()
    }
}

impl From<PersonCaller> for Caller {
    fn from(caller: PersonCaller) -> Self {
        Self::Person(caller)
    }
}

/// A signed-in session, as `People::session` found it. It is no right by
/// itself: whoever holds one ends what they do for it when it ends.
#[derive(Clone)]
pub struct Session {
    pub(crate) id: SessionId,
    pub(crate) going: Arc<Going>,
    /// As its row has it (`SessionRow::at_latest`).
    pub(crate) at_latest: Option<WallTime>,
}

/// How long one session, or one connection of a device, goes on: the same
/// for everyone who holds it.
pub(crate) struct Going {
    /// When it ends by itself, in Unix milliseconds.
    pub(crate) until: AtomicU64,
    pub(crate) over: Canceller,
    pub(crate) revoked: Token,
}

impl Going {
    pub(crate) fn until(expires_at: WallTime) -> Self {
        let (over, revoked) = Token::new();
        Self {
            until: AtomicU64::new(expires_at.0),
            over,
            revoked,
        }
    }

    pub(crate) fn expires_at(&self) -> WallTime {
        WallTime(self.until.load(Ordering::SeqCst))
    }

    /// Has it go on until `later`, if it would have ended before. One that
    /// is over stays over.
    pub(crate) fn extend(&self, later: WallTime) {
        self.until.fetch_max(later.0, Ordering::SeqCst);
    }

    /// Whether it is over at `now`. One that is found past its time is over
    /// for good, for everyone who holds it, though the clock be set back.
    /// Whoever has a session and a clock asks this, and compares neither.
    pub(crate) fn is_over(&self, now: WallTime) -> bool {
        if now >= self.expires_at() {
            self.over.cancel();
        }
        self.revoked.is_cancelled()
    }
}

impl Session {
    pub fn id(&self) -> SessionId {
        self.id
    }

    /// When it ends by itself. One that a device unlocked goes on for as
    /// long as the device is seen to stand, and one on a computer that isn't its
    /// person's while a page of it is open, so this moves while it is held.
    pub fn expires_at(&self) -> WallTime {
        self.going.expires_at()
    }

    /// Cancelled once the session has ended before its time: its person
    /// signed out, or their key or their place in the home is gone. At its
    /// time nothing wakes who waits, and whoever next looks at it cancels
    /// this.
    pub fn revoked(&self) -> &Token {
        &self.going.revoked
    }

    /// When it is over, by the time of the home whose rows `clock` has.
    pub fn ends(&self, clock: &Store) -> Ends {
        Ends::of(&self.going, clock)
    }
}

/// The session, or the one connection of a device, that something came by. It
/// is the same for everything that came by it and for nothing else, and gives
/// no right to any of it: an owner tells by it whose of several screens one
/// is, and how much one of them asks at once.
#[derive(Clone)]
pub struct CameBy(Arc<Going>);

impl PartialEq for CameBy {
    fn eq(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.0, &other.0)
    }
}

impl Eq for CameBy {}

/// A chat, as `Channels` found it.
#[derive(Clone)]
pub struct StandingCaller {
    pub(crate) standing: StandingId,
    pub(crate) person: PersonId,
    pub(crate) ingress: Option<Ingress>,
}

impl StandingCaller {
    /// Where its token was presented. None for a chat whose messages the home
    /// brings itself.
    pub fn ingress(&self) -> Option<Ingress> {
        self.ingress
    }
}

/// An attempt of a run, as Opus says one calls. The Gate believes none of it
/// until Opus's own rows say that this is the attempt it holds open, for
/// this person (`ExecutionFences`): when it decides, and again in every
/// transaction the call enters. `standing` is the one the run was started
/// by, if its person did not start it themselves. Opus says which it was,
/// and Sanctum's own rows say, at each of those times, whether it acts.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RunClaim {
    run: RunId,
    attempt: Generation,
    principal: PersonId,
    standing: Option<StandingId>,
}

impl RunClaim {
    pub const fn new(
        run: RunId,
        attempt: Generation,
        principal: PersonId,
        standing: Option<StandingId>,
    ) -> Self {
        Self {
            run,
            attempt,
            principal,
            standing,
        }
    }
}

/// A step of a turn, as Aqua says one calls. It is believed as a `RunClaim`
/// is, by Aqua's own rows and, for the standing it was started by, by
/// Sanctum's.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TurnClaim {
    turn: TurnId,
    fence: Generation,
    person: PersonId,
    standing: Option<StandingId>,
}

impl TurnClaim {
    pub const fn new(
        turn: TurnId,
        fence: Generation,
        person: PersonId,
        standing: Option<StandingId>,
    ) -> Self {
        Self {
            turn,
            fence,
            person,
            standing,
        }
    }
}

pub(crate) const NOT_OPEN: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("execution_superseded"),
    "What asked for this has ended or was restarted.",
)
.at(Stage::Who);

/// The attempt or the step a call was made in, with its fence.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Execution {
    Run { run: RunId, attempt: Generation },
    Turn { turn: TurnId, fence: Generation },
}

impl Caller {
    /// The attempt or the step that calls, for a caller that is one.
    pub fn execution(&self) -> Option<Execution> {
        match self {
            Self::Anonymous(_) | Self::Person(_) | Self::Standing(_) => None,
            Self::Run(claim) => Some(Execution::Run {
                run: claim.run,
                attempt: claim.attempt,
            }),
            Self::Turn(claim) => Some(Execution::Turn {
                turn: claim.turn,
                fence: claim.fence,
            }),
        }
    }

    /// The session the call came in, for a person's who has one.
    pub fn session(&self) -> Option<&Session> {
        match self {
            Self::Person(caller) => caller.session(),
            Self::Anonymous(_) | Self::Standing(_) | Self::Run(_) | Self::Turn(_) => None,
        }
    }

    /// The device that calls over its own connection, for one that does.
    pub fn device(&self) -> Option<&Connection> {
        match self {
            Self::Person(caller) => caller.device(),
            Self::Anonymous(_) | Self::Standing(_) | Self::Run(_) | Self::Turn(_) => None,
        }
    }

    pub fn plane(&self) -> Plane {
        match self {
            Self::Anonymous(_) | Self::Person(_) | Self::Standing(_) => Plane::External,
            Self::Run(_) => Plane::Run,
            Self::Turn(_) => Plane::Turn,
        }
    }

    /// Whose rights these are.
    pub fn person(&self) -> Option<PersonId> {
        match self {
            Self::Anonymous(_) => None,
            Self::Person(caller) => Some(caller.person),
            Self::Standing(caller) => Some(caller.person),
            Self::Run(claim) => Some(claim.principal),
            Self::Turn(claim) => Some(claim.person),
        }
    }

    /// The standing the caller acts by: a chat's own, or the one that started
    /// the attempt or the step. None for what a person does, or
    /// started, themselves.
    pub fn standing(&self) -> Option<StandingId> {
        match self {
            Self::Anonymous(_) | Self::Person(_) => None,
            Self::Standing(caller) => Some(caller.standing),
            Self::Run(claim) => claim.standing,
            Self::Turn(claim) => claim.standing,
        }
    }

    pub fn actor(&self) -> Option<Actor> {
        match self {
            Self::Anonymous(_) => None,
            Self::Person(caller) => Some(Actor::Person(caller.person)),
            Self::Standing(caller) => Some(Actor::Standing {
                id: caller.standing,
                person: caller.person,
            }),
            Self::Run(claim) => Some(Actor::Run {
                id: claim.run,
                principal: claim.principal,
            }),
            Self::Turn(claim) => Some(Actor::Turn {
                id: claim.turn,
                person: claim.person,
            }),
        }
    }
}

/// A call as it came, before anything of it is believed.
#[derive(Clone)]
pub struct RawCall {
    /// The arguments, as JSON text.
    pub args: Arc<RawValue>,
    /// The caller's own key for this call: the same call twice is one. It
    /// is an `IdempotencyKey`, or the call is refused.
    pub idem: Option<String>,
    /// The card whose signature the call was repeated with.
    pub confirmation: Option<CardId>,
    /// When whoever calls first made it under this key, for one who cannot say
    /// what came of that. Its key is kept for `IDEMPOTENCY_RETENTION_MS` and is
    /// free then, for this very call too: from then on it is not made, and
    /// nobody knows whether it was (`NOT_KNOWN`).
    pub first_at: Option<WallTime>,
}

impl RawCall {
    pub fn new(args: Arc<RawValue>) -> Self {
        Self {
            args,
            idem: None,
            confirmation: None,
            first_at: None,
        }
    }

    /// A call another part of the home makes, of arguments it holds.
    pub fn of<A: Serialize>(args: &A) -> Result<Self, Refusal> {
        as_json(args).map(|args| Self::new(args.into()))
    }
}

/// A stream's subject as it came.
#[derive(Clone)]
pub struct RawSubject(pub Arc<RawValue>);

/// What a call made by name is answered: the declared answer, as JSON, or why
/// there is none and which card would change that. Either has with it every
/// scope it was told from.
pub type Outcome = Result<Answered, GateRejection>;

/// A call's answer, and whose rows it was read from. Whoever passes the
/// answer on has read each of those scopes.
#[derive(Debug, Clone)]
pub struct Answered {
    pub answer: Box<RawValue>,
    /// The athanor or the shared thread the call reached, and whatever its
    /// owner said it drew on besides. Empty for a call that reached the
    /// home's own rows or nobody's.
    pub read: ScopeSet,
    /// The place, among all the home ever made, of the decision that let the
    /// call in: a later one has a later place, whatever a clock says. A call
    /// that repeats another under its key has that one's. None of a call that
    /// was not written down.
    pub place: Option<Seq>,
    /// Whether it repeats another under its key, and did nothing new.
    pub is_repeat: bool,
}

impl Answered {
    /// The answer's text.
    pub fn get(&self) -> &str {
        self.answer.get()
    }
}

/// An answer that drew on nobody's rows.
impl From<Box<RawValue>> for Answered {
    fn from(answer: Box<RawValue>) -> Self {
        Self {
            answer,
            read: ScopeSet::new(),
            place: None,
            is_repeat: false,
        }
    }
}

/// Whose rows a call or a subscription reaches: what its declaration says of
/// its scope, with the thread its arguments name.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Reach {
    /// The caller's own athanor.
    Own,
    /// One shared thread, which the caller sits in.
    Shared(SharedThreadId),
    /// The home's settings, or nobody's rows.
    Unscoped,
}

pub(crate) const NOWHERE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("not_found"),
    "There is nothing here.",
)
.at(Stage::Where);

/// A declaration says its rows are its caller's own, the home's or nobody's,
/// and its arguments name a shared thread: nothing says whose seat would be
/// read, so nothing is reached.
pub(crate) const MISDECLARED: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("scope_misdeclared"),
    prima::FAULT,
)
.at(Stage::Where);

impl Reach {
    /// Naming no thread, a call reaches its caller's own. A shared thread is
    /// reached only by what is declared to reach one: it is never taken for
    /// the caller's own rows, or for nobody's.
    fn of(scope: ScopeClass, thread: Option<ThreadRef>) -> Result<Self, Refusal> {
        match (scope, thread) {
            (ScopeClass::Athanor | ScopeClass::Thread, None | Some(ThreadRef::Own(_))) => {
                Ok(Self::Own)
            }
            (ScopeClass::Thread | ScopeClass::Shared, Some(ThreadRef::Shared(thread))) => {
                Ok(Self::Shared(thread))
            }
            (ScopeClass::Shared, None | Some(ThreadRef::Own(_))) => Err(NOWHERE),
            (ScopeClass::Home | ScopeClass::None, None | Some(ThreadRef::Own(_))) => {
                Ok(Self::Unscoped)
            }
            (
                ScopeClass::Athanor | ScopeClass::Home | ScopeClass::None,
                Some(ThreadRef::Shared(_)),
            ) => Err(MISDECLARED),
        }
    }
}

/// What a call or a subscription named.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Named {
    Operation(OpName),
    Stream(StreamName),
}

/// A call or a subscription as the Gate met it: what is decided on, and
/// what is written down of it. It holds the digest of what was asked where
/// that is compared with another's, and its text for no longer than a change
/// that defines something is made.
#[derive(Clone)]
pub(crate) struct Met {
    pub(crate) caller: Caller,
    pub(crate) named: Named,
    /// None until its arguments have been read.
    pub(crate) reach: Option<Reach>,
    /// Of the arguments' canonical form: the same call is one of the same
    /// name and digest. None of a call that holds no key and that nobody signs
    /// for, which is compared with no other.
    pub(crate) digest: Option<Digest>,
    /// None also of a call whose key is none (`KEY_UNREADABLE`).
    pub(crate) idem: Option<IdempotencyKey>,
    /// Whether its key is one call's: not for a call that may be made again
    /// as often as anyone likes, nor for one that leaves no row to hold it.
    pub(crate) once: bool,
    /// What it comes to as it changes something (`Operation::IF_CHANGED`).
    pub(crate) if_changed: Option<CameTo>,
    /// Whether an admitted call of it has a row: not of what its catalog
    /// entry says is not recorded, a read or what a person types into a
    /// program.
    pub(crate) recorded: bool,
    /// Whether it only takes authority away, once that is known
    /// (`room::only_takes_away`).
    pub(crate) reduces: bool,
    /// Whether it deletes what its person keeps and takes no authority away
    /// (`OpDecl::gives_room`).
    pub(crate) gives_room: bool,
    /// Whether it is let in while the home takes on nothing more
    /// (`room::takes_nothing_on`), once that is known.
    pub(crate) light: bool,
    /// The call that holds its key, as its caller was found: whoever makes
    /// that again is answered what it was.
    pub(crate) earlier: Option<Arc<DecisionRow>>,
    pub(crate) confirmation: Option<CardId>,
    /// When it was first made (`RawCall::first_at`).
    pub(crate) first_at: Option<WallTime>,
    /// The arguments of a change that defines something, or gives it back: what
    /// its card said of that is asked once more as the change is made. None for
    /// any other call.
    pub(crate) defining: Option<Arc<Members>>,
    /// What the call is counted as. None for one that is not counted here: a
    /// subscription, and what is not written down. What is typed into a
    /// program is counted by its owner, for the session it is typed into
    /// (`Allowance`).
    pub(crate) tried: Option<Tried>,
    pub(crate) alone: Alone,
}

/// The card that a call waits for, or answers, and whom that is asked of, once
/// it is known that this is one device or session alone (`deck::is_asked_of`).
/// Nobody else is told of the call while the card goes on.
#[derive(Clone, Default)]
pub(crate) struct Alone(Arc<OnceLock<(Through, CardId)>>);

impl Alone {
    pub(crate) fn is_of(&self, through: Option<Through>, card: CardId) {
        if let Some(through) = through {
            let _ = self.0.set((through, card));
        }
    }

    pub(crate) fn whose(&self) -> Option<Through> {
        self.0.get().map(|it| it.0)
    }

    pub(crate) fn card(&self) -> Option<CardId> {
        self.0.get().map(|it| it.1)
    }
}

/// The digest of a call's arguments. A text with no canonical form is
/// refused before it is a call, and written down by its bytes.
pub(crate) fn digest(args: &RawValue) -> Digest {
    let text = args.get().as_bytes();
    let canonical = json::read(text)
        .ok()
        .and_then(|value| Digest::of_json(&value).ok());
    canonical.unwrap_or_else(|| Digest::of(text))
}

impl Met {
    /// Whether it was first made so long before `now` that nothing says any
    /// more what came of it. It is asked where no row holds its key.
    pub(crate) fn is_forgotten(&self, now: WallTime) -> bool {
        let since = self.first_at.map(|first| now.0.saturating_sub(first.0));
        self.once && since.is_some_and(|since| since >= IDEMPOTENCY_RETENTION_MS)
    }

    fn call(caller: &Caller, name: OpName, raw: &RawCall) -> Self {
        Self {
            idem: raw.idem.as_deref().and_then(IdempotencyKey::parse),
            confirmation: raw.confirmation,
            first_at: raw.first_at,
            ..Self::of(caller, Named::Operation(name))
        }
    }

    fn subscription(caller: &Caller, name: StreamName) -> Self {
        Self::of(caller, Named::Stream(name))
    }

    fn of(caller: &Caller, named: Named) -> Self {
        Self {
            caller: caller.clone(),
            named,
            reach: None,
            digest: None,
            idem: None,
            once: false,
            if_changed: None,
            recorded: true,
            reduces: false,
            gives_room: false,
            light: false,
            earlier: None,
            confirmation: None,
            first_at: None,
            defining: None,
            tried: None,
            alone: Alone::default(),
        }
    }
}

/// What the home's rows say of a caller it let through.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Found {
    pub(crate) person: PersonId,
    pub(crate) athanor: AthanorId,
    /// The standing it acts by (`Caller::standing`).
    pub(crate) via: Option<StandingId>,
    /// The device or the session it calls by itself. None for whatever acts for
    /// its person.
    pub(crate) through: Option<Through>,
    /// The revisions of the rows it stood on.
    pub(crate) standing: StandingRev,
}

impl Found {
    /// Where the person who answers a card by this call is: in the chat it came by, or
    /// where they call from themselves.
    pub(crate) fn answers_at(&self) -> Option<Through> {
        self.via.map(Through::Chat).or(self.through)
    }
}

/// A decision's own row.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub(crate) struct RecordId(pub(crate) u64);

/// The admitted calls being answered now, by their rows. A row without an
/// ending is one of these, or was left so by whatever interrupted it.
#[derive(Clone, Default)]
pub(crate) struct AtWork(Arc<Mutex<BTreeSet<RecordId>>>);

impl AtWork {
    /// Says that the call of `record` is being answered, for as long as what
    /// this returns is kept.
    pub(crate) fn begin(&self, record: RecordId) -> Working {
        self.held().insert(record);
        Working {
            record,
            all: self.clone(),
        }
    }

    pub(crate) fn has(&self, record: RecordId) -> bool {
        self.held().contains(&record)
    }

    pub(crate) fn count(&self) -> u64 {
        self.held().len() as u64
    }

    fn held(&self) -> std::sync::MutexGuard<'_, BTreeSet<RecordId>> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

/// One call being answered. Dropped before its ending is written, the call
/// was interrupted.
pub(crate) struct Working {
    record: RecordId,
    all: AtWork,
}

impl Drop for Working {
    fn drop(&mut self) {
        self.all.held().remove(&self.record);
    }
}

/// What writing a decision down found.
pub(crate) enum Recorded {
    /// It is the first of its key, or has none. One that has no row yet is
    /// written down by how it ends: what is not recorded, and one that a home
    /// without room lets in.
    First(Option<Working>),
    /// The same of a call that only takes authority away. It is written down
    /// where it takes something.
    Takes(Arc<Taking>),
    /// The same call under the same key was answered before, and well: by the
    /// row that holds the key, from what was read in these scopes.
    Again(RecordId, ScopeSet),
}

/// The same call is still being answered.
pub(crate) const STILL_AT_WORK: Refusal = Refusal::new(
    Class::Unavailable,
    prima::refusal::STILL_AT_WORK,
    "This is still in progress. Check again in a moment.",
)
.at(Stage::Once);
/// The same call was admitted, and how it ended was never written.
pub(crate) const NOT_KNOWN: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("answer_lost"),
    "This may or may not have been done. Check before you try again.",
)
.at(Stage::Once);
/// What a call came with for its key is no `IdempotencyKey`. Nothing of it
/// is kept.
const KEY_UNREADABLE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("idempotency_key_unreadable"),
    "The request's ID isn't valid.",
)
.at(Stage::Known);
/// The call's key is another call's.
pub(crate) const KEY_TAKEN: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("idempotency_key_reused"),
    "The request's ID was already used for another one.",
)
.at(Stage::Once);
/// The same call was answered, and whoever asks cannot be told what.
pub(crate) const ANSWERED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("already_answered"),
    "This was already done.",
)
.at(Stage::Once);

/// How an admitted call ended, for its record.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Ended {
    /// None when it was answered.
    pub(crate) refused: Option<Refusal>,
    /// What it came to, if it was answered.
    pub(crate) came_to: Option<CameTo>,
    /// What the answer was read from, or the refusal told from.
    pub(crate) read: ScopeSet,
    /// Whether the call got into no transaction: every one it tried refused
    /// it, because the right it stood on had ended.
    pub(crate) shut_out: bool,
}

impl Ended {
    /// Whether the call's key is free again. A call that every transaction
    /// it tried refused, because the right it stood on had ended, did
    /// nothing, and whoever makes it again with a right that stands is not
    /// answered with that ending. One that entered any is its owner's to
    /// answer for, whatever it ended with, and so is one its owner refused
    /// without trying any: made again, it is refused so again.
    pub(crate) fn frees_key(&self) -> bool {
        self.refused.is_some() && self.shut_out
    }
}

/// What became of an admitted call's tries to enter a transaction. The
/// Gate keeps it beside the call it handed to its owner.
#[derive(Default)]
pub(crate) struct Footing {
    entered: AtomicBool,
    refused: AtomicBool,
    /// What the call's owner said it drew on beside the rows it reached.
    drawn: Mutex<ScopeSet>,
}

impl Footing {
    fn note<T>(&self, tried: &Result<T, Refusal>) {
        let which = if tried.is_ok() {
            &self.entered
        } else {
            &self.refused
        };
        which.store(true, Ordering::Relaxed);
    }

    fn shut_out(&self) -> bool {
        self.refused.load(Ordering::Relaxed) && !self.entered.load(Ordering::Relaxed)
    }

    fn draws(&self, scope: ScopeId) {
        let mut drawn = self.drawn.lock();
        drawn
            .as_mut()
            .unwrap_or_else(|held| held.get_mut())
            .insert(scope);
    }

    /// What the call's owner said it drew on. A refusal is told from that and
    /// nothing else: the call may have got to none of the rows it names.
    fn drawn(&self) -> ScopeSet {
        let drawn = self.drawn.lock().unwrap_or_else(PoisonError::into_inner);
        drawn.clone()
    }

    /// Everything an answer drew on: the rows `reach` names in `athanor`'s
    /// person's reach, and what its owner added.
    pub(crate) fn read(&self, reach: Reach, athanor: AthanorId) -> ScopeSet {
        let mut read = self.drawn();
        match reach {
            Reach::Own => read.insert(ScopeId::Athanor(athanor)),
            Reach::Shared(thread) => read.insert(ScopeId::Shared(thread)),
            Reach::Unscoped => {}
        }
        read
    }
}

/// What a right to a person's rows stands on: the rows that were found, the
/// session or the device's connection it was asked for in and the attempt or
/// the step that asked. All of it is held to what is so in every transaction
/// that uses the right.
#[derive(Clone)]
pub(crate) struct Basis {
    pub(crate) found: Found,
    pub(crate) session: Option<Session>,
    pub(crate) device: Option<Connection>,
    pub(crate) execution: Option<Execution>,
    /// What is written down of the call as it takes something, for one that
    /// only takes away.
    pub(crate) taking: Option<Arc<Taking>>,
    /// Whether it is a right to something that only takes authority away
    /// (`room::only_takes_away`). Whoever is paused while their account
    /// cannot be read still has that: nothing keeps a person from ending
    /// what is theirs.
    pub(crate) reduces: bool,
    /// Whether it is a right to what is the home's own, which its person has
    /// for as long as they administer the home.
    pub(crate) of_the_home: bool,
}

impl Basis {
    /// How long what it was asked for in goes on.
    fn going(&self) -> Option<&Arc<Going>> {
        let device = self.device.as_ref().map(|it| &it.going);
        self.session.as_ref().map(|it| &it.going).or(device)
    }

    fn came_by(&self) -> Option<CameBy> {
        self.going().cloned().map(CameBy)
    }
}

/// What an admitted call stands on.
#[derive(Clone)]
pub(crate) struct Admission {
    pub(crate) basis: Basis,
    pub(crate) named: OpName,
    pub(crate) actor: Actor,
    /// As its call was met (`Met::digest`).
    pub(crate) digest: Option<Digest>,
    pub(crate) key: Option<CallKey>,
    pub(crate) confirmation: Option<CardId>,
    /// Whether it was let in with no room for its row, though its catalog
    /// entry says it has one. It changes nothing then, whatever room there is
    /// by the time it is answered.
    pub(crate) unwritten: bool,
    /// The arguments of a change that defines something, or gives it back: what
    /// its card said of that is asked once more as the change is made. None for
    /// any other call.
    pub(crate) defining: Option<Arc<Members>>,
    pub(crate) alone: Alone,
}

/// What an owner keeps and finds a call's answer by: the person the caller's
/// key is of, since two people's calls under one text are two calls, and the
/// claim the Gate gave that key.
///
/// A claim is good for `IDEMPOTENCY_RETENTION_MS`. Every repeat within it is
/// handed the same `key`. A call that comes under the same text later has a
/// claim of its own, and so another `key`: it meets nothing an owner still
/// keeps of the last one, whatever that kept it unique by.
///
/// The `key` is the caller's own text, `/` and the claim's number, so that an
/// owner can be asked for what was done under the text alone, by whoever
/// called and was never answered.
#[derive(Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct CallKey {
    person: PersonId,
    key: String,
    claim: RecordId,
}

/// Its size and never its text, which is the caller's to choose.
impl fmt::Debug for CallKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "a call key of {} bytes", self.key.len())
    }
}

impl CallKey {
    fn of(person: PersonId, given: &IdempotencyKey, claim: RecordId) -> Self {
        let key = format!("{}/{}", given.as_str(), claim.0);
        Self { person, key, claim }
    }

    pub fn person(&self) -> PersonId {
        self.person
    }

    pub fn key(&self) -> &str {
        &self.key
    }

    /// The caller's own text for it, which other claims may have too.
    pub fn given(&self) -> &str {
        let given = self.key.rsplit_once('/');
        given.map_or("", |(given, _)| given)
    }
}

/// Decides. The one that ships reads the home's rows; `testing` has one that
/// answers what a test tells it.
///
/// What is admitted is written by the one `record`, and whatever ended with no
/// row of its own by the one `keep`: a call that names nothing, one that does
/// not read, one refused by a row, one its owner refused of which nothing was
/// written, and one that changed nothing alike. Nobody's call is refused and
/// counted, and comes to neither (`Gate::refuse_recorded`).
use crate::cards::Asking;
use crate::flow::Speaking;
use crate::reactions::Reacting;
use crate::shared_threads::Seats;
use crate::shares::Sharing;
use crate::standings::Acting;
use crate::vault::Keeping;

/// Whether work of a person's may begin or go on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GoOn {
    Now,
    /// Once their account is read again (`PERSON_RESUMED`).
    Later,
    /// What started it acts no more, the home lets them in no more, or their
    /// account was closed since it was asked for.
    Never,
}

pub(crate) trait Judge:
    Seats + Acting + Sharing + Keeping + Asking + Speaking + Reacting + Counting + Send + Sync
{
    /// Who, whose, where and may, as `tx` has them. The Gate holds what is
    /// found to the caller's session and to the fence of its attempt or step
    /// on that same snapshot, and asks there whether the home has room.
    fn admit(
        &self,
        core: &Core,
        tx: &ReadTx<'_>,
        decl: &'static OpDecl,
        met: &Met,
    ) -> Result<Found, Refusal>;

    /// Fresh, asked of a change its person signs for. One without a
    /// signature is answered with the card that asks for it, which shows
    /// what `asked` says (`cards::preview`). The card's row keeps that, and
    /// no decision does. A call whose signature was used is not asked this
    /// (`deck::is_used`).
    fn fresh<'a>(
        &'a self,
        core: &'a Arc<Core>,
        decl: &'static OpDecl,
        met: &'a Met,
        basis: &'a Basis,
        asked: Arguments<'a>,
    ) -> BoxFuture<'a, Result<(), GateRejection>>;

    /// The same steps for a stream of `met`'s reach.
    fn open(
        &self,
        core: &Core,
        tx: &ReadTx<'_>,
        decl: &'static StreamDecl,
        met: &Met,
    ) -> Result<Found, Refusal>;

    /// What is cancelled once `person` may act no more, by `via` or at all,
    /// or sits in `thread` no more. It says nothing of a right that ended
    /// before: whoever is to be told takes it first, and reads the rows
    /// after.
    fn watch(
        &self,
        core: &Core,
        person: PersonId,
        via: Option<StandingId>,
        thread: Option<SharedThreadId>,
    ) -> Token;

    /// Once and recorded, in one write, of a call every step before let
    /// through. The key of a call that is made `once` is its person's, and an
    /// admitted call holds it. One that is refused does not: a call that
    /// waited for a card is made again under the same.
    ///
    /// The row of an admitted call is `core.at_work`'s from the very write
    /// that makes it. Of a call whose key is held, one with other arguments
    /// is `KEY_TAKEN`. One whose first has no ending is `STILL_AT_WORK` while
    /// that is being answered and `NOT_KNOWN` after. One whose first was
    /// refused by its owner is refused so again, and one whose first was
    /// answered is `Recorded::Again`, with what that was read from. One that
    /// says it was made before the time a key is kept, and whose key nothing
    /// holds, is `NOT_KNOWN` too (`RawCall::first_at`). A decision that cannot
    /// be written is not made.
    ///
    /// Of a call that only takes authority away nothing is written here, and
    /// nothing is waited for but what its key says: it is
    /// `Recorded::Takes`, and its decision is written with what it takes.
    ///
    /// It is counted first (`Counting`). One whose caller made the last they
    /// may of this minute meanwhile is refused.
    fn record<'a>(
        &'a self,
        core: &'a Arc<Core>,
        met: &'a Met,
        basis: &'a Basis,
        footing: &'a Arc<Footing>,
    ) -> BoxFuture<'a, Result<Recorded, GateRejection>>;

    /// Writes down how `met`, which has no row, ended: with nothing changed
    /// and answered so, or refused, whichever step or owner refused it. Past
    /// what its caller has in an hour, and where it cannot be written, it is
    /// counted (`tally`). It stands either way. One that waits for a card had
    /// room, and is counted as a call too.
    fn keep<'a>(
        &'a self,
        core: &'a Arc<Core>,
        met: &'a Met,
        ended: Result<Option<CameTo>, &'a Refusal>,
    ) -> BoxFuture<'a, ()>;

    /// What counts `met`, which was let in and has no row, unless something
    /// says what became of it before that goes.
    fn unsaid(&self, core: &Arc<Core>, met: &Met) -> Option<Unsaid>;

    /// Writes how the call of `record` ended, in the `lane` such calls are
    /// recorded in. One that is never written is what `uncertain`
    /// is said of, and one that ended because its right had holds its key no
    /// more (`Ended::frees_key`).
    fn finish<'a>(
        &'a self,
        core: &'a Arc<Core>,
        record: RecordId,
        lane: Lane,
        ended: Ended,
    ) -> BoxFuture<'a, ()>;

    /// Whose: `person` as `rows` have them now, with their athanor and the
    /// standing `via` they act by, for whoever goes on with what that
    /// person started.
    fn whose(
        &self,
        rows: &Rows<'_, '_>,
        person: PersonId,
        via: Option<StandingId>,
    ) -> Result<Found, Refusal>;

    /// Whether work of `person`'s, started by the standing `via` if it was by
    /// one, may begin or go on as `rows` have both now.
    fn may_go_on(
        &self,
        rows: &Rows<'_, '_>,
        person: PersonId,
        via: Option<StandingId>,
        record: Seq,
    ) -> Result<GoOn, Refusal>;

    /// Whether whoever was `found` is let ask for what is the home's own
    /// (`Admitted::administers`): their person, and the standing they act
    /// by or were started by.
    fn administers(&self, rows: &Rows<'_, '_>, found: &Found) -> Result<bool, Refusal>;

    /// Whether what `basis` stood on still stands, as `rows` have it: the
    /// rows it was found by, its session's own, and that its person
    /// administers the home where it is a right to the home's own. That its
    /// owner holds an attempt or a step open is the Gate's to ask.
    fn stands(&self, rows: &Rows<'_, '_>, basis: &Basis) -> Result<StandingRev, Refusal>;
}

impl Core {
    /// The person's own athanor, if all the right stands on is so in `tx`:
    /// the session or the connection goes on, the rows it was found by are the same, and the
    /// attempt or the step is the one its owner holds open.
    pub(crate) fn enter<'x>(
        &self,
        tx: &impl Tx<'x>,
        basis: &Basis,
    ) -> Result<AthanorGrant<'x>, Refusal> {
        if basis.going().is_some_and(|it| it.is_over(tx.now())) {
            return Err(ENDED);
        }
        let found = &basis.found;
        let standing = match self.judge.stands(&self.rows(tx), basis) {
            // What waits for an account to be read again waits for nothing
            // where that was closed since.
            Err(why) if crate::people::is_paused(&why) && self.is_closed_on(tx, basis)? => {
                return Err(ENDED);
            }
            standing => standing?,
        };
        let grant = AthanorGrant::mint(&self.cap, tx, found.athanor, standing);
        if let Some(execution) = basis.execution {
            // The owner's rows are its person's own: an attempt or a step of
            // anyone else is not among them.
            let rows = tx.read_athanor(&grant);
            if !self.fences.holds(&rows, execution)? {
                return Err(NOT_OPEN);
            }
            // Whoever does it was cancelled as the account was closed, unless
            // they had not begun to: the account may be read again by now.
            if let Some(record) = self.fences.asked_by(&rows, execution)?
                && crate::live::is_closed_since(&self.rows(tx), found.person, record)?
            {
                return Err(ENDED);
            }
        }
        // Counted and written down for whoever answers the call, whichever
        // crate that is: none of them writes in a transaction it did not
        // enter here.
        if basis.reduces
            && let Some(tx) = tx.writes()
        {
            taken::enters(self, tx, basis.taking.as_ref())?;
        }
        Ok(grant)
    }

    /// Whether the account of whoever `basis` found was closed since what they
    /// do was asked for, of an attempt or a step that is open.
    fn is_closed_on<'x>(&self, tx: &impl Tx<'x>, basis: &Basis) -> Result<bool, Refusal> {
        let (Some(execution), found) = (basis.execution, &basis.found) else {
            return Ok(false);
        };
        let grant = AthanorGrant::mint(&self.cap, tx, found.athanor, found.standing);
        let rows = tx.read_athanor(&grant);
        if !self.fences.holds(&rows, execution)? {
            return Ok(false);
        }
        match self.fences.asked_by(&rows, execution)? {
            Some(record) => crate::live::is_closed_since(&self.rows(tx), found.person, record),
            None => Ok(false),
        }
    }

    /// Where the step of a turn that calls may act, if all the right stands
    /// on is so in `tx`. None for a person who calls themselves. An attempt
    /// of a run has no place, and is refused rather than taken for a person.
    fn place<'x>(&self, tx: &impl Tx<'x>, basis: &Basis) -> Result<Option<Place>, Refusal> {
        let own = self.enter(tx, basis)?;
        let Some(execution) = basis.execution else {
            return Ok(None);
        };
        let place = self.fences.place(&tx.read_athanor(&own), execution)?;
        place.map(Some).ok_or(NOT_OPEN)
    }

    /// The person's seat in `thread`, if they have one in `tx` and could
    /// enter their own athanor in it.
    pub(crate) fn seat<'x>(
        &self,
        tx: &impl Tx<'x>,
        basis: &Basis,
        thread: SharedThreadId,
    ) -> Result<SeatCheck<'x>, Refusal> {
        let own = self.enter(tx, basis)?;
        let person = basis.found.person;
        let standing = self.judge.seated(&self.rows(tx), person, thread)?;
        drop(own);
        Ok(SeatCheck::mint(&self.cap, tx, thread, person, standing))
    }

    /// The person's seat in every thread they have one in, where `seat` would
    /// answer each.
    pub(crate) fn seats<'x>(
        &self,
        tx: &impl Tx<'x>,
        basis: &Basis,
    ) -> Result<Vec<SeatCheck<'x>>, Refusal> {
        let own = self.enter(tx, basis)?;
        let person = basis.found.person;
        let sits_in = self.judge.sits_in(&self.rows(tx), person)?;
        drop(own);
        let seats = sits_in.into_iter();
        Ok(seats
            .map(|(thread, standing)| SeatCheck::mint(&self.cap, tx, thread, person, standing))
            .collect())
    }

    /// What `caller`'s right stands on, which is so in `tx`: the rows that
    /// were found there, the session it calls in and the attempt or the
    /// step it is, for what is declared to reach `scope`.
    fn stands(
        &self,
        tx: &ReadTx<'_>,
        caller: &Caller,
        found: Found,
        (scope, reduces): (ScopeClass, bool),
    ) -> Result<Basis, Refusal> {
        let basis = Basis {
            found,
            session: caller.session().cloned(),
            device: caller.device().cloned(),
            execution: caller.execution(),
            taking: None,
            reduces,
            of_the_home: scope == ScopeClass::Home,
        };
        self.enter(tx, &basis).map(drop)?;
        Ok(basis)
    }

    /// What an attempt or a step that goes on by itself stands on in `tx`:
    /// its person as the rows have them now, the standing it was started
    /// by, and no session. `enter` and `seat` hold it to its owner's fence.
    pub(crate) fn continuing<'x>(
        &self,
        tx: &impl Tx<'x>,
        person: PersonId,
        claim: Execution,
        standing: Option<StandingId>,
    ) -> Result<Basis, Refusal> {
        let found = self.judge.whose(&self.rows(tx), person, standing)?;
        Ok(Basis {
            found,
            session: None,
            device: None,
            execution: Some(claim),
            taking: None,
            reduces: false,
            of_the_home: false,
        })
    }

    /// `person`'s athanor for whoever looks after the work `claim`, which is
    /// still open: to end it, or to ask whether it may go on. It is no right
    /// to go on with it: neither what started it nor whether their account was
    /// read is asked.
    pub(crate) fn looks_after<'x>(
        &self,
        tx: &WriteTx<'x>,
        person: PersonId,
        claim: Execution,
    ) -> Result<AthanorGrant<'x>, Refusal> {
        let found = self.judge.whose(&self.rows(tx), person, None)?;
        let grant = AthanorGrant::mint(&self.cap, tx, found.athanor, found.standing);
        if self.fences.holds(&tx.read_athanor(&grant), claim)? {
            Ok(grant)
        } else {
            Err(NOT_OPEN)
        }
    }

    /// The rows of `reach`, and never the right to them.
    fn read<'t, 'x>(
        &self,
        tx: &'t ReadTx<'x>,
        basis: &Basis,
        reach: Reach,
    ) -> Result<EitherRead<'t, 'x>, Refusal> {
        match reach {
            Reach::Own => Ok(EitherRead::Athanor(tx.athanor(&self.enter(tx, basis)?))),
            Reach::Shared(thread) => {
                let seat = self.seat(tx, basis, thread)?;
                Ok(EitherRead::Shared(tx.shared(&seat)))
            }
            Reach::Unscoped => Err(NO_ROWS),
        }
    }
}

/// The one way in.
#[derive(Clone)]
pub struct Gate {
    core: Arc<Core>,
    catalog: Arc<Catalog>,
    handlers: Arc<dyn Handlers>,
}

pub(crate) const NOT_HERE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("not_offered_here"),
    "This CYFR can't do that.",
)
.at(Stage::Known);
pub(crate) const NOBODY: Refusal = Refusal::new(
    Class::Unauthenticated,
    Reason::new("not_signed_in"),
    "Sign in first.",
)
.at(Stage::Who);
const MALFORMED: Reason = Reason::new("arguments_malformed");
const OUT_OF_BOUNDS: Reason = Reason::new("argument_out_of_bounds");
const MESSAGE_EMPTY: Reason = Reason::new("message_empty");

pub(crate) const fn malformed() -> Refusal {
    Refusal::new(
        Class::InvalidArgument,
        MALFORMED,
        "That request couldn't be read.",
    )
    .at(Stage::Shaped)
}

/// What a call is refused with whose arguments are none of its operation's:
/// it says which argument, by its label among `labels` or else by its name,
/// and what it may be, and never what it is.
fn misread(labels: &[(&str, &str)], why: &Misread, chat: bool) -> Refusal {
    let called = |argument: &str| {
        let label = labels.iter().find(|(name, _)| *name == argument);
        quoted(label.map_or(argument, |(_, label)| label))
    };
    let (reason, message) = match why {
        Misread::Malformed => return malformed(),
        Misread::Missing(argument) => (MALFORMED, format!("{} is missing.", called(argument))),
        Misread::Unreadable(argument) => {
            let message = format!("{} isn't in the right form.", called(argument));
            (MALFORMED, message)
        }
        Misread::OutOfBounds(out) if out.rule == Bound::MessageEmpty => (
            MESSAGE_EMPTY,
            if chat {
                "Write something to send in this chat.".to_owned()
            } else {
                bounded(&called(out.argument), out)
            },
        ),
        Misread::OutOfBounds(out) => (OUT_OF_BOUNDS, bounded(&called(out.argument), out)),
    };
    Refusal {
        class: Class::InvalidArgument,
        reason,
        message: message.into(),
        stage: Stage::Shaped,
    }
}

/// How `argument`, or what is in it, is outside its bounds, and what they are.
fn bounded(argument: &str, out: &OutOfBounds) -> String {
    use Measure::{Bytes, Characters, Items, Number};
    let what = if out.is_inside {
        format!("Something in {argument}")
    } else {
        argument.to_owned()
    };
    let s = |count: i128| if count == 1 { "" } else { "s" };
    match out.rule {
        Bound::Least(Characters | Items, 1) => format!("{what} is empty."),
        Bound::Least(Characters, n) => {
            format!("{what} is too short: at least {n} character{}.", s(n))
        }
        Bound::Most(Characters, n) => format!("{what} is too long: at most {n} character{}.", s(n)),
        Bound::Least(Items, n) => format!("{what} has too few: at least {n}."),
        Bound::Most(Items, n) => format!("{what} has too many: at most {n}."),
        Bound::Least(Bytes, n) => format!("{what} is too small: at least {n} byte{}.", s(n)),
        Bound::Most(Bytes, n) => format!("{what} is too large: at most {n} byte{}.", s(n)),
        Bound::Least(Number, n) => format!("{what} is too small: at least {n}."),
        Bound::Most(Number, n) => format!("{what} is too large: at most {n}."),
        Bound::NotObject => format!("{what} has to be a JSON object."),
        Bound::NotBase64url => format!("{what} has to be written in base64url."),
        Bound::MessageEmpty => "Write a message or attach a file.".to_owned(),
    }
}

/// The arguments `text` spells, held to their schema's bounds. A person is
/// told of one by its label, which is what they filled in. What calls for
/// them, or is a subscription, wrote its name.
fn shaped<A: DeserializeOwned + Bounded>(
    caller: &Caller,
    labels: &[(&str, &str)],
    text: &RawValue,
) -> Result<A, Refusal> {
    let labels = match caller.plane() {
        Plane::External => labels,
        Plane::Run | Plane::Turn => &[],
    };
    prima::op::read(text.get())
        .map_err(|why| misread(labels, &why, matches!(caller, Caller::Standing(_))))
}

/// Whether the home's catalog has it, answers it, and offers it where the
/// caller is.
fn known(held: bool, planes: &[Plane], caller: &Caller) -> Result<(), Refusal> {
    if held && planes.contains(&caller.plane()) {
        Ok(())
    } else {
        Err(NOT_HERE)
    }
}

impl Gate {
    pub(crate) fn new(core: Arc<Core>, handlers: Arc<dyn Handlers>) -> Self {
        Self {
            catalog: core.catalog.clone(),
            core,
            handlers,
        }
    }

    /// Every operation and stream of the home.
    pub fn catalog(&self) -> &Catalog {
        &self.catalog
    }

    /// Decides one call and records the decision, whatever it is. What
    /// it answers is good once: a call that was answered before under its
    /// key is refused here, and answered by `answer`.
    ///
    /// A type that implements `Operation` and is not in the home's catalog
    /// is no operation of it.
    pub async fn admit<O: Operation>(
        &self,
        caller: &Caller,
        raw: RawCall,
    ) -> Result<Admitted<O>, GateRejection> {
        let met = Met::call(caller, O::NAME, &raw);
        match self.pass(caller, raw).await? {
            Passed::First(call) => Ok(call),
            // Nobody is here to say what the first was answered.
            Passed::Repeat(..) => self.refuse_recorded(&met, Err(ANSWERED.into())).await,
        }
    }

    async fn pass<O: Operation>(
        &self,
        caller: &Caller,
        raw: RawCall,
    ) -> Result<Passed<O>, GateRejection> {
        let mut met = Met::call(caller, O::NAME, &raw);
        met.recorded = O::DECL.recorded;
        met.gives_room = O::DECL.gives_room;
        met.once = met.recorded && met.idem.is_some() && O::DECL.replay != Replay::Safe;
        let is_compared = met.once || O::DECL.fresh.is_some();
        met.digest = is_compared.then(|| digest(&raw.args));
        met.if_changed = O::IF_CHANGED;
        if met.recorded {
            met.tried = Tried::call(caller, O::DECL);
        }
        let decided = self.decide::<O>(&mut met, &raw).await;
        let decided = decided.map_err(GateRejection::unhanded);
        let (args, reach, mut basis, actor) = self.refuse_recorded(&met, decided).await?;
        let (judge, footing) = (&self.core.judge, Arc::default());
        let recorded = judge.record(&self.core, &met, &basis, &footing).await;
        let recorded = self.refuse_recorded(&met, recorded).await?;
        // What it does first, or what its first was read from.
        let (claim, first) = match recorded {
            Recorded::Again(record, read) => (Some(record), Err(read)),
            Recorded::First(working) => (working.as_ref().map(|it| it.record), Ok(working)),
            Recorded::Takes(taking) => {
                basis.taking = Some(taking);
                (None, Ok(None))
            }
        };
        let has_a_row = claim.is_some() || basis.taking.is_some();
        let unwritten = O::DECL.recorded && !has_a_row;
        // Whatever holds no key is asked again as it is, and has none.
        let key = met.idem.as_ref().filter(|_| met.once).zip(claim);
        let key = key.map(|(given, claim)| CallKey::of(basis.found.person, given, claim));
        let core = self.core.clone();
        Ok(match (first, key) {
            (Err(read), Some(key)) => {
                let call = Repeat {
                    args,
                    basis,
                    reach,
                    key,
                    footing,
                    core,
                };
                Passed::Repeat(call, read)
            }
            // Without a key there is nothing it repeats.
            (Err(_), None) => {
                return self.refuse_recorded(&met, Err(ANSWERED.into())).await;
            }
            (Ok(working), key) => Passed::First(Admitted {
                args,
                reach,
                admission: Admission {
                    basis,
                    named: O::NAME,
                    actor,
                    digest: met.digest,
                    key,
                    confirmation: met.confirmation,
                    unwritten,
                    defining: met.defining.clone(),
                    alone: met.alone.clone(),
                },
                working,
                footing,
                allowed: Arc::default(),
                core,
            }),
        })
    }

    /// Every step before a call is written down.
    async fn decide<O: Operation>(
        &self,
        met: &mut Met,
        raw: &RawCall,
    ) -> Result<(O::Args, Reach, Basis, Actor), GateRejection> {
        known(self.catalog.holds::<O>(), O::DECL.planes, &met.caller)?;
        if raw.idem.is_some() && met.idem.is_none() {
            return Err(KEY_UNREADABLE.into());
        }
        let args = shaped(&met.caller, O::DECL.labels, &raw.args)?;
        let reach = Reach::of(O::DECL.scope, O::thread(&args))?;
        met.reach = Some(reach);
        // Every step that reads the home's rows reads one snapshot of them.
        let (core, asked, said) = (self.core.clone(), met.clone(), raw.args.clone());
        let found = self.core.store.read(move |tx| {
            let found = core.judge.admit(&core, tx, O::DECL, &asked)?;
            let rows = core.rows(tx);
            if let Some(card) = deck::answers_alone(&rows, O::DECL, &found, &said)? {
                asked.alone.is_of(found.through, card);
            }
            let reduces = room::only_takes_away(&core, &rows, O::DECL, &found, &said)?;
            let basis = core.stands(tx, &asked.caller, found, (O::DECL.scope, reduces))?;
            let earlier = match asked.idem.as_ref().filter(|_| asked.once) {
                Some(idem) => holder(&core, &rows, found.person, idem.as_str(), tx.now().0)?,
                None => Holder::Nobody,
            };
            let earlier = earlier.by().map(Arc::new);
            // What was done already takes nothing on by being asked again.
            let light = room::takes_nothing_on(O::DECL, reduces) || earlier.is_some();
            room::room(&core, &asked, reduces, light)?;
            let is_used = O::DECL.fresh.is_some() && deck::is_used(&rows, &asked, &found)?;
            Ok::<_, Refusal>((basis, light, earlier, is_used))
        });
        let (basis, light, earlier, is_used) = found.await?;
        (met.light, met.earlier) = (light, earlier);
        // What only takes authority away is not counted.
        met.reduces = basis.reduces;
        if met.reduces {
            met.tried = None;
        }
        let actor = met.caller.actor().ok_or(NOBODY)?;
        let judge = &self.core.judge;
        // A change is signed for by whoever can sign: a person, in their own
        // session or on their device. A turn's call of the same is asked about
        // by its owner, on a card its person answers each time.
        let signs = met.caller.plane() == Plane::External;
        if O::DECL.fresh.is_some() && !is_used && signs {
            let read = json::read(raw.args.get().as_bytes()).map_err(|_| malformed())?;
            let asked = Arguments::of(&read).ok_or_else(malformed)?;
            if deck::is_judged(O::DECL) {
                met.defining = Some(Arc::new(asked.0.clone()));
            }
            judge.fresh(&self.core, O::DECL, met, &basis, asked).await?;
        }
        Ok((args, reach, basis, actor))
    }

    /// Records a refusal and answers it, whichever step made it.
    ///
    /// One of nobody's call is counted and never written: whoever reaches
    /// the home at all can be refused as often as they like, and takes none
    /// of its storage by it.
    async fn refuse_recorded<T>(
        &self,
        met: &Met,
        decided: Result<T, GateRejection>,
    ) -> Result<T, GateRejection> {
        if let Err(why) = &decided {
            if met.caller.person().is_none() {
                self.core.nobodys.fetch_add(1, Ordering::Relaxed);
            } else {
                let judge = &self.core.judge;
                judge.keep(&self.core, met, Err(why.refusal())).await;
            }
        }
        decided
    }

    /// Admits one call, has `first` answer it and writes down how it ended.
    /// The same call again under its key is `repeat`'s to answer, from what
    /// `first` left in its caller's rows. Every call by name is answered
    /// here.
    pub async fn answer<O: Operation>(
        &self,
        caller: &Caller,
        raw: RawCall,
        first: impl FnOnce(Admitted<O>) -> BoxFuture<'static, Result<O::Answer, Refusal>>,
        repeat: impl FnOnce(Repeat<O>) -> BoxFuture<'static, Result<O::Answer, Refusal>>,
    ) -> Outcome {
        let mut met = Met::call(caller, O::NAME, &raw);
        let mut call = match self.pass::<O>(caller, raw).await? {
            Passed::First(call) => call,
            // What it is answered is the first call's record, which has
            // ended, and so is what that was read from, with whatever its
            // owner looked at anew. One that is refused is written down as any
            // refusal is. It was done, whatever trouble its answer is read in.
            Passed::Repeat(call, mut read) => {
                let place = Some(Seq(call.key.claim.0));
                let footing = call.footing.clone();
                let again = repeat(call).await;
                read.absorb(&footing.drawn());
                let again = again.map_err(|why| {
                    let why = GateRejection::from(why).unhanded();
                    why.told_from(read.clone())
                });
                let answer = as_json(&self.refuse_recorded(&met, again).await?)?;
                return Ok(Answered {
                    answer,
                    read,
                    place,
                    is_repeat: true,
                });
            }
        };
        // Kept here and not by the handler, so that the call is at work
        // until its ending is written or this is dropped without one.
        let (working, footing) = (call.working.take(), call.footing.clone());
        let (reach, athanor) = (call.reach, call.admission.basis.found.athanor);
        let taking = call.admission.basis.taking.clone();
        met.reach = Some(reach);
        met.alone = call.admission.alone.clone();
        // One that has a row says itself that it was let in, and of what is
        // not recorded nothing does.
        let judge = &self.core.judge;
        let unwritten = call.admission.unwritten;
        let unsaid = unwritten.then(|| judge.unsaid(&self.core, &met)).flatten();
        let unsaid = taking.as_ref().map(|it| &it.unsaid).or(unsaid.as_ref());
        let answer = first(call).await;
        let came_to = answer.as_ref().ok().and_then(O::comes_to);
        let outcome = answer.and_then(|answer| as_json(&answer));
        let read = match &outcome {
            Ok(_) => footing.read(reach, athanor),
            Err(_) => footing.drawn(),
        };
        if let Some(unsaid) = unsaid {
            unsaid.said();
        }
        let taken = taking.as_ref().and_then(|taking| taking.written());
        let record = working.as_ref().map(|working| working.record).or(taken);
        match (record, &outcome) {
            (Some(record), _) => {
                let ended = Ended {
                    refused: outcome.as_ref().err().cloned(),
                    shut_out: footing.shut_out(),
                    came_to: came_to.filter(|_| outcome.is_ok()),
                    read: read.clone(),
                };
                let lane = match taking {
                    Some(_) => Lane::Control,
                    None if O::DECL.gives_room => Lane::Room,
                    None => Lane::Audit,
                };
                judge.finish(&self.core, record, lane, ended).await;
            }
            // It took nothing, or it is what has no row: how it ended is what
            // there is to say.
            (None, Err(why)) => judge.keep(&self.core, &met, Err(why)).await,
            (None, Ok(_)) if O::DECL.recorded => {
                judge.keep(&self.core, &met, Ok(came_to)).await;
            }
            (None, Ok(_)) => {}
        }
        match outcome {
            Ok(answer) => Ok(Answered {
                answer,
                read,
                place: record.map(|it| Seq(it.0)),
                is_repeat: false,
            }),
            Err(why) => Err(GateRejection::from(why).told_from(read)),
        }
    }

    /// Decides one subscription, by what its subject names. It stands until
    /// what it stood on changes.
    pub async fn open<S: Stream>(
        &self,
        caller: &Caller,
        subject: RawSubject,
    ) -> Result<Grant<S>, Refusal> {
        let mut met = Met::subscription(caller, S::NAME);
        let decided = self.decide_stream::<S>(&mut met, &subject).await;
        let decided = decided.map_err(GateRejection::from);
        // A stream waits for no card: its rejection is its refusal.
        let refusal = |why: GateRejection| why.refusal().clone();
        let (subject, basis, revoked, reach) =
            self.refuse_recorded(&met, decided).await.map_err(refusal)?;
        self.core.judge.keep(&self.core, &met, Ok(None)).await;
        let going = basis.going();
        let ends = Ends {
            // Signing out ends what was opened in that session, and so does
            // the end of a device's connection, as losing the right does.
            revoked: going.map_or(revoked.clone(), |it| revoked.or(&it.revoked)),
            at: going.map(|it| it.expires_at()),
            going: going.map(|it| (it.clone(), self.core.store.clone())),
        };
        Ok(Grant {
            subject,
            basis,
            reach,
            ends,
            core: self.core.clone(),
            stream: PhantomData,
        })
    }

    async fn decide_stream<S: Stream>(
        &self,
        met: &mut Met,
        subject: &RawSubject,
    ) -> Result<(S::Subject, Basis, Token, Reach), Refusal> {
        known(
            self.catalog.holds_stream::<S>(),
            S::DECL.planes,
            &met.caller,
        )?;
        let subject: S::Subject = shaped(&met.caller, &[], &subject.0)?;
        let reach = Reach::of(S::DECL.scope, S::thread(&subject))?;
        met.reach = Some(reach);
        let thread = match reach {
            Reach::Shared(thread) => Some(thread),
            Reach::Own | Reach::Unscoped => None,
        };
        let judge = &self.core.judge;
        let revoked = met
            .caller
            .person()
            .map(|person| judge.watch(&self.core, person, met.caller.standing(), thread));
        let (core, asked) = (self.core.clone(), met.clone());
        let found = self.core.store.read(move |tx| {
            let found = core.judge.open(&core, tx, S::DECL, &asked)?;
            core.stands(tx, &asked.caller, found, (S::DECL.scope, false))
        });
        let basis = found.await?;
        Ok((subject, basis, revoked.ok_or(NOBODY)?, reach))
    }

    /// Whether `call` of `name` by `caller` only takes authority away, as the
    /// home stands now: by what its operation declares, and by what it says
    /// where that decides. Whoever takes in no more of a caller's calls asks
    /// this of one, and takes it all the same. It lets nobody in, and nothing
    /// of it is written down. False for one that cannot be looked at.
    pub async fn only_takes_away(&self, caller: &Caller, name: &OpName, call: &RawCall) -> bool {
        let (Some(decl), Some(person)) = (self.catalog.operation(name), caller.person()) else {
            return false;
        };
        match decl.reduces_authority {
            Reduces::Yes => return true,
            Reduces::No => return false,
            Reduces::ByCard | Reduces::ByArguments => {}
        }
        let (core, caller, said) = (self.core.clone(), caller.clone(), call.args.clone());
        let read = self.core.store.read(move |tx| {
            let rows = core.rows(tx);
            let mut found = core.judge.whose(&rows, person, caller.standing())?;
            // A card that only takes away is for whoever began it, and there alone.
            found.through = goes_on(&rows, person, caller.session(), caller.device())?;
            room::only_takes_away(&core, &rows, decl, &found, &said)
        });
        read.await.unwrap_or(false)
    }

    /// Makes one call by name, from any plane. A name the catalog does not
    /// have is refused here, and whoever owns any other admits the call and
    /// answers it.
    pub async fn dispatch(&self, caller: &Caller, name: OpName, raw: RawCall) -> Outcome {
        if self.catalog.operation(&name).is_none() {
            let met = Met::call(caller, name, &raw);
            return self.refuse_recorded(&met, Err(NOT_HERE.into())).await;
        }
        self.handlers
            .call(Dispatch {
                caller: caller.clone(),
                name,
                raw,
            })
            .await
    }

    /// Opens one stream by name, from after `after`.
    pub async fn subscribe(
        &self,
        caller: &Caller,
        name: StreamName,
        subject: RawSubject,
        after: Option<Seq>,
    ) -> Result<Subscription, Refusal> {
        if self.catalog.stream(&name).is_none() {
            let met = Met::subscription(caller, name);
            let refused = self.refuse_recorded::<Subscription>(&met, Err(NOT_HERE.into()));
            return refused.await.map_err(|why| why.refusal().clone());
        }
        self.handlers
            .subscribe(Subscribe {
                caller: caller.clone(),
                name,
                subject,
                after,
            })
            .await
    }
}

/// One admitted call. A handler takes it and nothing weaker, and only the
/// Gate makes one:
///
/// ```compile_fail
/// fn forge(args: sanctum::ops::ChannelPairArgs) -> sanctum::Admitted<sanctum::ops::ChannelPair> {
///     sanctum::Admitted { args }
/// }
/// ```
#[must_use]
pub struct Admitted<O: Operation> {
    args: O::Args,
    admission: Admission,
    reach: Reach,
    /// Its row, until its ending is written.
    working: Option<Working>,
    footing: Arc<Footing>,
    /// What its person let it do, for a turn's: with a credential of theirs as
    /// it was at that revision, if with any.
    allowed: Arc<OnceLock<Option<(EntryId, u64)>>>,
    core: Arc<Core>,
}

/// What a call that passed every step is.
enum Passed<O: Operation> {
    First(Admitted<O>),
    /// With what its first answer was read from.
    Repeat(Repeat<O>, ScopeSet),
}

impl<O: Operation> Admitted<O> {
    pub fn args(&self) -> &O::Args {
        &self.args
    }

    /// Whose rights these are.
    pub fn person(&self) -> PersonId {
        self.admission.basis.found.person
    }

    /// The rows the call was admitted by.
    pub(crate) fn found(&self) -> Found {
        self.admission.basis.found
    }

    /// What the call was admitted as.
    pub(crate) fn admission(&self) -> &Admission {
        &self.admission
    }

    /// The transaction it is in asks its person first, on `card`, and does
    /// nothing else.
    pub(crate) fn asks(&self, card: CardId) {
        if let Some(taking) = &self.admission.basis.taking {
            taking.asks(card);
        }
    }

    /// The transaction it is in is kept, and what it was asked for is refused.
    pub(crate) fn is_refused(&self, why: &Refusal) {
        if let Some(taking) = &self.admission.basis.taking {
            taking.is_refused(why);
        }
    }

    /// Who to write down as having acted.
    pub fn actor(&self) -> Actor {
        self.admission.actor
    }

    /// The attempt or the step that called. It is the one its owner holds
    /// open in every transaction this enters.
    pub fn execution(&self) -> Option<Execution> {
        self.admission.basis.execution
    }

    /// Whether a step of a turn called, whose person may have to be asked.
    pub fn is_by_a_turn(&self) -> bool {
        matches!(self.execution(), Some(Execution::Turn { .. }))
    }

    /// Its person let it do what it asks, from `tx`'s commit on.
    pub(crate) fn allows(&self, tx: &WriteTx<'_>, credential: Option<(EntryId, u64)>) {
        let allowed = self.allowed.clone();
        tx.after_commit(move || {
            // Asked twice in one call, it is one thing it was allowed.
            let _ = allowed.set(credential);
        });
    }

    /// What its person let this very call go out with, if they let it: a
    /// credential as it was at that revision, or none.
    pub(crate) fn goes_with(&self) -> Option<Option<(EntryId, u64)>> {
        self.allowed.get().copied()
    }

    /// The standing the call was made by (`Caller::standing`): a chat's own,
    /// or the one that started the attempt or the step that called. Whoever
    /// starts something that goes on by itself keeps it beside the person.
    pub fn standing(&self) -> Option<StandingId> {
        self.admission.basis.found.via
    }

    /// The same, and the revision by which it acts in `tx`
    /// (`Standings::acting`): whoever keeps what was asked for until it is done
    /// keeps both, and does it by no other.
    pub fn via(&self, tx: &WriteTx<'_>) -> Result<Option<(StandingId, Revision)>, Refusal> {
        let Some(id) = self.standing() else {
            return Ok(None);
        };
        let by = self.core.judge.acting(&self.core.rows(tx), id)?;
        Ok(Some((id, by.ok_or(ENDED)?)))
    }

    /// The session the call came in, for a person's who has one.
    pub fn session(&self) -> Option<&Session> {
        self.admission.basis.session.as_ref()
    }

    /// The device that called over its own connection, for one that did.
    pub(crate) fn device(&self) -> Option<&Connection> {
        self.admission.basis.device.as_ref()
    }

    /// What the call came by. None for one that nobody is there for: a
    /// chat's, a run's or a turn's.
    pub fn came_by(&self) -> Option<CameBy> {
        self.admission.basis.came_by()
    }

    /// The caller's own key for this call, if it has one: none for a call
    /// that only takes away, whose key is kept with what it takes. Its owner writes
    /// it beside what the call did, in the same transaction, and finds the
    /// answer by it when the call is repeated (`Repeat`).
    pub fn key(&self) -> Option<&CallKey> {
        self.admission.key.as_ref()
    }

    /// The caller's own athanor, if the right still stands in `tx`: the
    /// person, their session and the attempt or the step that called.
    pub fn enter<'x>(&self, tx: &impl Tx<'x>) -> Result<AthanorGrant<'x>, Refusal> {
        let entered = self.core.enter(tx, &self.admission.basis);
        self.footing.note(&entered);
        entered
    }

    /// Says, in the transaction that does it, that what the call does takes
    /// authority away, where its declaration does not: its owner alone sees it,
    /// by what it finds in its own rows. It changes nothing of how the call is
    /// admitted, and is counted once with whatever else the transaction takes.
    pub fn takes_away(&self, tx: &WriteTx<'_>) -> Result<(), Refusal> {
        Ok(self.core.rows_mut(tx).reduces()?)
    }

    /// The lane the call's change is written in. The Gate decided of its
    /// declaration and its arguments, before it was admitted, whether it
    /// only takes authority away (`room::only_takes_away`): one that does
    /// is written in the lane of such changes, which a home whose storage
    /// is depleted still takes. So is one that gives room back, in its own.
    pub fn lane(&self) -> Lane {
        if self.admission.basis.reduces {
            Lane::Control
        } else if O::DECL.gives_room {
            Lane::Room
        } else {
            Lane::Normal
        }
    }

    /// Whether the caller administers the home, as `tx` has it, if the right
    /// still stands there: whether what is the home's own is theirs to ask
    /// for. A chat of an administrator's does not, whatever its person may,
    /// and neither does a run or a turn that one started. It says nothing of anyone else, and it is asked again in
    /// each transaction that goes by it.
    pub fn administers<'x>(&self, tx: &impl Tx<'x>) -> Result<bool, Refusal> {
        drop(self.enter(tx)?);
        let judge = &self.core.judge;
        judge.administers(&self.core.rows(tx), &self.admission.basis.found)
    }

    /// The caller's seat in an open shared thread, if they have one in `tx`
    /// and the right still stands in it.
    pub fn seat<'x>(
        &self,
        tx: &impl Tx<'x>,
        thread: SharedThreadId,
    ) -> Result<SeatCheck<'x>, Refusal> {
        let seated = self.core.seat(tx, &self.admission.basis, thread);
        self.footing.note(&seated);
        seated
    }

    /// The caller's seat in every open shared thread they have one in, in the
    /// order of the threads' ids, if the right still stands in `tx`.
    pub fn seats<'x>(&self, tx: &impl Tx<'x>) -> Result<Vec<SeatCheck<'x>>, Refusal> {
        let seated = self.core.seats(tx, &self.admission.basis);
        self.footing.note(&seated);
        seated
    }

    /// Everything the attempt or the step that calls has drawn on, as `tx`
    /// has it, if the right still stands there: what the call writes was
    /// written from these. A person who calls themselves chose what to
    /// write, and nothing was read for them.
    pub fn read_scopes<'x>(&self, tx: &impl Tx<'x>) -> Result<ScopeSet, Refusal> {
        let grant = self.enter(tx)?;
        let Some(execution) = self.admission.basis.execution else {
            return Ok(ScopeSet::new());
        };
        let rows = tx.read_athanor(&grant);
        let read = self.core.fences.read_scopes(&rows, execution)?;
        read.ok_or(NOT_OPEN)
    }

    /// Fails for a turn that `thread` is not the place of (`place`), as if
    /// there were no such thread. An owner whose operation names one asks
    /// this before it opens anything: a seat there does not say that this turn
    /// was asked to act there. A person has no place, and goes by their right
    /// alone.
    pub fn acts_in<'x>(&self, tx: &impl Tx<'x>, thread: ThreadRef) -> Result<(), Refusal> {
        is_there(self.place(tx)?, thread)
    }

    /// Where the turn that calls may act, read under its live fence in `tx`:
    /// its own thread, and the one it was asked beside. None for a person's
    /// call.
    pub fn place<'x>(&self, tx: &impl Tx<'x>) -> Result<Option<Place>, Refusal> {
        let place = self.core.place(tx, &self.admission.basis);
        self.footing.note(&place);
        place
    }

    /// Says that what the call is told draws on `scope`, beside the rows an
    /// answer of it reached: whoever is told has read it too. It holds of a
    /// refusal as well, so an owner says it before it may refuse for what it
    /// found there.
    pub fn drew_on(&self, scope: ScopeId) {
        self.footing.draws(scope);
    }

    /// Uses up the signature the call was repeated with, in the transaction
    /// that makes the change it was given for, if the right still stands in
    /// it.
    pub fn consume_confirmation<'x>(&self, tx: &WriteTx<'x>) -> Result<Confirmed<'x>, Refusal> {
        drop(self.enter(tx)?);
        let judge = &self.core.judge;
        judge.confirmed(&self.core, tx, &self.admission)
    }
}

pub(crate) const ENDED: Refusal = Refusal::new(
    Class::Unauthenticated,
    Reason::new("right_ended"),
    "You can no longer do this here.",
)
.at(Stage::Whose);
const NO_ROWS: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("scope_without_rows"),
    prima::FAULT,
);

/// How long a call of `replay: keyed` is answered again under its key. The
/// Gate holds the key for as long from when it admitted the call, and an owner
/// keeps its answer for as long from when it gave it. Whichever goes first, no
/// call is done twice under one claim: a key whose answer is gone is
/// `unanswerable`, and one the Gate holds no more is another call's to have.
pub const IDEMPOTENCY_RETENTION_MS: u64 = 30 * 24 * 60 * 60 * 1_000;

/// A call that was answered before, made again under its key. Its owner says
/// what the answer was, from the rows its first call left for this person and
/// this key, and does nothing: this opens no transaction that writes.
///
/// ```compile_fail,E0308
/// fn act(call: &sanctum::Repeat<sanctum::ops::VaultPut>, tx: &arca::WriteTx<'_>) {
///     let _ = call.read(tx);
/// }
/// ```
///
/// An owner whose rows do not say any more answers `unanswerable`. The
/// decision's own record says only that the first call was answered, and
/// from whose rows.
#[must_use]
pub struct Repeat<O: Operation> {
    args: O::Args,
    basis: Basis,
    reach: Reach,
    key: CallKey,
    footing: Arc<Footing>,
    core: Arc<Core>,
}

impl<O: Operation> Repeat<O> {
    /// The same arguments as the first call's.
    pub fn args(&self) -> &O::Args {
        &self.args
    }

    pub fn person(&self) -> PersonId {
        self.basis.found.person
    }

    /// Whether a step of a turn called, whose person may have been asked.
    pub fn is_by_a_turn(&self) -> bool {
        matches!(self.basis.execution, Some(Execution::Turn { .. }))
    }

    /// Says that what is told draws on `scope` as well, which the first call
    /// may not have: of what its owner looks at as it is by now.
    pub fn drew_on(&self, scope: ScopeId) {
        self.footing.draws(scope);
    }

    /// What the first call was kept under.
    pub fn key(&self) -> &CallKey {
        &self.key
    }

    /// The rows the first call reached, if the right still stands in `tx`.
    pub fn read<'t, 'x>(&self, tx: &'t ReadTx<'x>) -> Result<EitherRead<'t, 'x>, Refusal> {
        self.core.read(tx, &self.basis, self.reach)
    }

    /// Fails as `Admitted::acts_in` does of a first call, in the snapshot that
    /// reads the kept answer.
    pub fn acts_in(&self, tx: &ReadTx<'_>, thread: ThreadRef) -> Result<(), Refusal> {
        is_there(self.core.place(tx, &self.basis)?, thread)
    }

    /// The caller's own athanor, if the right the first call stood on stands
    /// in `tx`: where a call that reaches a shared thread kept what it did
    /// among its caller's own. It is read there, and nothing is written:
    ///
    /// ```compile_fail,E0308
    /// fn act(call: &sanctum::Repeat<sanctum::ops::VaultPut>, tx: &arca::WriteTx<'_>) {
    ///     let _ = call.enter(tx);
    /// }
    /// ```
    pub fn enter<'x>(&self, tx: &ReadTx<'x>) -> Result<AthanorGrant<'x>, Refusal> {
        self.core.enter(tx, &self.basis)
    }

    /// Whether the right the first call stood on stands in `tx`, for a call
    /// that reaches nobody's rows: one that administers the home.
    pub(crate) fn stands<'x>(&self, tx: &impl Tx<'x>) -> Result<(), Refusal> {
        self.core.enter(tx, &self.basis).map(drop)
    }

    /// The refusal of a repeat whose first answer is nowhere any more. It was
    /// done, and what came of it is not known.
    pub const fn unanswerable() -> Refusal {
        NOT_KNOWN
    }
}

/// Fails unless `thread` is of `place`, or whoever calls has none.
fn is_there(place: Option<Place>, thread: ThreadRef) -> Result<(), Refusal> {
    match place {
        Some(place) if !place.is_of(thread) => Err(NOWHERE.at(Stage::Handler)),
        Some(_) | None => Ok(()),
    }
}

/// Answers a repeat of an operation that has no `repeat` of its own: one
/// that is never asked again. `cyfrd` binds it.
pub fn unrepeatable<O: Operation>(
    _call: Repeat<O>,
) -> BoxFuture<'static, Result<O::Answer, Refusal>> {
    Box::pin(async { Err(ANSWERED) })
}

/// When a subscription ends, whatever it still has to say.
#[derive(Clone, Default)]
pub struct Ends {
    /// Cancelled once the right is gone or its session has ended early.
    pub revoked: Token,
    /// When its session or its device's connection ends by itself, as it
    /// stood when this was opened. None for one that has neither.
    pub at: Option<WallTime>,
    /// How long that goes on, and the home whose time it goes by.
    going: Option<(Arc<Going>, Store)>,
}

impl Ends {
    pub(crate) fn of(going: &Arc<Going>, clock: &Store) -> Self {
        Self {
            revoked: going.revoked.clone(),
            at: Some(going.expires_at()),
            going: Some((going.clone(), clock.clone())),
        }
    }

    /// The same, or once `revoked` is cancelled.
    #[must_use]
    pub fn or(mut self, revoked: &Token) -> Self {
        self.revoked = self.revoked.or(revoked);
        self
    }

    /// Of a right that no time ends.
    pub fn by(revoked: Token) -> Self {
        Self {
            revoked,
            ..Self::default()
        }
    }

    /// When it ends by itself, as it stands now: a session that a device
    /// unlocked goes on for as long as the device does.
    pub fn expires_at(&self) -> Option<WallTime> {
        let going = self.going.as_ref();
        going.map(|(it, _)| it.expires_at()).or(self.at)
    }

    /// Whether either has come.
    pub fn have_come(&self) -> bool {
        let going = self.going.as_ref();
        self.revoked.is_cancelled() || going.is_some_and(|(it, clock)| it.is_over(clock.now()))
    }
}

/// One open subscription, to exactly what its subject named when it was
/// admitted.
///
/// It reads and does nothing else. There is no other thread to ask it for,
/// and no transaction that writes takes it:
///
/// ```compile_fail,E0308
/// fn write(grant: &sanctum::Grant<sanctum::ops::SystemCards>, tx: &arca::WriteTx<'_>) {
///     let _ = grant.read(tx);
/// }
/// ```
#[must_use]
pub struct Grant<S: Stream> {
    subject: S::Subject,
    basis: Basis,
    reach: Reach,
    ends: Ends,
    core: Arc<Core>,
    stream: PhantomData<fn() -> S>,
}

impl<S: Stream> Grant<S> {
    pub fn subject(&self) -> &S::Subject {
        &self.subject
    }

    /// Whose rights these are.
    pub fn person(&self) -> PersonId {
        self.basis.found.person
    }

    /// The rows the subscription was admitted by.
    pub(crate) fn found(&self) -> Found {
        self.basis.found
    }

    /// What the subscription was opened by, as `Admitted::came_by` says of a
    /// call.
    pub fn came_by(&self) -> Option<CameBy> {
        self.basis.came_by()
    }

    /// The standing the subscription was opened by, as `Caller::standing`
    /// says of a caller: the chat that reads, where one does.
    pub fn standing(&self) -> Option<StandingId> {
        self.basis.found.via
    }

    /// Cancelled once the right is gone, or the session it was opened in has
    /// ended early. The owner ends the stream then, and sends nothing more.
    pub fn revoked(&self) -> &Token {
        &self.ends.revoked
    }

    /// When the stream ends, for whoever carries it on.
    pub fn ends(&self) -> &Ends {
        &self.ends
    }

    /// The rows of the scope this was admitted to, if the right still stands
    /// in `tx` and its session goes on. What opens them stays here: a
    /// stream's owner is shown rows, and never holds the right to them.
    pub fn read<'t, 'x>(&self, tx: &'t ReadTx<'x>) -> Result<EitherRead<'t, 'x>, Refusal> {
        if self.ends.revoked.is_cancelled() {
            return Err(ENDED);
        }
        self.core.read(tx, &self.basis, self.reach)
    }

    /// Every shared thread its person has a seat in, where `read` would open
    /// their own athanor: a stream that is of one thread learns nothing of the
    /// others.
    pub fn seats(&self, tx: &ReadTx<'_>) -> Result<Vec<SharedThreadId>, Refusal> {
        if self.ends.revoked.is_cancelled() {
            return Err(ENDED);
        }
        if self.reach != Reach::Own {
            return Err(NO_ROWS);
        }
        drop(self.core.enter(tx, &self.basis)?);
        self.core.judge.seats_of(&self.core.rows(tx), self.person())
    }
}

/// A stream opened by name.
pub struct Subscription {
    pub decl: &'static StreamDecl,
    /// They end with the right they are read by.
    pub items: Source<Event<Arc<RawValue>>>,
    pub ends: Ends,
}

impl Subscription {
    /// `items` for as long as `ends` lets them go on: none goes out once
    /// they have come. Whoever carries a quiet stream closes it at `ends.at`,
    /// by its own clock.
    pub fn new(decl: &'static StreamDecl, items: Source<Event<Arc<RawValue>>>, ends: Ends) -> Self {
        Self {
            decl,
            items: items.until(ends.clone()),
            ends,
        }
    }
}

#[cfg(test)]
mod tests {
    use prima::ThreadId;

    use super::*;

    /// What a caller chose for its key is in nothing that prints the key an
    /// owner is handed, by itself or in what holds it.
    #[test]
    fn a_call_key_is_printed_without_its_callers_text() {
        let given = IdempotencyKey::parse("words-of-my-own").unwrap();
        let key = CallKey::of(PersonId::mint(1, [1; 10]), &given, RecordId(7));
        assert_eq!(key.key(), "words-of-my-own/7");
        assert_eq!(format!("{key:?}"), "a call key of 17 bytes");
        let held = Some((key, given));
        for printed in [format!("{held:?}"), format!("{held:#?}")] {
            assert!(!printed.contains("words"), "{printed}");
        }
    }

    /// A shared thread is reached by what is declared to reach one, and is
    /// never taken for the caller's own rows or for nobody's.
    #[test]
    fn a_call_reaches_what_its_declaration_says_and_no_shared_thread_besides() {
        let own = Some(ThreadRef::Own(ThreadId::mint(1, [1; 10])));
        let shared = SharedThreadId::mint(1, [2; 10]);
        let there = Some(ThreadRef::Shared(shared));
        let cases = [
            (ScopeClass::Athanor, None, Ok(Reach::Own)),
            (ScopeClass::Athanor, own, Ok(Reach::Own)),
            (ScopeClass::Athanor, there, Err(MISDECLARED)),
            (ScopeClass::Thread, None, Ok(Reach::Own)),
            (ScopeClass::Thread, own, Ok(Reach::Own)),
            (ScopeClass::Thread, there, Ok(Reach::Shared(shared))),
            (ScopeClass::Shared, None, Err(NOWHERE)),
            (ScopeClass::Shared, own, Err(NOWHERE)),
            (ScopeClass::Shared, there, Ok(Reach::Shared(shared))),
            (ScopeClass::Home, None, Ok(Reach::Unscoped)),
            (ScopeClass::Home, own, Ok(Reach::Unscoped)),
            (ScopeClass::Home, there, Err(MISDECLARED)),
            (ScopeClass::None, None, Ok(Reach::Unscoped)),
            (ScopeClass::None, own, Ok(Reach::Unscoped)),
            (ScopeClass::None, there, Err(MISDECLARED)),
        ];
        for (scope, thread, expected) in cases {
            assert_eq!(Reach::of(scope, thread), expected, "{scope:?} {thread:?}");
        }
    }
}
