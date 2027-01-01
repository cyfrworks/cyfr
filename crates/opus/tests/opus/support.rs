// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home with the shipped entries and an Opus on a Locus, whose two ends a
//! test plays (`opus::testkit::locus::worker`).

#![allow(dead_code, reason = "each test file plays the parts it needs")]

use std::collections::VecDeque;
use std::future::poll_fn;
use std::net::IpAddr;
use std::ops::Deref;
use std::path::{Path, PathBuf};
use std::pin::pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock, Weak};
use std::task::Poll;

use arca::testkit::opening_in;
use arca::{AthanorRead, FileStanding, Lane, LeaseKeeper, Quota};
use compendium::ops::{EntryActivate, EntryDeactivate, EntryRemove};
use compendium::testkit::FakeBuilds;
use compendium::{Acted, Compendium, Shipped};
use opus::ops::{RunHandlers, RunStart, RunStartAnswer, ToolserverCall, ToolserverCallAnswer};
use opus::ports::{Called, LocusDial};
pub use opus::testkit::locus::runtime::Runtime;
pub use opus::testkit::locus::worker::*;
use opus::testkit::{Hosts, Papers, Tools};
use opus::{EgressPolicy, LocusEndpoint, Opus, RunView};
use prima::json::Value;
use prima::task::BoxFuture;
use prima::{CardId, Catalog, Ingress, PersonId, Refusal, RunId, ScopeId, ScopeSet, Seq, ThreadId};
use sanctum::ops::{SystemCards, SystemHandlers, SystemSettle, system};
use sanctum::testing::{
    Account, Directory, FakeCustody, LineAnswer, LiveGate, NoQuota, Outside, Parts, alice,
    athanor_kept, athanor_of, bob, person,
};
use sanctum::{
    Caller, Custody, Foundation, Handlers, Outcome, RawCall, RawSubject, Sanctum, Subscribe,
    Subscription,
};
use serde_json::json;
use serde_json::value::to_raw_value;
use wit_component::{
    ComponentEncoder, IndexType, StringEncoding, dummy_module, embed_component_metadata,
};
use wit_parser::{LiftLowerAbi, ManglingAndAbi, Resolve};

/// A folder of a home's or of an entry's, which goes with the test however it
/// ends.
pub struct Folder(PathBuf);

impl Folder {
    pub fn new() -> Self {
        static MADE: AtomicU64 = AtomicU64::new(0);
        let nth = MADE.fetch_add(1, Ordering::Relaxed);
        let name = format!("opus-home-{}-{nth}", std::process::id());
        Self(std::env::temp_dir().join(name))
    }
}

impl Deref for Folder {
    type Target = Path;

    fn deref(&self) -> &Path {
        &self.0
    }
}

impl Drop for Folder {
    fn drop(&mut self) {
        // One that nothing was opened in is not there.
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// The release's seed folder.
pub fn seed() -> std::path::PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../seed")
}

/// The fence of a run or a turn as the Gate asks for it, as a home wires it: a
/// run's is Opus's to say, and a turn's a test's.
#[derive(Default)]
pub struct RunFences(pub sanctum::testing::Fences, pub RunsOver);

/// Which transaction that asks for a turn runs past its time: the one after so
/// many others. Clones are one.
#[derive(Clone, Default)]
pub struct RunsOver(Arc<Mutex<Option<usize>>>);

impl RunsOver {
    pub fn after(&self, others: usize) {
        *self.0.lock().unwrap() = Some(others);
    }

    /// Whether that is still to come.
    pub fn is_due(&self) -> bool {
        self.0.lock().unwrap().is_some()
    }

    fn asks(&self) -> Result<(), Refusal> {
        let mut left = self.0.lock().unwrap();
        match left.take() {
            Some(0) => return Err(arca::StoreError::Timeout.into()),
            others => *left = others.map(|others| others - 1),
        }
        Ok(())
    }
}

/// The thread that every turn a test begins is in.
pub fn thread_of_turns() -> prima::ThreadId {
    prima::ThreadId::mint(1, [6; 10])
}

/// What every thread of anyone's is called, where a card names one. Clones are
/// one, which a test sets.
#[derive(Clone)]
pub struct Threads(pub Arc<Mutex<String>>);

impl Default for Threads {
    fn default() -> Self {
        Self(Arc::new(Mutex::new("The \"garden\"".to_owned())))
    }
}

impl opus::ports::RunReaders for Threads {
    fn waits(&self, _rows: &AthanorRead<'_, '_>, _run: RunId) -> Result<bool, Refusal> {
        Ok(false)
    }

    fn called(
        &self,
        _rows: &AthanorRead<'_, '_>,
        _thread: ThreadId,
    ) -> Result<Option<Called>, Refusal> {
        Ok(Some(Called::Titled(self.0.lock().unwrap().clone())))
    }
}

impl sanctum::ExecutionFences for RunFences {
    fn holds(
        &self,
        rows: &arca::AthanorRead<'_, '_>,
        execution: sanctum::Execution,
    ) -> Result<bool, Refusal> {
        match execution {
            sanctum::Execution::Run { run, attempt } => {
                opus::ports::Fences.holds(rows, run, attempt)
            }
            sanctum::Execution::Turn { .. } => {
                self.1.asks()?;
                self.0.holds(rows, execution)
            }
        }
    }

    fn read_scopes(
        &self,
        rows: &arca::AthanorRead<'_, '_>,
        execution: sanctum::Execution,
    ) -> Result<Option<ScopeSet>, Refusal> {
        match execution {
            sanctum::Execution::Run { run, attempt } => {
                opus::ports::Fences.read_scopes(rows, run, attempt)
            }
            sanctum::Execution::Turn { .. } => self.0.read_scopes(rows, execution),
        }
    }

    fn asked_by(
        &self,
        rows: &arca::AthanorRead<'_, '_>,
        execution: sanctum::Execution,
    ) -> Result<Option<prima::Seq>, Refusal> {
        match execution {
            sanctum::Execution::Run { run, attempt } => {
                opus::ports::Fences.asked_by(rows, run, attempt)
            }
            sanctum::Execution::Turn { .. } => Ok(None),
        }
    }

    fn place(
        &self,
        rows: &arca::AthanorRead<'_, '_>,
        execution: sanctum::Execution,
    ) -> Result<Option<sanctum::Place>, Refusal> {
        self.0.place(rows, execution)
    }
}

/// What a test's tool server does of the next call.
pub enum Served {
    /// Answers this, having read these scopes.
    Returns(&'static str, Vec<ScopeId>),
    /// Refuses so, having read these scopes.
    Refuses(Refusal, Vec<ScopeId>),
    /// Is asked, and never answers.
    Stalls,
}

/// Whoever answers `toolserver.call` in a test's home. The Gate admits each
/// call first, as it does in any home. Clones are the same servers.
#[derive(Clone, Default)]
pub struct Servers(Arc<Serving>);

#[derive(Default)]
struct Serving {
    sanctum: OnceLock<Weak<Sanctum>>,
    script: Mutex<VecDeque<Served>>,
    asked: Mutex<Vec<String>>,
}

impl Servers {
    pub fn then(&self, served: Served) {
        self.0.script.lock().unwrap().push_back(served);
    }

    /// The tool of every call that was admitted, in order.
    pub fn asked(&self) -> Vec<String> {
        self.0.asked.lock().unwrap().clone()
    }
}

impl Handlers for Servers {
    fn call(&self, call: sanctum::Dispatch) -> BoxFuture<'_, Outcome> {
        Box::pin(async move {
            let sanctum = self.0.sanctum.get().and_then(Weak::upgrade).unwrap();
            let serving = self.0.clone();
            let answered = sanctum.gate().answer::<ToolserverCall>(
                &call.caller,
                call.raw,
                |call| {
                    Box::pin(async move {
                        serving.asked.lock().unwrap().push(call.args().tool.clone());
                        let next = serving.script.lock().unwrap().pop_front();
                        match next.expect("the test says what its server does") {
                            Served::Returns(content, read) => {
                                read.into_iter().for_each(|scope| call.drew_on(scope));
                                Ok(ToolserverCallAnswer::Returned {
                                    content: content.to_owned(),
                                    cut: false,
                                    failed: false,
                                })
                            }
                            Served::Refuses(why, read) => {
                                read.into_iter().for_each(|scope| call.drew_on(scope));
                                Err(why)
                            }
                            Served::Stalls => std::future::pending().await,
                        }
                    })
                },
                sanctum::unrepeatable,
            );
            answered.await
        })
    }

    fn subscribe(&self, _: Subscribe) -> BoxFuture<'_, Result<Subscription, Refusal>> {
        unreachable!("a run opens no stream")
    }
}

/// Where a test's browser is.
const ORIGIN: &str = "https://home.example";

/// The first account that ever was, signed in to a home whose Gate decides by
/// its own rows (`signs_in`). They administer it.
pub async fn signed_in(sanctum: &Sanctum) -> (Caller, PersonId, prima::AthanorId) {
    signs_in(sanctum, &alice()).await
}

/// `account`, which the home lets in, signed in: the caller its browser is,
/// who it is there, and their athanor.
pub async fn signs_in(
    sanctum: &Sanctum,
    account: &Account,
) -> (Caller, PersonId, prima::AthanorId) {
    let session = sanctum::testing::signs_in(sanctum, account, ORIGIN);
    let (people, session) = (sanctum.people(), session.await.unwrap());
    let browser = people.session(&session.token, ORIGIN, Ingress::Loopback);
    let browser = browser.await.unwrap();
    let me = browser.person();
    (browser.into(), me, athanor_kept(sanctum, me).await)
}

/// How a test's home decides, and where its rows are.
enum Gate<'f> {
    /// As these say, in turn.
    Says(Vec<LineAnswer>),
    /// By its own rows, as a home does.
    Live,
    /// The same, in this folder.
    Within(&'f Path),
}

/// A home whose first person holds the shipped entries.
pub struct Home {
    pub sanctum: Arc<Sanctum>,
    pub compendium: Arc<Compendium>,
    pub opus: Arc<Opus>,
    pub custody: FakeCustody,
    /// Where its hosts are, and what it looked up.
    pub hosts: Hosts,
    /// Who the Gate of this opening lets in.
    pub rights: sanctum::testing::Rights,
    /// The turns of its people that go on, and what each has read.
    pub turns: sanctum::testing::Fences,
    /// Which transaction of a turn's runs past its time.
    pub runs_over: RunsOver,
    /// The files its people have, which its runs reach.
    pub papers: Papers,
    /// Opus as a home opens it, whose runs reach the files it keeps itself.
    bare: Opus,
    /// The servers whose tools its runs call.
    pub servers: Servers,
    /// What the threads of its people are called.
    pub threads: Threads,
    /// The store's clock, which a test moves by hand.
    pub clock: arca::testkit::Clock,
    /// The work the home's parts started, which a test runs.
    pub tasks: Arc<sanctum::testing::Inline>,
    pub me: PersonId,
    /// The athanor of `me`.
    pub athanor: prima::AthanorId,
    /// What holds the folder of one that is in one.
    lease: Option<LeaseKeeper>,
}

impl Home {
    /// One on the Locus whose runtime is `runtime`. Guarded calls are answered
    /// as `lines` say, hosts are where `hosts` say, and `egress` is what the
    /// operator said of them.
    pub async fn open<R: LocusDial + Clone + 'static>(
        runtime: &R,
        lines: Vec<LineAnswer>,
        hosts: Hosts,
        egress: EgressPolicy,
        custody: FakeCustody,
    ) -> Self {
        let places = (runtime, hosts, egress);
        let teller = custody.custody();
        Self::of(Gate::Says(lines), places, custody, teller).await.0
    }

    /// The same home with the Gate a home has, which decides by its own
    /// rows: its one person is an account that signed in, and the caller
    /// their browser is.
    pub async fn open_live(
        runtime: &Runtime,
        hosts: Hosts,
        egress: EgressPolicy,
    ) -> (Self, sanctum::Caller) {
        let custody = FakeCustody::default();
        let teller = custody.unkept();
        Self::open_with(runtime, hosts, egress, custody, teller).await
    }

    /// The same, with the teller that `teller` asks.
    pub async fn open_with(
        runtime: &Runtime,
        hosts: Hosts,
        egress: EgressPolicy,
        custody: FakeCustody,
        teller: Custody,
    ) -> (Self, sanctum::Caller) {
        let places = (runtime, hosts, egress);
        let (home, browser) = Self::of(Gate::Live, places, custody, teller).await;
        (home, browser.expect("its person signed in"))
    }

    /// The home in `folder`, made there if there is none.
    pub async fn within(
        folder: &Path,
        runtime: &Runtime,
        hosts: Hosts,
        custody: FakeCustody,
    ) -> (Self, sanctum::Caller) {
        let teller = custody.unkept();
        Self::within_with(folder, runtime, hosts, custody, teller).await
    }

    /// The same, with the teller that `teller` asks.
    pub async fn within_with(
        folder: &Path,
        runtime: &Runtime,
        hosts: Hosts,
        custody: FakeCustody,
        teller: Custody,
    ) -> (Self, sanctum::Caller) {
        let places = (runtime, hosts, listed(&[]));
        let (home, browser) = Self::of(Gate::Within(folder), places, custody, teller).await;
        (home, browser.expect("its person signed in"))
    }

    /// The turn `turn` of its first person's is under way from here on, in
    /// `thread_of_turns`, and has read their own athanor.
    pub fn begins(&self, turn: prima::TurnId) -> sanctum::Execution {
        let fence = prima::Generation::FIRST;
        let step = sanctum::Execution::Turn { turn, fence };
        let place = sanctum::Place::new(thread_of_turns(), None);
        self.turns.open(self.me, step);
        self.turns.acts_at(self.me, step, place);
        step
    }

    /// Lets the home go, for whoever opens it next.
    pub async fn closes(self) {
        let lease = self.lease.expect("the home is in a folder");
        lease.release().await.unwrap();
    }

    async fn of<R: LocusDial + Clone + 'static>(
        gate: Gate<'_>,
        (runtime, hosts, egress): (&R, Hosts, EgressPolicy),
        custody: FakeCustody,
        teller: Custody,
    ) -> (Self, Option<sanctum::Caller>) {
        let clock = arca::testkit::clock();
        let tasks = Arc::new(sanctum::testing::Inline::default());
        let (servers, threads) = (Servers::default(), Threads::default());
        let turns = sanctum::testing::Fences::default();
        let runs_over = RunsOver::default();
        let parts = Parts {
            clock: clock.clone(),
            tasks: tasks.clone(),
            catalog: opus::ops::declare(compendium::ops::declare(sanctum::ops::declare(
                Catalog::default(),
            ))),
            custody: teller,
            handlers: Arc::new(servers.clone()),
            entries: Arc::new(compendium::ports::Facts),
            definitions: Arc::new(opus::ports::DefinitionTable {
                egress: egress.clone(),
                readers: Arc::new(threads.clone()),
            }),
            fences: Arc::new(RunFences(turns.clone(), runs_over.clone())),
            directory: Arc::new(Directory::holding(&[&alice(), &bob()])),
            ..Parts::default()
        };
        let parts = parts.with_domains(&[compendium::DOMAIN, opus::DOMAIN]);
        let live = !matches!(gate, Gate::Says(_));
        let mut fresh = true;
        let mut lease = None;
        let (sanctum, rights) = match gate {
            Gate::Says(lines) => {
                let gate = sanctum::testing::lines(lines);
                let rights = gate.rights.clone();
                (gate.sanctum(parts), rights)
            }
            Gate::Live => (LiveGate.sanctum(parts), Default::default()),
            Gate::Within(folder) => {
                let opening = opening_in(folder, None, &parts.domains(), &clock).unwrap();
                fresh = opening.standing == FileStanding::Fresh;
                lease = Some(opening.lease);
                let base = Foundation::new(opening.store, opening.cap);
                (base.open(parts.ports()), Default::default())
            }
        };
        let sanctum = Arc::new(sanctum);
        let kept = servers.0.sanctum.set(Arc::downgrade(&sanctum));
        assert!(kept.is_ok());
        let papers = Papers::new(sanctum.store());
        let builds = Arc::new(FakeBuilds::default());
        let quota = Arc::new(NoQuota);
        let compendium = Arc::new(Compendium::new(
            sanctum.clone(),
            builds,
            Arc::new(Outside::default()),
            quota,
            Vec::new(),
        ));
        let (browser, me, athanor) = if live {
            let (browser, me, athanor) = signed_in(&sanctum).await;
            (Some(browser), me, athanor)
        } else {
            let me = sanctum::testing::people().seated[0];
            (None, me, athanor_of(me))
        };
        if fresh {
            let shipped = Shipped::all(&seed()).unwrap();
            let filled = compendium::testkit::fill(&compendium, athanor, &shipped);
            filled.await.unwrap();
        }
        let endpoint = LocusEndpoint {
            dial: Arc::new(runtime.clone()),
            service: SERVICE.to_owned(),
            root: root(),
            builds: None,
            backends: None,
        };
        let opus = hosts.clone().under(egress);
        let opus = opus.opus(sanctum.clone(), compendium.clone(), endpoint);
        let bare = opus;
        let opus = Tools::named(&["toolserver.call"]).of(&papers.of(&bare));
        let opus = Arc::new(opus);
        let home = Self {
            sanctum,
            compendium,
            opus,
            custody,
            hosts,
            rights,
            turns,
            runs_over,
            papers,
            bare,
            servers,
            threads,
            clock,
            tasks,
            me,
            athanor,
            lease,
        };
        (home, browser)
    }

    /// The same home, whose runs reach its people's files as it keeps them.
    pub fn on_its_own_files(self) -> Self {
        let opus = Arc::new(self.bare.clone());
        Self { opus, ..self }
    }

    /// The same, where each person stores no more than `quota` says.
    pub fn held_to(self, quota: Arc<dyn Quota>) -> Self {
        let opus = Arc::new(opus::testkit::held_to(&self.bare, quota));
        Self { opus, ..self }
    }

    /// `run.start` by the home's first person, through the Gate.
    pub async fn start(&self, entry: &str, function: &str, input: serde_json::Value) -> RunId {
        self.start_keyed(None, entry, function, input)
            .await
            .unwrap()
    }

    pub async fn start_keyed(
        &self,
        key: Option<&str>,
        entry: &str,
        function: &str,
        input: serde_json::Value,
    ) -> Result<RunId, sanctum::GateRejection> {
        let caller = person(self.me);
        self.start_as(&caller, key, entry, function, input).await
    }

    /// `run.start` by `caller`, through the Gate.
    pub async fn start_as(
        &self,
        caller: &sanctum::Caller,
        key: Option<&str>,
        entry: &str,
        function: &str,
        input: serde_json::Value,
    ) -> Result<RunId, sanctum::GateRejection> {
        let called = (entry, function, input);
        let answered = self.answers_start(caller, key, called).await?;
        let RunStartAnswer::Started { run } = serde_json::from_str(answered.get()).unwrap();
        Ok(run)
    }

    /// What `caller` is answered `run.start` by the Gate.
    pub async fn answers_start(
        &self,
        caller: &Caller,
        key: Option<&str>,
        (entry, function, input): (&str, &str, serde_json::Value),
    ) -> Outcome {
        let args = json!({ "entry": entry, "function": function, "input": input });
        let call = RawCall {
            idem: key.map(str::to_owned),
            ..RawCall::new(to_raw_value(&args).unwrap().into())
        };
        let (first, again) = (self.opus.clone(), self.opus.clone());
        let answered = self.sanctum.gate().answer::<RunStart>(
            caller,
            call,
            |call| Box::pin(async move { RunHandlers::start(&*first, call).await }),
            |call| Box::pin(async move { RunHandlers::start_repeat(&*again, call).await }),
        );
        answered.await
    }

    /// The run as its person sees it.
    pub async fn run(&self, run: RunId) -> Option<RunView> {
        self.run_of(self.me, run).await
    }

    pub async fn run_of(&self, who: PersonId, run: RunId) -> Option<RunView> {
        let (opus, me, athanor) = (self.opus.clone(), self.me, self.athanor);
        let read = self.sanctum.store().read(move |tx| {
            let theirs = if who == me { athanor } else { athanor_of(who) };
            let grant = arca::testkit::athanor(tx, theirs);
            opus.runs().get(&tx.athanor(&grant), run)
        });
        read.await.unwrap()
    }

    /// The changed default that every credential of `run` goes by.
    pub async fn moved(&self, run: RunId) -> Option<String> {
        let (opus, athanor) = (self.opus.clone(), self.athanor);
        let read = self.sanctum.store().read(move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            opus.runs().moved(&tx.athanor(&grant), run)
        });
        read.await.unwrap()
    }

    /// Every event the run has said.
    pub async fn events(&self, run: RunId) -> Vec<Value> {
        let (opus, athanor) = (self.opus.clone(), self.athanor);
        let read = self.sanctum.store().read(move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            opus.runs().events(&tx.athanor(&grant), run, prima::Seq(0))
        });
        read.await
            .unwrap()
            .into_iter()
            .map(|event| event.event)
            .collect()
    }

    /// The person answers `card`, as whoever hears of it tells Opus.
    pub async fn settle(&self, card: CardId, allowed: bool) {
        let answer = match allowed {
            true => sanctum::CardAnswer::AsksAgain,
            false => sanctum::CardAnswer::No,
        };
        self.settles_as(card, answer).await;
    }

    /// Nobody answers it.
    pub async fn unanswered(&self, card: CardId) {
        self.settles_as(card, sanctum::CardAnswer::Nobody).await;
    }

    async fn settles_as(&self, card: CardId, answer: sanctum::CardAnswer) {
        let (opus, athanor) = (self.opus.clone(), self.athanor);
        let settled = self.sanctum.store().write(Lane::Normal, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            opus.runs().card_settled(&tx.athanor(&grant), card, answer)
        });
        settled.await.unwrap();
    }

    /// Whether the Gate of this opening would believe a caller that says
    /// it is `run`'s first attempt.
    pub async fn holds(&self, run: RunId) -> bool {
        let athanor = self.athanor;
        let read = self.sanctum.store().read(move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            opus::ports::Fences.holds(&tx.athanor(&grant), run, prima::Generation::FIRST)
        });
        read.await.unwrap()
    }

    /// What Sanctum says to `run`'s first attempt going on for its person,
    /// in a transaction of the writer that begins now.
    pub async fn enters(&self, run: RunId) -> Result<(), Refusal> {
        let (sanctum, me) = (self.sanctum.clone(), self.me);
        let claim = sanctum::Execution::Run {
            run,
            attempt: prima::Generation::FIRST,
        };
        let entered = self.sanctum.store().write(Lane::Normal, move |tx| {
            Ok::<_, Refusal>(sanctum.enter_execution(tx, me, claim, None).map(drop))
        });
        entered.await.unwrap()
    }

    /// Whether the Gate of this opening is told of `entry` in its first
    /// person's athanor.
    pub async fn knows(&self, entry: &str) -> bool {
        use sanctum::EntryFacts;
        let athanor = self.athanor;
        let entry = prima::EntryRef::parse(entry).unwrap();
        let read = self.sanctum.store().read(move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            compendium::ports::Facts.in_use(&tx.athanor(&grant), &entry)
        });
        read.await.unwrap().is_some()
    }

    /// Stores a reagent of this opening's own, `r:local.<name>:1.0.0`, in
    /// its first person's athanor.
    pub async fn holds_also(&self, name: &str) {
        self.holds_reagent(name, json!({})).await;
    }

    /// The same, whose manifest says `declares` beside its name.
    pub async fn holds_reagent(&self, name: &str, declares: serde_json::Value) {
        self.holds_version(name, "1.0.0", declares).await;
    }

    /// The same at the version named.
    pub async fn holds_version(&self, name: &str, number: &str, declares: serde_json::Value) {
        // A component that does nothing, and its WIT says so.
        let nothing = b"\0asm\x0d\0\x01\0";
        self.holds_bytes(name, number, declares, nothing).await;
    }

    /// The same of these bytes, a component that exports nothing.
    pub async fn holds_bytes(
        &self,
        name: &str,
        number: &str,
        declares: serde_json::Value,
        bytes: &[u8],
    ) {
        let shipped = [shipped(name, number, declares, bytes)];
        let filled = compendium::testkit::fill(&self.compendium, self.athanor, &shipped);
        filled.await.unwrap();
    }

    /// `r:local.<name>:1.0.0` is removed, and another is made by its name, from
    /// what `sources` name.
    pub async fn makes_anew(
        &self,
        name: &str,
        declares: serde_json::Value,
        bytes: &[u8],
        sources: &[ScopeId],
    ) {
        let made = shipped(name, "1.0.0", declares, bytes);
        let sources = sources.iter().copied().collect();
        let made = compendium::testkit::made_anew(&self.compendium, self.athanor, made, sources);
        made.await.unwrap();
    }

    /// A turn that had read `sources` made `changes` of the entry's defaults.
    pub async fn changed_from(&self, entry: &str, changes: serde_json::Value, sources: &[ScopeId]) {
        let entry = prima::EntryRef::parse(entry).unwrap();
        let sources = sources.iter().copied().collect();
        let changes = changes.to_string();
        let of = (&self.compendium, self.athanor);
        let changed = compendium::testkit::changed(of.0, of.1, &entry, &changes, sources);
        changed.await.unwrap();
    }

    /// `entry.activate` by the home's first person, who makes `changes` of the
    /// version's defaults.
    pub async fn changes(&self, entry: &str, changes: serde_json::Value) {
        let args = json!({ "entry": entry, "changes": changes });
        let call = RawCall::new(to_raw_value(&args).unwrap().into());
        let gate = self.sanctum.gate();
        let call = gate.admit::<EntryActivate>(&person(self.me), call).await;
        let activated = self.compendium.entries().activate(call.unwrap()).await;
        assert!(matches!(activated.unwrap(), Acted::Done(_)));
    }

    /// `entry.remove` by the home's first person.
    pub async fn removes(&self, entry: &str) {
        let args = json!({ "entry": entry });
        let call = RawCall::new(to_raw_value(&args).unwrap().into());
        let gate = self.sanctum.gate();
        let call = gate.admit::<EntryRemove>(&person(self.me), call).await;
        let removed = self.compendium.entries().remove(call.unwrap()).await;
        assert!(matches!(removed.unwrap(), Acted::Done(_)));
    }

    /// `entry.deactivate` by the home's first person.
    pub async fn switches_off(&self, entry: &str) {
        let args = json!({ "entry": entry });
        let call = RawCall::new(to_raw_value(&args).unwrap().into());
        let gate = self.sanctum.gate();
        let call = gate.admit::<EntryDeactivate>(&person(self.me), call).await;
        let entries = self.compendium.entries();
        let off = entries.deactivate(call.unwrap()).await;
        assert!(matches!(off.unwrap(), Acted::Done(_)));
    }

    /// Stores `r:local.<name>:1.0.0` of this `manifest` in its first person's
    /// athanor: a component that exports what the world `name` of `wit` says,
    /// and does nothing.
    pub async fn holds_component(&self, name: &str, manifest: &str, wit: &str) {
        let root = Folder::new();
        let version = root.join("entries/local/r").join(name).join("1.0.0");
        let host = version.join("wit/deps/cyfr-host");
        std::fs::create_dir_all(&host).unwrap();
        std::fs::write(version.join("cyfr-manifest.json"), manifest).unwrap();
        std::fs::write(version.join("wit/world.wit"), wit).unwrap();
        let ours = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../wit/host.wit");
        std::fs::copy(ours, host.join("host.wit")).unwrap();

        let mut resolve = Resolve::default();
        let (package, _) = resolve.push_dir(version.join("wit")).unwrap();
        let world = resolve.select_world(&[package], Some(name)).unwrap();
        let mangling = ManglingAndAbi::Legacy(LiftLowerAbi::Sync);
        let mut module = dummy_module(&resolve, world, mangling, IndexType::I32);
        embed_component_metadata(&mut module, &resolve, world, StringEncoding::UTF8, false)
            .unwrap();
        let mut encoder = ComponentEncoder::default();
        encoder.module(&module).unwrap().validate(true);
        std::fs::write(version.join("reagent.wasm"), encoder.encode().unwrap()).unwrap();

        let entry = prima::EntryRef::parse(&format!("r:local.{name}:1.0.0")).unwrap();
        let shipped = [Shipped::read(&root, &entry).unwrap()];
        let filled = compendium::testkit::fill(&self.compendium, self.athanor, &shipped);
        filled.await.unwrap();
    }

    /// One round of what Opus does by itself, as its own task does it: the
    /// task looks as it starts, and is ended while it waits to look again.
    pub async fn tends(&self) {
        self.opus.start();
        let (_cancel, upkeep) = self.tasks.take("opus.upkeep").expect("Opus keeps its runs");
        let round = std::time::Duration::from_millis(250);
        assert!(tokio::time::timeout(round, upkeep).await.is_err());
    }

    /// Its person stops the run.
    pub async fn stop(&self, run: RunId) {
        let (athanor, opus) = (self.athanor, self.opus.clone());
        let stopped = self.sanctum.store().write(Lane::Normal, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            opus.runs().end(&tx.athanor(&grant), run)
        });
        stopped.await.unwrap();
    }
}

/// `r:local.<name>` at `number`, of these bytes, whose manifest says
/// `declares` beside its name.
fn shipped(name: &str, number: &str, declares: serde_json::Value, bytes: &[u8]) -> Shipped {
    let root = Folder::new();
    let version = root.join("entries/local/r").join(name).join(number);
    std::fs::create_dir_all(&version).unwrap();
    let mut manifest = json!({ "name": name, "publisher": "local", "version": number });
    let said = declares.as_object().unwrap().clone();
    manifest.as_object_mut().unwrap().extend(said);
    std::fs::write(version.join("cyfr-manifest.json"), manifest.to_string()).unwrap();
    std::fs::write(version.join("reagent.wasm"), bytes).unwrap();
    std::fs::create_dir_all(version.join("wit")).unwrap();
    let wit = "package local:empty;\nworld empty {}\n";
    std::fs::write(version.join("wit/world.wit"), wit).unwrap();
    let entry = prima::EntryRef::parse(&format!("r:local.{name}:{number}")).unwrap();
    Shipped::read(&root, &entry).unwrap()
}

/// What the operator said of egress: these hosts are private ones it
/// listed, and none of the home's own networks is named.
pub fn listed(private: &[&str]) -> EgressPolicy {
    EgressPolicy {
        private_hosts: private.iter().map(|host| (*host).to_owned()).collect(),
        own: Vec::new(),
    }
}

/// An address the one rule calls public, which nothing here dials.
pub fn public() -> IpAddr {
    "93.184.215.14".parse().unwrap()
}

/// `card` as `who` is shown it.
pub async fn raised(sanctum: &Arc<Sanctum>, who: &Caller, card: CardId) -> system::Card {
    let subject = RawSubject(to_raw_value(&json!({})).unwrap().into());
    let grant = sanctum.gate().open::<SystemCards>(who, subject);
    let grant = grant.await.unwrap();
    let cards = SystemHandlers::cards(&**sanctum, grant, None::<Seq>).await;
    let mut cards = cards.unwrap();
    loop {
        let shown = cards.next().await.unwrap().data;
        if shown.card == card {
            return shown;
        }
    }
}

/// `who`, who is Alice, signs `card`.
pub async fn signs(sanctum: &Arc<Sanctum>, who: &Caller, card: CardId) {
    signs_as(sanctum, (who, &alice()), card).await;
}

/// `who`, whose account is this one, signs `card`.
pub async fn signs_as(sanctum: &Arc<Sanctum>, (who, account): (&Caller, &Account), card: CardId) {
    let shown = raised(sanctum, who, card).await;
    let signed = account.passkey_signs(shown.signing.as_deref().unwrap());
    let args = json!({
        "card": card, "revision": shown.revision, "verdict": "sign", "signed": signed,
    });
    answers(sanctum, who, &args).await;
}

/// `who` answers `card` with `verdict`, which asks for no signature.
pub async fn settles(sanctum: &Arc<Sanctum>, who: &Caller, card: CardId, verdict: &str) {
    let shown = raised(sanctum, who, card).await;
    let args = json!({ "card": card, "revision": shown.revision, "verdict": verdict });
    answers(sanctum, who, &args).await;
}

async fn answers(sanctum: &Arc<Sanctum>, who: &Caller, args: &serde_json::Value) {
    let first = sanctum.clone();
    let settled = sanctum.gate().answer::<SystemSettle>(
        who,
        RawCall::new(to_raw_value(args).unwrap().into()),
        move |call| Box::pin(async move { SystemHandlers::settle(&*first, call).await }),
        sanctum::unrepeatable,
    );
    settled.await.map(|it| it.answer).unwrap();
}

/// What `work` comes to, unless it waits more than `waits` times: it is let
/// go of then.
pub async fn stops<T>(work: impl Future<Output = T>, waits: usize) -> Option<T> {
    let mut work = pin!(work);
    let mut left = waits;
    poll_fn(|cx| match work.as_mut().poll(cx) {
        Poll::Ready(done) => Poll::Ready(Some(done)),
        Poll::Pending if left == 0 => Poll::Ready(None),
        Poll::Pending => {
            left -= 1;
            Poll::Pending
        }
    })
    .await
}
