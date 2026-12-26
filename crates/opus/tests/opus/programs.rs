// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The programs a person runs, in a home whose Locus is a service that hears
//! it as the real one does. Each test plays the program.

#[path = "programs/brain.rs"]
mod brain;
#[path = "programs/browser.rs"]
mod browser;
#[path = "programs/definitions.rs"]
mod definitions;
#[path = "programs/server.rs"]
mod server;
#[path = "programs/service.rs"]
mod service;
#[path = "programs/terminal.rs"]
mod terminal;

use std::path::Path;
use std::sync::Arc;

use arca::testkit::Clock;
use compendium::Compendium;
use compendium::testkit::FakeBuilds;
use opus::ops::{
    ProgramCreate, ProgramDelete, ProgramHandlers, ProgramList, ProgramOutput, ProgramSession,
    ProgramUpdate, program::Written,
};
use opus::testkit::locus::backends::{Does, FakeBackends, Heard, Start};
use opus::testkit::{Hosts, NoPacks};
use opus::{EgressPolicy, LocusClient, LocusEndpoint, Opus, PackSource};
use prima::teller::{Answer, Job};
use prima::{
    AthanorId, Catalog, Class, EntryId, GateRejection, PersonId, Refusal, RunId, Seq, b64,
};
use sanctum::testing::{
    AllowGate, Directory, FakeCustody, Fences, Inline, LiveGate, NoQuota, Parts, Rights, alice,
    athanor_kept, athanor_of, people, person,
};
use sanctum::{Caller, Event, Execution, ExecutionFences, RawCall, RawSubject, Sanctum, Source};
use serde_json::value::to_raw_value;
use serde_json::{Value, json};

use crate::support::{SERVICE, root, signed_in, signs};

/// What Opus holds open, and the turns a test does.
struct Open(Fences);

impl ExecutionFences for Open {
    fn holds(
        &self,
        rows: &arca::AthanorRead<'_, '_>,
        execution: Execution,
    ) -> Result<bool, Refusal> {
        match execution {
            Execution::Run { run, attempt } => opus::ports::Fences.holds(rows, run, attempt),
            Execution::Turn { .. } => self.0.holds(rows, execution),
        }
    }
}

/// A home whose people run programs.
struct Home {
    sanctum: Arc<Sanctum>,
    opus: Arc<Opus>,
    backends: FakeBackends,
    /// What the home speaks to it with.
    locus: Arc<LocusClient>,
    custody: FakeCustody,
    rights: Rights,
    /// The turns that are under way.
    turns: Fences,
    clock: Clock,
    tasks: Arc<Inline>,
    who: Caller,
    me: PersonId,
}

/// What a home is opened with beside what every one here is.
struct Given {
    /// A folder, for a home that is opened again.
    folder: Option<std::path::PathBuf>,
    clock: Clock,
    packs: Arc<dyn PackSource>,
}

impl Default for Given {
    fn default() -> Self {
        Self {
            folder: None,
            clock: arca::testkit::clock(),
            packs: Arc::new(NoPacks),
        }
    }
}

fn endpoint(backends: &FakeBackends) -> LocusEndpoint {
    LocusEndpoint {
        worker: "http://127.0.0.1:1".to_owned(),
        service: SERVICE.to_owned(),
        host_api: "http://127.0.0.1:1".to_owned(),
        root: root(),
        builds: None,
        egress: EgressPolicy::default(),
        backends: Some(backends.endpoint()),
    }
}

impl Home {
    /// One whose Gate lets everybody in and asks nobody to sign.
    async fn open() -> Self {
        Self::given(Given::default()).await
    }

    async fn given(given: Given) -> Self {
        let gate = AllowGate::default();
        let rights = gate.rights.clone();
        let backends = FakeBackends::serve().await;
        let home = Self::of(given, backends, |parts| gate.sanctum(parts));
        Self { rights, ..home }
    }

    /// One whose Gate decides as a home's does, by its own rows, for its
    /// person's browser.
    async fn live() -> Self {
        let backends = FakeBackends::serve().await;
        let mut home = Self::of(Given::default(), backends, |parts| LiveGate.sanctum(parts));
        let (browser, me, _) = signed_in(&home.sanctum).await;
        (home.who, home.me) = (browser, me);
        home
    }

    fn of(given: Given, backends: FakeBackends, gate: impl FnOnce(Parts) -> Sanctum) -> Self {
        let Given {
            folder,
            clock,
            packs,
        } = given;
        assert!(folder.is_none(), "a home of a folder is opened by its test");
        let (tasks, custody, turns) = (
            Arc::new(Inline::default()),
            FakeCustody::default(),
            Fences::default(),
        );
        let parts = Parts {
            clock: clock.clone(),
            tasks: tasks.clone(),
            catalog: opus::ops::declare(sanctum::ops::declare(Catalog::default())),
            custody: custody.custody(),
            fences: Arc::new(Open(turns.clone())),
            directory: Arc::new(Directory::holding(&[&alice()])),
            ..Parts::default()
        };
        let parts = parts.with_domains(&[compendium::DOMAIN, opus::DOMAIN]);
        let sanctum = Arc::new(gate(parts));
        Self::on(sanctum, backends, (clock, tasks, custody, turns), packs)
    }

    fn on(
        sanctum: Arc<Sanctum>,
        backends: FakeBackends,
        (clock, tasks, custody, turns): (Clock, Arc<Inline>, FakeCustody, Fences),
        packs: Arc<dyn PackSource>,
    ) -> Self {
        let builds = Arc::new(FakeBuilds::default());
        let compendium = Compendium::new(sanctum.clone(), builds, Arc::new(NoQuota), Vec::new());
        let locus = Arc::new(LocusClient::new(Some(endpoint(&backends))));
        let opus = Opus::new(
            sanctum.clone(),
            Arc::new(compendium),
            locus.clone(),
            packs,
            Arc::new(NoQuota),
        );
        let me = people().seated[0];
        Self {
            sanctum,
            opus: Arc::new(opus),
            backends,
            locus,
            custody,
            rights: Rights::default(),
            turns,
            clock,
            tasks,
            who: person(me),
            me,
        }
    }

    /// Has the home speak to its Locus by itself, until what is answered is
    /// cancelled.
    fn speaks(&self) -> prima::task::Canceller {
        self.opus.start();
        let (cancel, speaks) = self.tasks.take("opus.programs").expect("it was started");
        tokio::spawn(speaks);
        cancel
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

    async fn deletes(&self, name: &str) -> Result<Value, GateRejection> {
        let first = self.opus.clone();
        let answered = self.sanctum.gate().answer::<ProgramDelete>(
            &self.who,
            raw(&json!({ "program": name })),
            |call| Box::pin(async move { ProgramHandlers::delete(&*first, call).await }),
            sanctum::unrepeatable,
        );
        Ok(read(answered.await?.get()))
    }

    /// The person's programs, as they see them.
    async fn lists(&self) -> Vec<Value> {
        let first = self.opus.clone();
        let answered = self.sanctum.gate().answer::<ProgramList>(
            &self.who,
            raw(&json!({})),
            |call| Box::pin(async move { ProgramHandlers::list(&*first, call).await }),
            sanctum::unrepeatable,
        );
        let mut listed = read(answered.await.unwrap().get());
        serde_json::from_value(listed["programs"]["programs"].take()).unwrap()
    }

    /// How the last session opened of the first program stands: its state and
    /// why it ended.
    async fn stands(&self) -> (String, Option<String>) {
        let listed = self.lists().await;
        let last = &listed[0]["sessions"][0];
        let reason = last["reason"].as_str().map(str::to_owned);
        (last["state"].as_str().unwrap().to_owned(), reason)
    }

    async fn acts(&self, raw: RawCall) -> Result<Value, GateRejection> {
        // No two things happen at one time, so that the last one is told.
        self.clock.advance_ms(1);
        let (first, again) = (self.opus.clone(), self.opus.clone());
        let answered = self.sanctum.gate().answer::<ProgramSession>(
            &self.who,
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

    async fn types(&self, name: &str, session: RunId, text: &str) -> Result<(), GateRejection> {
        self.acts(raw(&typing(name, session, text))).await.map(drop)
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

fn typing(name: &str, session: RunId, text: &str) -> Value {
    let write = json!({ "session": session, "base64": b64::encode(text.as_bytes()) });
    json!({ "program": name, "act": { "write": write } })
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
