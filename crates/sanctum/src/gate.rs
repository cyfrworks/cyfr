// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The Gate: a caller's proof and a name in, one use of that right out.

use std::marker::PhantomData;
use std::sync::Arc;

use arca::{Access, AthanorGrant, SeatCheck, SecurityRead, StandingRev, Tx, WriteTx};
use prima::op::Bounded;
use prima::task::{BoxFuture, Token};
use prima::{
    Actor, AthanorId, CardId, Class, FrameId, Generation, Ingress, OpDecl, OpName, Operation,
    PersonId, Plane, Reason, Refusal, RunId, Seq, SharedThreadId, Stage, StandingId, Stream,
    StreamDecl, StreamName, TurnId,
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

#[derive(Clone)]
pub struct PersonCaller {
    pub(crate) person: PersonId,
    pub(crate) ingress: Ingress,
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
    pub run: RunId,
    pub attempt: Generation,
    pub principal: PersonId,
}

/// What Aqua says of a step it holds open. The Gate reads again that its
/// person stands.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TurnProof {
    pub turn: TurnId,
    pub fence: u64,
    pub person: PersonId,
}

impl Caller {
    pub fn run(proof: RunProof) -> Self {
        Self::Run(RunCaller { proof })
    }

    pub fn turn(proof: TurnProof) -> Self {
        Self::Turn(TurnCaller { proof })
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

/// What a call made by name is answered: the declared answer, as JSON.
pub type Outcome = Result<Box<RawValue>, Refusal>;

/// What the Gate found of a caller, and what it stood on.
#[derive(Debug, Clone)]
pub(crate) struct Admission {
    pub(crate) person: PersonId,
    pub(crate) athanor: AthanorId,
    pub(crate) actor: Actor,
    pub(crate) standing: StandingRev,
    pub(crate) idem: Option<String>,
    pub(crate) confirmation: Option<CardId>,
}

/// Decides. The one that ships reads the home's rows; `testing` has one that
/// answers what a test tells it.
pub(crate) trait Judge: Send + Sync {
    /// Every step of admission after the arguments' shape.
    fn admit<'a>(
        &'a self,
        core: &'a Core,
        decl: &'static OpDecl,
        caller: &'a Caller,
        call: &'a RawCall,
    ) -> BoxFuture<'a, Result<Admission, Refusal>>;

    fn open<'a>(
        &'a self,
        core: &'a Core,
        decl: &'static StreamDecl,
        caller: &'a Caller,
    ) -> BoxFuture<'a, Result<(Admission, Token), Refusal>>;

    /// Whether what `admission` stood on still stands, as `rows` have it.
    fn stands(
        &self,
        rows: &SecurityRead<'_, '_>,
        admission: &Admission,
    ) -> Result<StandingRev, Refusal>;

    /// Whether `person` sits in `thread`, as `rows` have it.
    fn seated(
        &self,
        rows: &SecurityRead<'_, '_>,
        person: PersonId,
        thread: SharedThreadId,
    ) -> Result<StandingRev, Refusal>;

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
        caller: &'a Caller,
        call: &'a RawCall,
    ) -> BoxFuture<'a, Result<Admission, Refusal>> {
        todo!()
    }

    fn open<'a>(
        &'a self,
        core: &'a Core,
        decl: &'static StreamDecl,
        caller: &'a Caller,
    ) -> BoxFuture<'a, Result<(Admission, Token), Refusal>> {
        todo!()
    }

    fn stands(
        &self,
        rows: &SecurityRead<'_, '_>,
        admission: &Admission,
    ) -> Result<StandingRev, Refusal> {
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

    fn line(&self, core: &Core, tx: &WriteTx<'_>, line: Line) -> Result<Checked, Refusal> {
        todo!()
    }
}

impl Core {
    fn enter<'x>(
        &self,
        tx: &impl Tx<'x>,
        admission: &Admission,
    ) -> Result<AthanorGrant<'x>, Refusal> {
        let standing = self.judge.stands(&tx.read_security(&self.cap), admission)?;
        Ok(AthanorGrant::mint(
            &self.cap,
            tx,
            admission.athanor,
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
    handlers: Arc<dyn Handlers>,
}

const NOT_HERE: Reason = Reason::new("not_offered_here");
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

fn on_plane(planes: &[Plane], caller: &Caller) -> Result<(), Refusal> {
    if planes.contains(&caller.plane()) {
        return Ok(());
    }
    Err(Refusal::new(
        Class::NotFound,
        NOT_HERE,
        "There is no such operation here.",
    )
    .at(Stage::Known))
}

impl Gate {
    pub(crate) fn new(core: Arc<Core>, handlers: Arc<dyn Handlers>) -> Self {
        Self { core, handlers }
    }

    /// Decides one call. What it answers is good once.
    pub async fn admit<O: Operation>(
        &self,
        caller: &Caller,
        raw: RawCall,
    ) -> Result<Admitted<O>, Refusal> {
        on_plane(O::DECL.planes, caller)?;
        let args = shaped(&raw.args)?;
        let admission = self
            .core
            .judge
            .admit(&self.core, O::DECL, caller, &raw)
            .await?;
        Ok(Admitted {
            args,
            admission,
            core: self.core.clone(),
        })
    }

    /// Decides one subscription. It stands until what it stood on changes.
    pub async fn open<S: Stream>(
        &self,
        caller: &Caller,
        subject: RawSubject,
    ) -> Result<Grant<S>, Refusal> {
        on_plane(S::DECL.planes, caller)?;
        let subject = shaped(&subject.0)?;
        let (admission, revoked) = self.core.judge.open(&self.core, S::DECL, caller).await?;
        Ok(Grant {
            subject,
            admission,
            revoked,
            core: self.core.clone(),
            stream: PhantomData,
        })
    }

    /// Makes one call by name, from any plane. Whoever owns the name admits
    /// it here and answers it.
    pub async fn dispatch(&self, caller: &Caller, name: OpName, raw: RawCall) -> Outcome {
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
        self.admission.person
    }

    /// Who to write down as having acted.
    pub fn actor(&self) -> Actor {
        self.admission.actor
    }

    /// The caller's own key for this call, for an owner that tells one from
    /// another by it.
    pub fn idem(&self) -> Option<&str> {
        self.admission.idem.as_deref()
    }

    /// The caller's own athanor, if the right still stands in `tx`.
    pub fn enter<'x>(&self, tx: &impl Tx<'x>) -> Result<AthanorGrant<'x>, Refusal> {
        self.core.enter(tx, &self.admission)
    }

    /// The caller's seat in an open shared thread, if they have one in `tx`.
    pub fn seat<'x>(
        &self,
        tx: &impl Tx<'x>,
        thread: SharedThreadId,
    ) -> Result<SeatCheck<'x>, Refusal> {
        self.core.seat(tx, self.admission.person, thread)
    }

    /// Uses up the signature the call was repeated with, in the transaction
    /// that makes the change it was given for.
    pub fn consume_confirmation(&self, tx: &WriteTx<'_>) -> Result<Confirmed, Refusal> {
        let _ = self.admission.confirmation;
        todo!()
    }
}

/// One open subscription.
#[must_use]
pub struct Grant<S: Stream> {
    subject: S::Subject,
    admission: Admission,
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
        self.admission.person
    }

    /// Cancelled once the right is gone. The owner ends the stream then, and
    /// sends nothing more.
    pub fn revoked(&self) -> &Token {
        &self.revoked
    }

    /// The person's own athanor, if the right still stands in `tx`.
    pub fn enter<'x>(&self, tx: &impl Tx<'x>) -> Result<AthanorGrant<'x>, Refusal> {
        self.core.enter(tx, &self.admission)
    }

    /// The person's seat in an open shared thread, if they have one in `tx`.
    pub fn seat<'x>(
        &self,
        tx: &impl Tx<'x>,
        thread: SharedThreadId,
    ) -> Result<SeatCheck<'x>, Refusal> {
        self.core.seat(tx, self.admission.person, thread)
    }
}

/// A stream opened by name.
pub struct Subscription {
    pub decl: &'static StreamDecl,
    pub items: Source<Event<Arc<RawValue>>>,
    /// Cancelled once the right is gone. Nothing is sent after it.
    pub revoked: Token,
}
