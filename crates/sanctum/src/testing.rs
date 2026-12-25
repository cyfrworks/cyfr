// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Sanctum for another crate's tests: real witnesses of rights a test hands
//! out, and real refusals where it hands out none.
//!
//! A handler is written against `Admitted` once. What differs between a test
//! and a home is who decided.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex, PoisonError};

use arca::testkit::{Clock, clock, opening};
use arca::{Quota, SecurityRead, StandingRev, WriteTx};
use prima::digest::Digest;
use prima::limits::CapacityCeiling;
use prima::task::{BoxFuture, Canceller, Exit, Tasks, Token, Work};
use prima::teller::{Answer, Binding, CredentialKind, Envelope, Job};
use prima::{
    AthanorId, CardId, Class, EntryId, EntryRef, Ingress, OpDecl, Operation, PersonId, Reason,
    Refusal, Revision, SharedThreadId, StreamDecl,
};

use crate::cards::{Allowed, Attachable, Checked, Line, LineKind};
use crate::custody::{Courier, Reply};
use crate::gate::{Admission, Caller, Judge, PersonCaller, RawCall, StandingCaller};
use crate::ports::{
    DirectoryTransport, Dispatch, EntryFacts, FrameFacts, Handlers, Ports, Subscribe, ToolFacts,
    ToolProxy,
};
use crate::source::{Items, Source};
use crate::{Admitted, Core, Custody, Outcome, Sanctum, Subscription};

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

/// `person`, signed in on this machine.
pub fn person(person: PersonId) -> Caller {
    Caller::Person(PersonCaller {
        person,
        ingress: Ingress::Loopback,
    })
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

/// Lets every known person do whatever they ask, in their own athanor and
/// where they sit.
struct Allow {
    people: People,
    lines: Option<Mutex<VecDeque<LineAnswer>>>,
}

impl Allow {
    fn admission(&self, caller: &Caller) -> Result<Admission, Refusal> {
        let known = caller
            .person()
            .filter(|person| self.people.all().any(|it| it == *person));
        let (Some(person), Some(actor)) = (known, caller.actor()) else {
            return Err(NOBODY);
        };
        Ok(Admission {
            person,
            athanor: athanor_of(person),
            actor,
            standing: REV,
            idem: None,
            confirmation: None,
        })
    }
}

const NOBODY: Refusal = Refusal::new(
    Class::Unauthenticated,
    Reason::new("not_signed_in"),
    "Sign in first.",
);
const NOT_SEATED: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("not_found"),
    "There is nothing here.",
);

impl Judge for Allow {
    fn admit<'a>(
        &'a self,
        _core: &'a Core,
        _decl: &'static OpDecl,
        caller: &'a Caller,
        call: &'a RawCall,
    ) -> BoxFuture<'a, Result<Admission, Refusal>> {
        let admission = self.admission(caller).map(|admission| Admission {
            idem: call.idem.clone(),
            confirmation: call.confirmation,
            ..admission
        });
        Box::pin(async { admission })
    }

    fn open<'a>(
        &'a self,
        _core: &'a Core,
        _decl: &'static StreamDecl,
        caller: &'a Caller,
    ) -> BoxFuture<'a, Result<(Admission, Token), Refusal>> {
        let admission = self
            .admission(caller)
            .map(|admission| (admission, Token::default()));
        Box::pin(async { admission })
    }

    fn stands(
        &self,
        _rows: &SecurityRead<'_, '_>,
        admission: &Admission,
    ) -> Result<StandingRev, Refusal> {
        Ok(admission.standing)
    }

    fn seated(
        &self,
        _rows: &SecurityRead<'_, '_>,
        person: PersonId,
        thread: SharedThreadId,
    ) -> Result<StandingRev, Refusal> {
        if self.people.sits(person, thread) {
            Ok(REV)
        } else {
            Err(NOT_SEATED)
        }
    }

    fn line(&self, core: &Core, _tx: &WriteTx<'_>, line: Line) -> Result<Checked, Refusal> {
        let answer = match &self.lines {
            None => LineAnswer::Allow,
            Some(script) => script
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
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

/// Permission for `line`. A credential it names is one no teller sealed.
fn allow(core: &Core, line: Line) -> Allowed {
    let person = line.by.person().unwrap_or_else(|| people().administrator);
    let credential = match line.kind {
        LineKind::Http { .. } => None,
        LineKind::Credential { destination, .. } => Some(Box::new(Attachable {
            generation: core.store.generation(),
            binding: Binding {
                home: core.store.home(),
                athanor: athanor_of(person),
                entry: EntryId::mint(1, [1; 10]),
                revision: 1,
                kind: CredentialKind::ApiKey,
                destination,
                disclosable: false,
                oauth: None,
            },
            envelope: Envelope("test".to_owned()),
        })),
    };
    Allowed {
        line: line.digest,
        credential,
    }
}

/// Refuses everything, always so.
struct Refuse(Refusal);

impl Judge for Refuse {
    fn admit<'a>(
        &'a self,
        _core: &'a Core,
        _decl: &'static OpDecl,
        _caller: &'a Caller,
        _call: &'a RawCall,
    ) -> BoxFuture<'a, Result<Admission, Refusal>> {
        Box::pin(async { Err(self.0.clone()) })
    }

    fn open<'a>(
        &'a self,
        _core: &'a Core,
        _decl: &'static StreamDecl,
        _caller: &'a Caller,
    ) -> BoxFuture<'a, Result<(Admission, Token), Refusal>> {
        Box::pin(async { Err(self.0.clone()) })
    }

    fn stands(
        &self,
        _rows: &SecurityRead<'_, '_>,
        _admission: &Admission,
    ) -> Result<StandingRev, Refusal> {
        Err(self.0.clone())
    }

    fn seated(
        &self,
        _rows: &SecurityRead<'_, '_>,
        _person: PersonId,
        _thread: SharedThreadId,
    ) -> Result<StandingRev, Refusal> {
        Err(self.0.clone())
    }

    fn line(&self, _core: &Core, _tx: &WriteTx<'_>, _line: Line) -> Result<Checked, Refusal> {
        Ok(Checked::Refused(self.0.clone()))
    }
}

/// A Sanctum whose Gate lets everyone of `people()` do what they ask, and
/// whose guarded calls are all allowed until a test scripts them.
#[derive(Default)]
pub struct AllowGate {
    lines: Option<VecDeque<LineAnswer>>,
}

/// A Sanctum whose Gate refuses everyone, as told.
pub struct RefuseGate(pub Refusal);

impl AllowGate {
    /// Answers guarded calls so, in this order, and refuses any past them.
    pub fn lines(script: impl IntoIterator<Item = LineAnswer>) -> Self {
        Self {
            lines: Some(script.into_iter().collect()),
        }
    }

    pub fn sanctum(self, parts: Parts) -> Sanctum {
        let lines = self.lines.map(Mutex::new);
        parts.assemble(Box::new(Allow {
            people: people(),
            lines,
        }))
    }

    /// One admitted call of `O` by `caller`.
    pub async fn admit<O: Operation>(caller: &Caller, args: &O::Args) -> Admitted<O>
    where
        O::Args: serde::Serialize,
    {
        let sanctum = Self::default().sanctum(Parts::default());
        let raw = RawCall::of(args).expect("a test's arguments are written");
        let admitted = sanctum.gate().admit(caller, raw).await;
        admitted.unwrap_or_else(|why| panic!("{}: {why}", O::NAME))
    }
}

impl RefuseGate {
    pub fn sanctum(self, parts: Parts) -> Sanctum {
        parts.assemble(Box::new(Refuse(self.0)))
    }
}

/// What a test's Sanctum is given. Each part does nothing until the test
/// puts its own in its place.
pub struct Parts {
    pub clock: Clock,
    pub handlers: Arc<dyn Handlers>,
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
            handlers: Arc::new(Nothing),
            entries: Arc::new(Nothing),
            tools: Arc::new(Nothing),
            directory: Arc::new(Nothing),
            custody: FakeCustody::default().custody(),
            tasks: Arc::new(Inline::default()),
        }
    }
}

impl Parts {
    /// The ports alone, for a test that opens a real `Foundation`.
    pub fn ports(self) -> Ports {
        Ports {
            entries: self.entries,
            tools: self.tools,
            handlers: self.handlers,
            directory: self.directory,
            custody: self.custody,
            tasks: self.tasks,
        }
    }

    fn assemble(self, judge: Box<dyn Judge>) -> Sanctum {
        let opening = opening(&self.clock);
        Sanctum::assemble(
            Core {
                store: opening.store,
                cap: opening.cap,
                judge,
            },
            self.ports(),
        )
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
        Box::pin(async { Err(ABSENT) })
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
#[derive(Clone, Default)]
pub struct FakeCustody {
    script: Arc<Mutex<VecDeque<Scripted>>>,
    asked: Arc<Mutex<Vec<Job>>>,
}

struct Scripted {
    answer: Result<Answer, Refusal>,
    body: Vec<Vec<u8>>,
}

const UNSCRIPTED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("credentials_unavailable"),
    "Credentials cannot be used just now.",
);

impl FakeCustody {
    /// Answers the next job without an answer so.
    pub fn answers(self, answer: Result<Answer, Refusal>) -> Self {
        self.answers_with(answer, Vec::new())
    }

    /// The same, with a body behind the answer, chunk by chunk.
    pub fn answers_with(self, answer: Result<Answer, Refusal>, body: Vec<Vec<u8>>) -> Self {
        let scripted = Scripted { answer, body };
        self.script
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push_back(scripted);
        self
    }

    pub fn custody(&self) -> Custody {
        Custody {
            courier: Arc::new(self.clone()),
        }
    }

    /// Every job so far, in order.
    pub fn asked(&self) -> Vec<Job> {
        self.asked
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }
}

impl Courier for FakeCustody {
    fn job(&self, job: Job, _body: Vec<u8>) -> BoxFuture<'_, Result<Reply, Refusal>> {
        self.asked
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(job);
        let next = self
            .script
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .pop_front();
        Box::pin(async {
            let Scripted { answer, body } = next.ok_or(UNSCRIPTED)?;
            let body = body.into_iter().map(Ok).collect();
            Ok(Reply {
                answer: answer?,
                body: Source::new(Listed(body)),
            })
        })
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
