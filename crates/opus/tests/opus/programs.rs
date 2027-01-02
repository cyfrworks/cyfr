// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The programs a person runs, in a home whose Locus is a service that hears
//! it as the real one does. Each test plays the program.

#[path = "programs/asked.rs"]
mod asked;
#[path = "programs/brain.rs"]
mod brain;
#[path = "programs/chats.rs"]
mod chats;
#[path = "programs/crash.rs"]
mod crash;
#[path = "programs/definitions.rs"]
mod definitions;
#[path = "programs/dropped.rs"]
mod dropped;
#[path = "programs/ended.rs"]
mod ended;
#[path = "programs/homes.rs"]
mod homes;
#[path = "programs/keys.rs"]
mod keys;
#[path = "programs/looped.rs"]
mod looped;
#[path = "programs/packs.rs"]
mod packs;
#[path = "programs/placed.rs"]
mod placed;
#[path = "programs/refused_hosts.rs"]
mod refused_hosts;
#[path = "programs/resumed.rs"]
mod resumed;
#[path = "programs/server.rs"]
mod server;
#[path = "programs/service.rs"]
mod service;
#[path = "programs/shown.rs"]
mod shown;
#[path = "programs/teller.rs"]
mod teller;
#[path = "programs/terminal.rs"]
mod terminal;
#[path = "programs/yields.rs"]
mod yields;

use std::collections::BTreeMap;
use std::path::Path;
use std::sync::{Arc, Mutex};

use arca::LeaseKeeper;
use arca::testkit::{Clock, opening_in};
use compendium::Compendium;
use compendium::testkit::FakeBuilds;
use opus::ops::{
    ProgramCreate, ProgramDelete, ProgramEmpty, ProgramFolder, ProgramHandlers, ProgramInput,
    ProgramInspect, ProgramInstall, ProgramList, ProgramOutput, ProgramRefusals, ProgramSession,
    ProgramUpdate, program::Written,
};
use opus::testkit::locus::backends::{Does, FakeBackends, Heard, Start};
use opus::{EgressPolicy, Loci, LocusClient, LocusEndpoint, LocusPlaces, Opus};
use prima::locus::worker::Root;
use prima::task::{BoxFuture, Canceller, Computing, Exit, Tasks, Work};
use prima::{
    AthanorId, Catalog, Class, EntryId, GateRejection, Generation, PersonId, Refusal, RunId, Seq,
    StandingId, TurnId, b64,
};
use sanctum::testing::{
    AllowGate, Directory, FakeCustody, Inline, LiveGate, NoQuota, Outside, Parts, alice,
    athanor_kept, athanor_of, bob, people, person,
};
use sanctum::{
    Caller, Event, Execution, ExecutionFences, Foundation, RawCall, RawSubject, Sanctum, Source,
    TurnClaim,
};
use serde_json::value::to_raw_value;
use serde_json::{Value, json};

use self::teller::Teller;
use crate::support::{Runtime, SERVICE, raised, signed_in, signs};

/// How the last session opened of `program` stands, as it is listed.
fn stands(program: &Value) -> (String, Option<String>) {
    let said = |it: &Value, name: &str| it[name].as_str().map(str::to_owned);
    let named = |it: &Value| said(it, "session");
    let (open, ended) = (&program["sessions"][0], &program["ended"][0]);
    if named(open) > named(ended) {
        (said(open, "state").unwrap(), None)
    } else {
        ("ended".to_owned(), said(ended, "reason"))
    }
}

/// The turns a test does, each at the fence it is open at.
#[derive(Clone, Default)]
struct Turns(Arc<Mutex<BTreeMap<TurnId, Generation>>>);

impl Turns {
    /// The step `fence` of the turn `n` of `person`'s, which `standing`
    /// started, goes on from here, and no earlier one of it.
    fn begins(
        &self,
        (n, fence): (u8, u64),
        person: PersonId,
        standing: Option<StandingId>,
    ) -> TurnClaim {
        let (turn, fence) = (TurnId::mint(1, [n; 10]), Generation::new(fence).unwrap());
        self.0.lock().unwrap().insert(turn, fence);
        TurnClaim::new(turn, fence, person, standing)
    }
}

/// What Opus holds open, and the turns a test does.
struct Open(Turns);

impl ExecutionFences for Open {
    fn holds(
        &self,
        rows: &arca::AthanorRead<'_, '_>,
        execution: Execution,
    ) -> Result<bool, Refusal> {
        match execution {
            Execution::Run { run, attempt } => opus::ports::Fences.holds(rows, run, attempt),
            Execution::Turn { turn, fence } => {
                Ok(self.0.0.lock().unwrap().get(&turn) == Some(&fence))
            }
        }
    }

    fn asked_by(
        &self,
        rows: &arca::AthanorRead<'_, '_>,
        execution: Execution,
    ) -> Result<Option<prima::Seq>, Refusal> {
        match execution {
            Execution::Run { run, attempt } => opus::ports::Fences.asked_by(rows, run, attempt),
            Execution::Turn { .. } => Ok(None),
        }
    }
}

/// What a home starts beside its test. Whatever a server of tools is spoken
/// with by goes on by itself, as in any home, and so does whatever passes on
/// what a program asks its providers, and a test goes on with the rest
/// where it says so.
struct Started(Arc<Inline>, Arc<Mutex<Vec<Speaks>>>);

/// What goes on by itself, and what cancels it.
type Speaks = (Canceller, tokio::task::JoinHandle<Exit>);

impl Tasks for Started {
    fn effect(&self, name: &'static str, work: BoxFuture<'static, ()>) {
        // Whoever asks for a place waits for it, and may stop.
        if name == "opus.place" {
            tokio::spawn(work);
        } else {
            self.0.effect(name, work);
        }
    }

    fn computes(&self, name: &'static str, work: Computing) {
        self.0.computes(name, work);
    }

    fn run(&self, name: &'static str, work: Work) {
        self.0.run(name, work);
        if matches!(
            name,
            "opus.tools_program" | "opus.program_keys" | "opus.program_install"
        ) {
            let (cancel, work) = self.0.take(name).expect("it was started now");
            let goes_on = tokio::spawn(work);
            self.1.lock().unwrap().push((cancel, goes_on));
        }
    }
}

/// A home whose people run programs.
struct Home {
    sanctum: Arc<Sanctum>,
    compendium: Arc<Compendium>,
    opus: Arc<Opus>,
    backends: FakeBackends,
    /// What the home speaks to it with.
    locus: Arc<LocusClient>,
    /// The turns that are under way.
    turns: Turns,
    clock: Clock,
    tasks: Arc<Inline>,
    /// Each task that a server of tools was started by, that passes on what a
    /// program asks, or that installs one.
    speaking: Arc<Mutex<Vec<Speaks>>>,
    who: Caller,
    me: PersonId,
    /// What keeps the home its own, for one that is in a folder.
    lease: Option<LeaseKeeper>,
    /// What seals and masks for it, for one whose programs are shown any of
    /// its person's credentials.
    teller: Option<Teller>,
}

fn endpoint(root: Root, backends: String) -> LocusEndpoint {
    LocusEndpoint {
        dial: Arc::new(Runtime::nowhere()),
        service: SERVICE.to_owned(),
        root,
        builds: None,
        backends: Some(backends),
    }
}

impl Home {
    /// One whose Gate lets everybody in and asks nobody to sign.
    async fn open() -> Self {
        Self::on(FakeBackends::serve().await)
    }

    /// The same of the home whose part of the service `backends` is.
    fn on(backends: FakeBackends) -> Self {
        let at = backends.address();
        Self::of((backends, at), None, |parts| {
            (AllowGate::default().sanctum(parts), None)
        })
    }

    /// One whose Gate decides as a home's does, by its own rows, for its
    /// person's browser.
    async fn live() -> Self {
        let backends = FakeBackends::serve().await;
        let at = backends.address();
        let teller = Some(Teller::serve());
        let home = Self::of((backends, at), teller, |parts| {
            (LiveGate.sanctum(parts), None)
        });
        home.signed_in().await
    }

    /// The same of the home whose part of the service `backends` is, which
    /// shows its programs nothing.
    async fn live_on(backends: FakeBackends) -> Self {
        let at = backends.address();
        let home = Self::of((backends, at), None, |parts| {
            (LiveGate.sanctum(parts), None)
        });
        home.signed_in().await
    }

    /// The home in `folder`, made there if there is none, whose service is at
    /// `at`. It decides as a home does.
    async fn within(folder: &Path, backends: FakeBackends, at: String) -> Self {
        Self::opened(folder, backends, at).signed_in().await
    }

    /// The same, which nobody signs in to.
    fn opened(folder: &Path, backends: FakeBackends, at: String) -> Self {
        Self::of((backends, at), None, |parts| {
            let opening = opening_in(folder, None, &parts.domains(), &parts.clock).unwrap();
            let base = Foundation::new(opening.store, opening.cap);
            (base.open(parts.ports()), Some(opening.lease))
        })
    }

    async fn signed_in(self) -> Self {
        let (who, me, _) = signed_in(&self.sanctum).await;
        Self { who, me, ..self }
    }

    /// Lets the home go, for whoever opens it next.
    async fn gives_up(self) -> FakeBackends {
        let lease = self.lease.expect("the home is in a folder");
        lease.release().await.unwrap();
        self.backends
    }

    fn of(
        (backends, at): (FakeBackends, String),
        teller: Option<Teller>,
        gate: impl FnOnce(Parts) -> (Sanctum, Option<LeaseKeeper>),
    ) -> Self {
        let own = endpoint(backends.root(), at);
        Self::at(backends, (Some(own), None), teller, gate)
    }

    /// One with this Locus of its own, or none, which is given places by
    /// whoever hosts it. What a test looks at is `backends`.
    fn at(
        backends: FakeBackends,
        (own, places): (Option<LocusEndpoint>, Option<Arc<dyn LocusPlaces>>),
        teller: Option<Teller>,
        gate: impl FnOnce(Parts) -> (Sanctum, Option<LeaseKeeper>),
    ) -> Self {
        let custody = match &teller {
            Some(teller) => teller.custody(),
            None => FakeCustody::default().custody(),
        };
        let home = Self::with_custody(custody, backends, (own, places), gate);
        Self { teller, ..home }
    }

    /// The same, whose teller is asked by `custody`.
    fn with_custody(
        custody: sanctum::Custody,
        backends: FakeBackends,
        (own, places): (Option<LocusEndpoint>, Option<Arc<dyn LocusPlaces>>),
        gate: impl FnOnce(Parts) -> (Sanctum, Option<LeaseKeeper>),
    ) -> Self {
        let (tasks, turns) = (Arc::new(Inline::default()), Turns::default());
        let speaking = Arc::default();
        let clock = arca::testkit::clock();
        let parts = Parts {
            home: backends.home(),
            clock: clock.clone(),
            tasks: Arc::new(Started(tasks.clone(), Arc::clone(&speaking))),
            catalog: opus::ops::declare(sanctum::ops::declare(Catalog::default())),
            custody,
            fences: Arc::new(Open(turns.clone())),
            tools: Arc::new(opus::ports::ToolTable),
            definitions: Arc::new(opus::ports::DefinitionTable {
                egress: opus::EgressPolicy::default(),
                readers: Arc::new(opus::testkit::NobodyWaits),
            }),
            directory: Arc::new(Directory::holding(&[&alice(), &bob()])),
            ..Parts::default()
        };
        let parts = parts.with_domains(&[compendium::DOMAIN, opus::DOMAIN]);
        let (sanctum, lease) = gate(parts);
        let sanctum = Arc::new(sanctum);
        let builds = Arc::new(FakeBuilds::default());
        let compendium = Compendium::new(
            sanctum.clone(),
            builds,
            Arc::new(Outside::default()),
            Arc::new(NoQuota),
            Vec::new(),
        );
        let compendium = Arc::new(compendium);
        let locus = LocusClient::new(backends.home(), own);
        let locus = Arc::new(locus);
        let opus = Opus::new(
            sanctum.clone(),
            compendium.clone(),
            Loci::new(sanctum.clone(), locus.clone(), places),
            EgressPolicy::default(),
            Arc::new(Outside::default()),
            Arc::new(NoQuota),
            Arc::new(opus::testkit::NobodyWaits),
        );
        let me = people().seated[0];
        Self {
            sanctum,
            compendium,
            opus: Arc::new(opus),
            backends,
            locus,
            turns,
            clock,
            tasks,
            speaking,
            who: person(me),
            me,
            lease,
            teller: None,
        }
    }

    /// The same home as `who` has it, who is `me` there.
    fn seen_by(&self, who: Caller, me: PersonId) -> Self {
        Self {
            sanctum: self.sanctum.clone(),
            compendium: self.compendium.clone(),
            opus: self.opus.clone(),
            backends: self.backends.of(self.backends.home()),
            locus: self.locus.clone(),
            turns: self.turns.clone(),
            clock: self.clock.clone(),
            tasks: self.tasks.clone(),
            speaking: self.speaking.clone(),
            who,
            me,
            lease: None,
            teller: None,
        }
    }

    /// Goes on with what the home started as `name`, until what is answered
    /// is cancelled.
    fn runs(&self, name: &str) -> Canceller {
        let (cancel, work) = self.tasks.take(name).expect("it was started");
        tokio::spawn(work);
        cancel
    }

    /// Has the home speak to its Locus by itself, until what is answered is
    /// cancelled.
    fn speaks(&self) -> prima::task::Canceller {
        self.opus.start();
        self.runs("opus.programs")
    }

    // --- What its people ask ---

    async fn creates(&self, args: &Value) -> Result<Value, GateRejection> {
        self.create(raw(args)).await
    }

    async fn create(&self, raw: RawCall) -> Result<Value, GateRejection> {
        let (first, again) = (self.opus.clone(), self.opus.clone());
        let answered = self.sanctum.gate().answer::<ProgramCreate>(
            &self.who,
            raw,
            |call| Box::pin(async move { ProgramHandlers::create(&*first, call).await }),
            |call| Box::pin(async move { again.create_repeat(call).await }),
        );
        Ok(read(answered.await?.get()))
    }

    async fn update(&self, raw: RawCall) -> Result<Value, GateRejection> {
        let (first, again) = (self.opus.clone(), self.opus.clone());
        let answered = self.sanctum.gate().answer::<ProgramUpdate>(
            &self.who,
            raw,
            |call| Box::pin(async move { ProgramHandlers::update(&*first, call).await }),
            |call| Box::pin(async move { again.update_repeat(call).await }),
        );
        Ok(read(answered.await?.get()))
    }

    /// Removes the program `name` as it is now.
    async fn deletes(&self, name: &str) -> Result<Value, GateRejection> {
        let listed = self.lists().await;
        let it = listed.iter().find(|it| it["program"] == name);
        let seen = it.expect("it is there")["revision"].as_u64().unwrap();
        self.deletes_at(name, seen).await
    }

    /// Removes the program `name`, which its person saw at the revision `seen`.
    async fn deletes_at(&self, name: &str, seen: u64) -> Result<Value, GateRejection> {
        let first = self.opus.clone();
        let answered = self.sanctum.gate().answer::<ProgramDelete>(
            &self.who,
            raw(&json!({ "program": name, "seen": seen })),
            |call| Box::pin(async move { ProgramHandlers::delete(&*first, call).await }),
            sanctum::unrepeatable,
        );
        Ok(read(answered.await?.get()))
    }

    /// Empties the folder `seen` of the program `name`.
    async fn empties(&self, name: &str, seen: &str) -> Result<Value, GateRejection> {
        let first = self.opus.clone();
        let answered = self.sanctum.gate().answer::<ProgramEmpty>(
            &self.who,
            raw(&json!({ "program": name, "seen": seen })),
            |call| Box::pin(async move { ProgramHandlers::empty(&*first, call).await }),
            sanctum::unrepeatable,
        );
        Ok(read(answered.await?.get()))
    }

    /// How full the folder is that the program `name` keeps.
    async fn keeps(&self, name: &str) -> Result<Value, GateRejection> {
        let first = self.opus.clone();
        let answered = self.sanctum.gate().answer::<ProgramFolder>(
            &self.who,
            raw(&json!({ "program": name })),
            |call| Box::pin(async move { ProgramHandlers::folder(&*first, call).await }),
            sanctum::unrepeatable,
        );
        Ok(read(answered.await?.get()))
    }

    async fn inspects(&self, name: &str) -> Result<Value, GateRejection> {
        let first = self.opus.clone();
        let answered = self.sanctum.gate().answer::<ProgramInspect>(
            &self.who,
            raw(&json!({ "program": name })),
            |call| Box::pin(async move { ProgramHandlers::inspect(&*first, call).await }),
            sanctum::unrepeatable,
        );
        Ok(read(answered.await?.get()))
    }

    /// The programs of whoever asks, if they may.
    async fn asks_for_them(&self) -> Result<Vec<Value>, GateRejection> {
        let first = self.opus.clone();
        let answered = self.sanctum.gate().answer::<ProgramList>(
            &self.who,
            raw(&json!({})),
            |call| Box::pin(async move { ProgramHandlers::list(&*first, call).await }),
            sanctum::unrepeatable,
        );
        let mut listed = read(answered.await?.get());
        Ok(serde_json::from_value(listed["programs"]["programs"].take()).unwrap())
    }

    /// The person's programs, as they see them.
    async fn lists(&self) -> Vec<Value> {
        self.asks_for_them().await.unwrap()
    }

    /// How the last session opened of the first program stands: its state and
    /// why it ended.
    async fn stands(&self) -> (String, Option<String>) {
        stands(&self.lists().await[0])
    }

    async fn acts(&self, raw: RawCall) -> Result<Value, GateRejection> {
        self.acts_as(&self.who, raw).await
    }

    async fn acts_as(&self, who: &Caller, raw: RawCall) -> Result<Value, GateRejection> {
        // No two things happen at one time, so that the last one is told.
        self.clock.advance_ms(1);
        let (first, again) = (self.opus.clone(), self.opus.clone());
        let answered = self.sanctum.gate().answer::<ProgramSession>(
            who,
            raw,
            |call| Box::pin(async move { ProgramHandlers::session(&*first, call).await }),
            |call| Box::pin(async move { again.session_repeat(call).await }),
        );
        Ok(read(answered.await?.get()))
    }

    /// Opens a terminal of the program `name`.
    async fn opens(&self, name: &str) -> Result<RunId, GateRejection> {
        let opened = self.acts(raw(&opening(name))).await?;
        let session = opened["opened"]["session"].as_str().unwrap();
        Ok(RunId::parse(session).unwrap())
    }

    /// Gives a terminal what `args` say of it: letters, or its size.
    async fn gives(&self, args: &Value) -> Result<(), GateRejection> {
        self.gives_as(&self.who, args).await
    }

    async fn gives_as(&self, who: &Caller, args: &Value) -> Result<(), GateRejection> {
        self.clock.advance_ms(1);
        let first = self.opus.clone();
        let answered = self.sanctum.gate().answer::<ProgramInput>(
            who,
            raw(args),
            |call| Box::pin(async move { ProgramHandlers::input(&*first, call).await }),
            sanctum::unrepeatable,
        );
        assert_eq!(read(answered.await?.get()), json!({ "taken": {} }));
        Ok(())
    }

    async fn types(&self, name: &str, session: RunId, text: &str) -> Result<(), GateRejection> {
        self.gives(&typing(name, session, text.as_bytes())).await
    }

    async fn closes(&self, name: &str, session: RunId) -> Result<(), GateRejection> {
        let args = json!({ "program": name, "act": { "close": { "session": session } } });
        self.acts(raw(&args)).await.map(drop)
    }

    /// What the terminal shows from here on, or from after what was read.
    async fn watches(
        &self,
        name: &str,
        session: RunId,
        after: Option<u64>,
    ) -> Result<Source<Event<Written>>, GateRejection> {
        let subject = json!({ "program": name, "session": session });
        let subject = RawSubject(to_raw_value(&subject).unwrap().into());
        let grant = self
            .sanctum
            .gate()
            .open::<ProgramOutput>(&self.who, subject)
            .await?;
        Ok(ProgramHandlers::output(&*self.opus, grant, after.map(Seq)).await?)
    }

    fn athanor(&self) -> AthanorId {
        athanor_of(self.me)
    }
}

fn read(answer: &str) -> Value {
    serde_json::from_str(answer).unwrap()
}

fn raw(args: &Value) -> RawCall {
    RawCall::new(to_raw_value(args).unwrap().into())
}

/// The same call under a key.
fn keyed(key: &str, args: &Value) -> RawCall {
    RawCall {
        idem: Some(key.to_owned()),
        ..raw(args)
    }
}

/// A program at its terminal alone, with a folder of its own.
fn shell() -> Value {
    json!({
        "program": "shell", "way": "terminal", "command": "the-shell",
        "folder": { "kept": { "megabytes": 64 } },
    })
}

fn opening(name: &str) -> Value {
    json!({ "program": name, "act": { "open": { "columns": 80, "rows": 24 } } })
}

fn typing(name: &str, session: RunId, bytes: &[u8]) -> Value {
    json!({ "program": name, "session": session, "input": { "base64": b64::encode(bytes) } })
}

fn sizing(name: &str, session: RunId, columns: u64, rows: u64) -> Value {
    let size = json!({ "columns": columns, "rows": rows });
    json!({ "program": name, "session": session, "input": { "size": size } })
}

/// A terminal that shows whatever is typed, and ends at `exit`.
fn echoes(heard: Heard<'_>) -> Vec<Does> {
    match heard {
        Heard::Started(_) => vec![Does::Writes(b"$ ".to_vec())],
        Heard::Bytes(b"exit") => vec![Does::Writes(b"bye".to_vec()), Does::Exits(3)],
        Heard::Bytes(bytes) => vec![Does::Writes(bytes.to_vec())],
        Heard::Line(_) | Heard::Resized(_) => Vec::new(),
    }
}

/// The next of what a terminal shows, as text, the end of it as why.
async fn shows(source: &mut Source<Event<Written>>) -> String {
    match source.next().await.expect("the stream goes on").data {
        Written::Base64(text) => String::from_utf8(b64::decode(&text).unwrap()).unwrap(),
        Written::Missed(missed) => format!("missed {missed}"),
        Written::Ended(ended) => format!("ended: {}", ended.reason.unwrap_or_default()),
    }
}

fn refused(rejected: &GateRejection) -> (Class, &str) {
    let refusal = rejected.refusal();
    (refusal.class, refusal.reason.as_str())
}
