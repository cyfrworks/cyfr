// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The Gate: a caller's proof and a name in, one use of that right out.

use std::marker::PhantomData;
use std::sync::Arc;

use arca::{
    Access, AthanorGrant, EitherRead, ReadTx, SeatCheck, SecurityRead, StandingRev, Tx, WallTime,
    WriteTx,
};
use prima::digest::Digest;
use prima::json;
use prima::op::{Bounded, ScopeClass};
use prima::task::{BoxFuture, Token};
use prima::{
    Actor, AthanorId, CardId, Catalog, Class, FrameId, GateRejection, Generation, Ingress, OpDecl,
    OpName, Operation, PersonId, Plane, Reason, Refusal, RunId, Seq, SessionId, SharedThreadId,
    Stage, StandingId, Stream, StreamDecl, StreamName, ThreadRef, TurnId,
};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::value::RawValue;

use crate::Core;
use crate::cards::{Checked, Confirmed, Line};
use crate::ports::{Dispatch, Handlers, Subscribe};
use crate::source::{Event, Source, as_json};

/// Who is calling, from a proof Sanctum checked. Every caller but an
/// anonymous one is exactly one person's.
#[derive(Clone)]
pub enum Caller {
    Anonymous(Ingress),
    /// A session or a device, with its person present.
    Person(PersonCaller),
    /// What acts for a person who is not there: a paired chat.
    Standing(StandingCaller),
    /// An open attempt of a run.
    Run(RunCaller),
    /// An open step of a turn.
    Turn(TurnCaller),
}

/// A person who is there: by the session of their browser, or by a device
/// that signs for them.
#[derive(Clone)]
pub struct PersonCaller {
    pub(crate) person: PersonId,
    pub(crate) ingress: Ingress,
    /// None for a device's own call.
    pub(crate) session: Option<Session>,
}

impl PersonCaller {
    pub fn person(&self) -> PersonId {
        self.person
    }

    pub fn ingress(&self) -> Ingress {
        self.ingress
    }

    /// The session the call came in: what a kernel is told when it connects,
    /// and what the frames it opens end with.
    pub fn session(&self) -> Option<&Session> {
        self.session.as_ref()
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
    pub(crate) expires_at: WallTime,
    pub(crate) revoked: Token,
}

impl Session {
    pub fn id(&self) -> SessionId {
        self.id
    }

    pub fn expires_at(&self) -> WallTime {
        self.expires_at
    }

    /// Cancelled once the session has ended before its time: its person
    /// signed out, or their key or their place in the home is gone.
    pub fn revoked(&self) -> &Token {
        &self.revoked
    }
}

#[derive(Clone)]
pub struct StandingCaller {
    pub(crate) standing: StandingId,
    pub(crate) person: PersonId,
}

#[derive(Clone)]
pub struct RunCaller {
    pub(crate) proof: RunProof,
}

#[derive(Clone)]
pub struct TurnCaller {
    pub(crate) proof: TurnProof,
}

/// What Opus says of an attempt it holds open. The Gate reads again that
/// its person stands.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RunProof {
    run: RunId,
    attempt: Generation,
    principal: PersonId,
}

/// What Aqua says of a step it holds open. The Gate reads again that its
/// person stands.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TurnProof {
    turn: TurnId,
    fence: Generation,
    person: PersonId,
}

const NOT_OPEN: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("execution_superseded"),
    "What asked for this has ended or was started over.",
)
.at(Stage::Who);

impl RunProof {
    /// Says so of `run`, of which `held` is the attempt Opus has open, if it
    /// has one, and `claimed` the attempt that asks. An attempt that another
    /// took over is none. Opus alone makes one, from its own row.
    pub fn attest(
        run: RunId,
        principal: PersonId,
        claimed: Generation,
        held: Option<Generation>,
    ) -> Result<Self, Refusal> {
        (held == Some(claimed))
            .then_some(Self {
                run,
                attempt: claimed,
                principal,
            })
            .ok_or(NOT_OPEN)
    }
}

impl TurnProof {
    /// Says so of `turn`, of which `held` is the fence of the step Aqua has
    /// open, if it has one, and `claimed` the fence of the step that asks. A
    /// step that was superseded is none. Aqua alone makes one, from its own
    /// row.
    pub fn attest(
        turn: TurnId,
        person: PersonId,
        claimed: Generation,
        held: Option<Generation>,
    ) -> Result<Self, Refusal> {
        (held == Some(claimed))
            .then_some(Self {
                turn,
                fence: claimed,
                person,
            })
            .ok_or(NOT_OPEN)
    }
}

/// The attempt or the step a call was made in, with its fence. Its owner
/// holds it to its own row again in the transaction that acts on the call.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Execution {
    Run { run: RunId, attempt: Generation },
    Turn { turn: TurnId, fence: Generation },
}

impl Caller {
    pub fn run(proof: RunProof) -> Self {
        Self::Run(RunCaller { proof })
    }

    pub fn turn(proof: TurnProof) -> Self {
        Self::Turn(TurnCaller { proof })
    }

    /// The attempt or the step that calls, for a caller that is one.
    pub fn execution(&self) -> Option<Execution> {
        match self {
            Self::Anonymous(_) | Self::Person(_) | Self::Standing(_) => None,
            Self::Run(RunCaller { proof }) => Some(Execution::Run {
                run: proof.run,
                attempt: proof.attempt,
            }),
            Self::Turn(TurnCaller { proof }) => Some(Execution::Turn {
                turn: proof.turn,
                fence: proof.fence,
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
            Self::Run(caller) => Some(caller.proof.principal),
            Self::Turn(caller) => Some(caller.proof.person),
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
            Self::Run(caller) => Some(Actor::Run {
                id: caller.proof.run,
                principal: caller.proof.principal,
            }),
            Self::Turn(caller) => Some(Actor::Turn {
                id: caller.proof.turn,
                person: caller.proof.person,
            }),
        }
    }
}

/// A call as it came, before anything of it is believed.
#[derive(Clone)]
pub struct RawCall {
    /// The arguments, as JSON text.
    pub args: Arc<RawValue>,
    /// The caller's own key for this call: the same call twice is one.
    pub idem: Option<String>,
    /// The card whose signature the call was repeated with.
    pub confirmation: Option<CardId>,
    /// The frame the call was made in, as the kernel says.
    pub frame: Option<FrameId>,
}

impl RawCall {
    pub fn new(args: Arc<RawValue>) -> Self {
        Self {
            args,
            idem: None,
            confirmation: None,
            frame: None,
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

/// What a call made by name is answered: the declared answer, as JSON, or
/// why there is none and which card would change that.
pub type Outcome = Result<Box<RawValue>, GateRejection>;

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

const NOWHERE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("not_found"),
    "There is nothing here.",
)
.at(Stage::Where);

impl Reach {
    /// Naming no thread, a call reaches its caller's own.
    fn of(scope: ScopeClass, thread: Option<ThreadRef>) -> Result<Self, Refusal> {
        match (scope, thread) {
            (ScopeClass::Athanor, _) | (ScopeClass::Thread, None | Some(ThreadRef::Own(_))) => {
                Ok(Self::Own)
            }
            (ScopeClass::Thread | ScopeClass::Shared, Some(ThreadRef::Shared(thread))) => {
                Ok(Self::Shared(thread))
            }
            (ScopeClass::Shared, None | Some(ThreadRef::Own(_))) => Err(NOWHERE),
            (ScopeClass::Home | ScopeClass::None, _) => Ok(Self::Unscoped),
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
/// what is written down of it. It holds the digest of what was asked and
/// never its text.
pub(crate) struct Met<'a> {
    pub(crate) caller: &'a Caller,
    pub(crate) named: Named,
    /// None until its arguments have been read.
    pub(crate) reach: Option<Reach>,
    /// Of the arguments as they came.
    pub(crate) bytes: usize,
    /// Of the arguments' canonical form: the same call is one of the same
    /// name and digest.
    pub(crate) digest: Digest,
    pub(crate) idem: Option<&'a str>,
    pub(crate) confirmation: Option<CardId>,
    pub(crate) frame: Option<FrameId>,
}

/// The digest of a call's arguments. A text with no canonical form is
/// refused before it is a call, and written down by its bytes.
fn digest(args: &RawValue) -> Digest {
    let text = args.get().as_bytes();
    let canonical = json::read(text)
        .ok()
        .and_then(|value| Digest::of_json(&value).ok());
    canonical.unwrap_or_else(|| Digest::of(text))
}

impl<'a> Met<'a> {
    fn call(caller: &'a Caller, name: OpName, raw: &'a RawCall) -> Self {
        Self {
            idem: raw.idem.as_deref(),
            confirmation: raw.confirmation,
            frame: raw.frame,
            ..Self::of(caller, Named::Operation(name), &raw.args)
        }
    }

    fn subscription(caller: &'a Caller, name: StreamName, subject: &'a RawSubject) -> Self {
        Self::of(caller, Named::Stream(name), &subject.0)
    }

    fn of(caller: &'a Caller, named: Named, args: &RawValue) -> Self {
        Self {
            caller,
            named,
            reach: None,
            bytes: args.get().len(),
            digest: digest(args),
            idem: None,
            confirmation: None,
            frame: None,
        }
    }
}

/// What the home's rows say of a caller it let through.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Found {
    pub(crate) person: PersonId,
    pub(crate) athanor: AthanorId,
    /// The revisions of the rows it stood on.
    pub(crate) standing: StandingRev,
}

/// What was decided of a call, for its record.
pub(crate) enum Decided<'a> {
    Admitted(&'a Found),
    Refused(&'a GateRejection),
}

/// A decision's own row.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct RecordId(pub(crate) u64);

/// What writing a decision down found.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Recorded {
    /// It is the first of its key, or has none. A read that is not recorded
    /// has no row.
    First(Option<RecordId>),
    /// The same call under the same key was answered before, and well.
    Again(RecordId),
}

/// How an admitted call ended, for its record.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Ended {
    /// None when it was answered.
    pub(crate) refused: Option<Refusal>,
    /// Of what it was answered.
    pub(crate) bytes: usize,
}

/// What an admitted call stands on.
#[derive(Clone)]
pub(crate) struct Admission {
    pub(crate) found: Found,
    pub(crate) actor: Actor,
    pub(crate) execution: Option<Execution>,
    pub(crate) session: Option<Session>,
    pub(crate) digest: Digest,
    pub(crate) idem: Option<String>,
    pub(crate) confirmation: Option<CardId>,
    pub(crate) recorded: Recorded,
}

/// Decides. The one that ships reads the home's rows; `testing` has one that
/// answers what a test tells it.
///
/// Whatever is decided, and by whom, is written by the one `record`: a call
/// that names nothing, one that does not read, one refused by a row, one
/// admitted and one repeated alike.
pub(crate) trait Judge: Send + Sync {
    /// Who, whose, where, may, room and fresh: every step between the
    /// arguments' shape and the record. A change that needs a signature it
    /// does not have is answered with the card that asks for one.
    ///
    /// The card its person signed for this very call lets it on whether or
    /// not it was used: a repeat under its key is answered as the first was
    /// (`record`), and one without finds nothing left to use (`confirmed`).
    fn admit<'a>(
        &'a self,
        core: &'a Core,
        decl: &'static OpDecl,
        met: &'a Met<'a>,
    ) -> BoxFuture<'a, Result<Found, GateRejection>>;

    /// The same steps for a stream of `met`'s reach, and what is cancelled
    /// when a row it stood on changes.
    fn open<'a>(
        &'a self,
        core: &'a Core,
        decl: &'static StreamDecl,
        met: &'a Met<'a>,
    ) -> BoxFuture<'a, Result<(Found, Token), Refusal>>;

    /// Once and recorded, in one write. An admitted call holds its key, and
    /// a call refused before that does not: one that waited for a card is
    /// made again under the same.
    ///
    /// Of an admitted call whose key is held, one with other arguments is a
    /// `conflict`, one whose first has no ending is `uncertain`, and one
    /// whose first was refused by its owner is refused so again. A decision
    /// that cannot be written is not made.
    fn record<'a>(
        &'a self,
        core: &'a Core,
        met: &'a Met<'a>,
        decided: Decided<'a>,
    ) -> BoxFuture<'a, Result<Recorded, GateRejection>>;

    /// Writes how the call of `record` ended. One that is never written is
    /// what `uncertain` is said of.
    fn finish<'a>(&'a self, core: &'a Core, record: RecordId, ended: Ended) -> BoxFuture<'a, ()>;

    /// Whether what `found` stood on still stands, as `rows` have it.
    fn stands(&self, rows: &SecurityRead<'_, '_>, found: &Found) -> Result<StandingRev, Refusal>;

    /// Whether `person` sits in `thread`, as `rows` have it.
    fn seated(
        &self,
        rows: &SecurityRead<'_, '_>,
        person: PersonId,
        thread: SharedThreadId,
    ) -> Result<StandingRev, Refusal>;

    /// Uses up the signature `admission` was repeated with.
    fn confirmed(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        admission: &Admission,
    ) -> Result<Confirmed, Refusal>;

    /// Decides a guarded call (`Cards::check`).
    fn line(&self, core: &Core, tx: &WriteTx<'_>, line: Line) -> Result<Checked, Refusal>;
}

/// The judge that ships.
pub(crate) struct Live;

impl Judge for Live {
    fn admit<'a>(
        &'a self,
        core: &'a Core,
        decl: &'static OpDecl,
        met: &'a Met<'a>,
    ) -> BoxFuture<'a, Result<Found, GateRejection>> {
        todo!()
    }

    fn open<'a>(
        &'a self,
        core: &'a Core,
        decl: &'static StreamDecl,
        met: &'a Met<'a>,
    ) -> BoxFuture<'a, Result<(Found, Token), Refusal>> {
        todo!()
    }

    fn record<'a>(
        &'a self,
        core: &'a Core,
        met: &'a Met<'a>,
        decided: Decided<'a>,
    ) -> BoxFuture<'a, Result<Recorded, GateRejection>> {
        todo!()
    }

    fn finish<'a>(&'a self, core: &'a Core, record: RecordId, ended: Ended) -> BoxFuture<'a, ()> {
        todo!()
    }

    fn stands(&self, rows: &SecurityRead<'_, '_>, found: &Found) -> Result<StandingRev, Refusal> {
        todo!()
    }

    fn seated(
        &self,
        rows: &SecurityRead<'_, '_>,
        person: PersonId,
        thread: SharedThreadId,
    ) -> Result<StandingRev, Refusal> {
        todo!()
    }

    fn confirmed(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        admission: &Admission,
    ) -> Result<Confirmed, Refusal> {
        todo!()
    }

    fn line(&self, core: &Core, tx: &WriteTx<'_>, line: Line) -> Result<Checked, Refusal> {
        todo!()
    }
}

impl Core {
    fn enter<'x>(&self, tx: &impl Tx<'x>, found: &Found) -> Result<AthanorGrant<'x>, Refusal> {
        let standing = self.judge.stands(&tx.read_security(&self.cap), found)?;
        Ok(AthanorGrant::mint(
            &self.cap,
            tx,
            found.athanor,
            Access::Own,
            standing,
        ))
    }

    fn seat<'x>(
        &self,
        tx: &impl Tx<'x>,
        person: PersonId,
        thread: SharedThreadId,
    ) -> Result<SeatCheck<'x>, Refusal> {
        let standing = self
            .judge
            .seated(&tx.read_security(&self.cap), person, thread)?;
        Ok(SeatCheck::mint(&self.cap, tx, thread, person, standing))
    }
}

/// The one way in.
#[derive(Clone)]
pub struct Gate {
    core: Arc<Core>,
    catalog: Arc<Catalog>,
    handlers: Arc<dyn Handlers>,
}

const NOT_HERE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("not_offered_here"),
    "There is no such operation here.",
)
.at(Stage::Known);
const NOBODY: Refusal = Refusal::new(
    Class::Unauthenticated,
    Reason::new("not_signed_in"),
    "Sign in first.",
)
.at(Stage::Who);
const MALFORMED: Reason = Reason::new("arguments_malformed");
const OUT_OF_BOUNDS: Reason = Reason::new("argument_out_of_bounds");

/// The arguments `text` spells, held to their schema's bounds. What is said
/// of a refusal names a member and never its value.
fn shaped<A: DeserializeOwned + Bounded>(text: &RawValue) -> Result<A, Refusal> {
    let malformed = || {
        Refusal::new(
            Class::InvalidArgument,
            MALFORMED,
            "The call's arguments do not read.",
        )
        .at(Stage::Shaped)
    };
    let args: A = serde_json::from_str(text.get()).map_err(|_| malformed())?;
    args.check().map_err(|out| Refusal {
        class: Class::InvalidArgument,
        reason: OUT_OF_BOUNDS,
        message: format!("{} is outside what it may be.", out.field).into(),
        stage: Stage::Shaped,
    })?;
    Ok(args)
}

/// Whether the home's catalog has it, and offers it where the caller is.
fn known(held: bool, planes: &[Plane], caller: &Caller) -> Result<(), Refusal> {
    if held && planes.contains(&caller.plane()) {
        Ok(())
    } else {
        Err(NOT_HERE)
    }
}

impl Gate {
    pub(crate) fn new(core: Arc<Core>, catalog: Arc<Catalog>, handlers: Arc<dyn Handlers>) -> Self {
        Self {
            core,
            catalog,
            handlers,
        }
    }

    /// Every operation and stream of the home.
    pub fn catalog(&self) -> &Catalog {
        &self.catalog
    }

    /// Decides one call and writes the decision down, whatever it is. What
    /// it answers is good once.
    ///
    /// A type that implements `Operation` and is not in the home's catalog
    /// is no operation of it.
    pub async fn admit<O: Operation>(
        &self,
        caller: &Caller,
        raw: RawCall,
    ) -> Result<Admitted<O>, GateRejection> {
        let mut met = Met::call(caller, O::NAME, &raw);
        let decided = self.decide::<O>(&mut met, &raw).await;
        let (args, found, actor) = self.refuse_recorded(&met, decided).await?;
        let judge = &self.core.judge;
        let recorded = judge
            .record(&self.core, &met, Decided::Admitted(&found))
            .await?;
        let admission = Admission {
            found,
            actor,
            execution: caller.execution(),
            session: caller.session().cloned(),
            digest: met.digest,
            idem: met.idem.map(str::to_owned),
            confirmation: met.confirmation,
            recorded,
        };
        Ok(Admitted {
            args,
            admission,
            core: self.core.clone(),
        })
    }

    /// Every step before a call is written down.
    async fn decide<O: Operation>(
        &self,
        met: &mut Met<'_>,
        raw: &RawCall,
    ) -> Result<(O::Args, Found, Actor), GateRejection> {
        known(self.catalog.holds::<O>(), O::DECL.planes, met.caller)?;
        let args = shaped(&raw.args)?;
        met.reach = Some(Reach::of(O::DECL.scope, O::thread(&args))?);
        let judge = &self.core.judge;
        let found = judge.admit(&self.core, O::DECL, met).await?;
        let actor = met.caller.actor().ok_or(NOBODY)?;
        Ok((args, found, actor))
    }

    /// Writes a refusal down and answers it, whichever step made it. One
    /// that cannot be written stands all the same.
    async fn refuse_recorded<T>(
        &self,
        met: &Met<'_>,
        decided: Result<T, GateRejection>,
    ) -> Result<T, GateRejection> {
        if let Err(why) = &decided {
            let judge = &self.core.judge;
            let _ = judge.record(&self.core, met, Decided::Refused(why)).await;
        }
        decided
    }

    /// Admits one call, has `handle` answer it and writes down how it ended.
    /// Every call by name is answered here.
    pub async fn answer<O: Operation>(
        &self,
        caller: &Caller,
        raw: RawCall,
        handle: impl FnOnce(Admitted<O>) -> BoxFuture<'static, Result<O::Answer, Refusal>>,
    ) -> Outcome {
        let admitted = self.admit::<O>(caller, raw).await?;
        let recorded = admitted.admission.recorded;
        let answer = handle(admitted).await;
        let outcome = answer.and_then(|answer| as_json(&answer));
        if let Recorded::First(Some(record)) = recorded {
            let ended = Ended {
                refused: outcome.as_ref().err().cloned(),
                bytes: outcome.as_ref().map_or(0, |answer| answer.get().len()),
            };
            self.core.judge.finish(&self.core, record, ended).await;
        }
        Ok(outcome?)
    }

    /// Decides one subscription, by what its subject names. It stands until
    /// what it stood on changes.
    pub async fn open<S: Stream>(
        &self,
        caller: &Caller,
        subject: RawSubject,
    ) -> Result<Grant<S>, Refusal> {
        let mut met = Met::subscription(caller, S::NAME, &subject);
        let decided = self.decide_stream::<S>(&mut met, &subject).await;
        let decided = decided.map_err(GateRejection::from);
        // A stream waits for no card: its rejection is its refusal.
        let refusal = |why: GateRejection| why.refusal().clone();
        let (subject, found, revoked, reach) =
            self.refuse_recorded(&met, decided).await.map_err(refusal)?;
        let judge = &self.core.judge;
        judge
            .record(&self.core, &met, Decided::Admitted(&found))
            .await
            .map_err(refusal)?;
        Ok(Grant {
            subject,
            found,
            reach,
            revoked,
            core: self.core.clone(),
            stream: PhantomData,
        })
    }

    async fn decide_stream<S: Stream>(
        &self,
        met: &mut Met<'_>,
        subject: &RawSubject,
    ) -> Result<(S::Subject, Found, Token, Reach), Refusal> {
        known(self.catalog.holds_stream::<S>(), S::DECL.planes, met.caller)?;
        let subject: S::Subject = shaped(&subject.0)?;
        let reach = Reach::of(S::DECL.scope, S::thread(&subject))?;
        met.reach = Some(reach);
        let judge = &self.core.judge;
        let (found, revoked) = judge.open(&self.core, S::DECL, met).await?;
        Ok((subject, found, revoked, reach))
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
            let met = Met::subscription(caller, name, &subject);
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
    core: Arc<Core>,
}

impl<O: Operation> Admitted<O> {
    pub fn args(&self) -> &O::Args {
        &self.args
    }

    /// Whose rights these are.
    pub fn person(&self) -> PersonId {
        self.admission.found.person
    }

    /// Who to write down as having acted.
    pub fn actor(&self) -> Actor {
        self.admission.actor
    }

    /// The attempt or the step that called, whose owner holds its fence to
    /// its own row before it acts.
    pub fn execution(&self) -> Option<Execution> {
        self.admission.execution
    }

    /// The session the call came in, for a person's who has one. A frame is
    /// opened in it.
    pub fn session(&self) -> Option<&Session> {
        self.admission.session.as_ref()
    }

    /// The caller's own key for this call. Its owner keeps it with what it
    /// did.
    pub fn idem(&self) -> Option<&str> {
        self.admission.idem.as_deref()
    }

    /// Whether the same call was answered before under this key. Its owner
    /// answers what its rows say came of that, and does nothing again.
    pub fn is_repeat(&self) -> bool {
        matches!(self.admission.recorded, Recorded::Again(_))
    }

    /// The caller's own athanor, if the right still stands in `tx`.
    pub fn enter<'x>(&self, tx: &impl Tx<'x>) -> Result<AthanorGrant<'x>, Refusal> {
        self.core.enter(tx, &self.admission.found)
    }

    /// The caller's seat in an open shared thread, if they have one in `tx`.
    pub fn seat<'x>(
        &self,
        tx: &impl Tx<'x>,
        thread: SharedThreadId,
    ) -> Result<SeatCheck<'x>, Refusal> {
        self.core.seat(tx, self.admission.found.person, thread)
    }

    /// Uses up the signature the call was repeated with, in the transaction
    /// that makes the change it was given for.
    pub fn consume_confirmation(&self, tx: &WriteTx<'_>) -> Result<Confirmed, Refusal> {
        let judge = &self.core.judge;
        judge.confirmed(&self.core, tx, &self.admission)
    }
}

const ENDED: Refusal = Refusal::new(
    Class::Unauthenticated,
    Reason::new("right_ended"),
    "You can no longer read this.",
)
.at(Stage::Whose);
const NO_ROWS: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("stream_without_rows"),
    "Something went wrong.",
);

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
    found: Found,
    reach: Reach,
    revoked: Token,
    core: Arc<Core>,
    stream: PhantomData<fn() -> S>,
}

impl<S: Stream> Grant<S> {
    pub fn subject(&self) -> &S::Subject {
        &self.subject
    }

    /// Whose rights these are.
    pub fn person(&self) -> PersonId {
        self.found.person
    }

    /// Cancelled once the right is gone. The owner ends the stream then, and
    /// sends nothing more.
    pub fn revoked(&self) -> &Token {
        &self.revoked
    }

    /// The rows of the scope this was admitted to, if the right still stands
    /// in `tx`. What opens them stays here: a stream's owner is shown rows,
    /// and never holds the right to them.
    pub fn read<'t, 'x>(&self, tx: &'t ReadTx<'x>) -> Result<EitherRead<'t, 'x>, Refusal> {
        if self.revoked.is_cancelled() {
            return Err(ENDED);
        }
        // The person's own standing, whichever scope it is.
        let own = self.core.enter(tx, &self.found)?;
        match self.reach {
            Reach::Own => Ok(EitherRead::Athanor(tx.athanor(&own))),
            Reach::Shared(thread) => {
                let seat = self.core.seat(tx, self.found.person, thread)?;
                Ok(EitherRead::Shared(tx.shared(&seat)))
            }
            Reach::Unscoped => Err(NO_ROWS),
        }
    }
}

/// A stream opened by name.
pub struct Subscription {
    pub decl: &'static StreamDecl,
    pub items: Source<Event<Arc<RawValue>>>,
    /// Cancelled once the right is gone. Nothing is sent after it.
    pub revoked: Token,
}
