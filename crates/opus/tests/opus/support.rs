// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home with the shipped entries and an Opus on a Locus, and both ends
//! of that Locus as a test plays them: the worker service a run is started
//! on, and the runner that calls the home back.

#![allow(dead_code, reason = "each test file plays the parts it needs")]

use std::collections::VecDeque;
use std::net::IpAddr;
use std::path::Path;
use std::sync::{Arc, Mutex, OnceLock, Weak};

use arca::testkit::opening_in;
use arca::{FileStanding, Lane, LeaseKeeper};
use compendium::testkit::FakeBuilds;
use compendium::{Compendium, Shipped};
use opus::ops::{RunHandlers, RunStart, RunStartAnswer, ToolserverCall, ToolserverCallAnswer};
use opus::testkit::{Hosts, Papers, Tools};
use opus::{EgressPolicy, LocusEndpoint, Opus, RunView};
use prima::digest::Digest;
use prima::json::{self, Members, Value};
use prima::locus::envelope::{self, AUTH_HEADER, Answer};
use prima::locus::host_api::{CallFields, Callback, Frame, Frames, Half};
use prima::locus::worker::{
    Assignment, Attempt, AttemptKeys, Dispatch, DispatchKind, Root, Token, open_attempt_keys,
};
use prima::task::BoxFuture;
use prima::{CardId, Catalog, Ingress, PersonId, Refusal, RunId, ScopeId, Secret, Seq};
use sanctum::ops::{SystemCards, SystemHandlers, SystemSettle};
use sanctum::testing::{
    Account, Directory, FakeCustody, HEARING, LineAnswer, LiveGate, NoQuota, Parts, alice,
    athanor_kept, athanor_of, bob, person,
};
use sanctum::{
    Caller, Custody, Foundation, Handlers, Outcome, RawCall, RawSubject, Sanctum, SignInAnswer,
    Subscribe, Subscription,
};
use serde_json::json;
use serde_json::value::to_raw_value;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpListener;
use tokio::sync::mpsc;

pub const SERVICE: &str = "wrk_test";
pub const BOOT: &str = "boot_test";
const ROOT: [u8; 32] = [7; 32];

pub fn root() -> Root {
    Root::new(Secret::new(ROOT))
}

pub fn now_ms() -> u64 {
    let since = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH);
    since.unwrap().as_millis() as u64
}

/// The release's seed folder.
pub fn seed() -> std::path::PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../seed")
}

/// One HTTP message off `from`: its first line, its headers in lower case
/// and its body, whole or in chunks.
pub async fn message<R: tokio::io::AsyncBufRead + Unpin>(
    from: &mut R,
) -> Option<(String, Vec<(String, String)>, Vec<u8>)> {
    let mut first = String::new();
    if from.read_line(&mut first).await.ok()? == 0 {
        return None;
    }
    let mut headers = Vec::new();
    loop {
        let mut line = String::new();
        from.read_line(&mut line).await.ok()?;
        let Some((name, value)) = line.trim_end().split_once(':') else {
            break;
        };
        headers.push((name.to_ascii_lowercase(), value.trim().to_owned()));
    }
    let header = |name: &str| headers.iter().find(|(given, _)| given == name);
    let mut body = Vec::new();
    if header("transfer-encoding").is_some() {
        loop {
            let mut size = String::new();
            from.read_line(&mut size).await.ok()?;
            let size = usize::from_str_radix(size.trim(), 16).ok()?;
            let mut piece = vec![0; size + 2];
            from.read_exact(&mut piece).await.ok()?;
            if size == 0 {
                break;
            }
            body.extend(&piece[..size]);
        }
    } else if let Some((_, length)) = header("content-length") {
        body = vec![0; length.parse().ok()?];
        from.read_exact(&mut body).await.ok()?;
    }
    Some((first.trim_end().to_owned(), headers, body))
}

/// What a home asked its worker service to start.
pub struct Started {
    pub assignment: Assignment,
    pub token: String,
    pub input: String,
    pub keys: AttemptKeys,
}

/// A worker service as a home meets one: it answers its status and takes
/// each start, verified under the dispatch key as a real one verifies it.
pub struct Worker {
    pub url: String,
    pub started: mpsc::UnboundedReceiver<Started>,
    /// The id of each run it was told to end.
    pub killed: mpsc::UnboundedReceiver<String>,
}

impl Worker {
    pub async fn serve() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let (starts, started) = mpsc::unbounded_channel();
        let (kills, killed) = mpsc::unbounded_channel();
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let mut stream = BufReader::new(stream);
                let Some((first, headers, body)) = message(&mut stream).await else {
                    continue;
                };
                let answer = Self::answer(&first, &headers, &body, &starts, &kills);
                let answer = format!(
                    "HTTP/1.1 200 OK\r\ncontent-length: {}\r\n\r\n{answer}",
                    answer.len()
                );
                let _ = stream.write_all(answer.as_bytes()).await;
            }
        });
        Self {
            url,
            started,
            killed,
        }
    }

    fn answer(
        first: &str,
        headers: &[(String, String)],
        body: &[u8],
        starts: &mpsc::UnboundedSender<Started>,
        kills: &mpsc::UnboundedSender<String>,
    ) -> String {
        let worker = root().worker_key(SERVICE).ok().unwrap();
        let header = &headers
            .iter()
            .find(|(name, _)| name == AUTH_HEADER)
            .unwrap()
            .1;
        let key_of = |service: &str| (service == SERVICE).then(|| worker.dispatch());
        let verified = Dispatch::verify(DispatchKind::Request, header, now_ms(), key_of);
        let (_, named) = verified.expect("a home signs what it asks");
        assert_eq!(named, Digest::of(body));
        let (op, args) = envelope::read_request(body).unwrap();
        assert_eq!(first, format!("POST /worker/v1/{op} HTTP/1.1"));
        let text = |name: &str| args.get(name).unwrap().as_text().unwrap().to_owned();
        match op.as_str() {
            "status" => envelope::write_ok(
                &json::read(
                    format!(
                        r#"{{"attempts":[],"boot":"{BOOT}","memory_bytes":null,"refusal":null,
                    "runners":{{"busy":0,"fresh":1,"idle":0,"tainted":0}},"service":"{SERVICE}"}}"#
                    )
                    .as_bytes(),
                )
                .unwrap(),
            ),
            "start" => {
                let token = text("assignment");
                let assignment = Assignment::read(&Token::from_wire(token.clone())).unwrap();
                let sealed = text("sealed_keys");
                let (attempt, keys) = open_attempt_keys(&worker.dispatch_seal(), &sealed)
                    .expect("the keys are sealed for this service");
                assert_eq!(attempt, assignment.attempt);
                let input = text("input");
                assert_eq!(assignment.input_digest, Digest::of(input.as_bytes()));
                let started = Started {
                    assignment,
                    token,
                    input,
                    keys,
                };
                starts.send(started).ok();
                envelope::write_ok(&Value::Bool(true))
            }
            "kill" => {
                kills.send(text("execution_id")).ok();
                envelope::write_ok(&Value::Bool(true))
            }
            _ => envelope::write_ok(&Value::Bool(true)),
        }
    }
}

/// A run's fence as the Gate asks for it, as a home wires it.
struct RunFences;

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
            sanctum::Execution::Turn { .. } => Ok(false),
        }
    }
}

/// What a test's tool server does of the next call.
pub enum Served {
    /// Answers this, having read these scopes.
    Returns(&'static str, Vec<ScopeId>),
    Refuses(Refusal),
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
                            Served::Refuses(why) => Err(why),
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
    let people = sanctum.people();
    let asked = people.challenge(ORIGIN).await.unwrap();
    let answer = SignInAnswer {
        signed: account.passkey_signs(&asked.request),
        origin: ORIGIN.to_owned(),
        ingress: Ingress::Loopback,
    };
    let session = people.sign_in(answer).await.unwrap();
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
    /// The files its people have, which its runs reach.
    pub papers: Papers,
    /// Opus as a home opens it, whose runs reach the files it keeps itself.
    bare: Opus,
    /// The servers whose tools its runs call.
    pub servers: Servers,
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
    /// One on the Locus whose worker service is at `worker` and whose
    /// runners call back at `host_api`. Guarded calls are answered as
    /// `lines` say, hosts are where `hosts` say, and `egress` is what the
    /// operator said of them.
    pub async fn open(
        worker: &str,
        host_api: &str,
        lines: Vec<LineAnswer>,
        hosts: Hosts,
        egress: EgressPolicy,
        custody: FakeCustody,
    ) -> Self {
        let places = (worker, host_api, hosts, egress);
        let teller = custody.custody();
        Self::of(Gate::Says(lines), places, custody, teller).await.0
    }

    /// The same home with the Gate a home has, which decides by its own
    /// rows: its one person is an account that signed in, and the caller
    /// their browser is.
    pub async fn open_live(
        worker: &str,
        host_api: &str,
        hosts: Hosts,
        egress: EgressPolicy,
    ) -> (Self, sanctum::Caller) {
        let custody = FakeCustody::default();
        let teller = custody.unkept();
        Self::open_with(worker, host_api, hosts, egress, custody, teller).await
    }

    /// The same, with the teller that `teller` asks.
    pub async fn open_with(
        worker: &str,
        host_api: &str,
        hosts: Hosts,
        egress: EgressPolicy,
        custody: FakeCustody,
        teller: Custody,
    ) -> (Self, sanctum::Caller) {
        let places = (worker, host_api, hosts, egress);
        let (home, browser) = Self::of(Gate::Live, places, custody, teller).await;
        (home, browser.expect("its person signed in"))
    }

    /// The home in `folder`, made there if there is none.
    pub async fn within(
        folder: &Path,
        worker: &str,
        hosts: Hosts,
        custody: FakeCustody,
    ) -> (Self, sanctum::Caller) {
        let places = (worker, "http://127.0.0.1:1", hosts, listed(&[]));
        let teller = custody.unkept();
        let (home, browser) = Self::of(Gate::Within(folder), places, custody, teller).await;
        (home, browser.expect("its person signed in"))
    }

    /// Lets the home go, for whoever opens it next.
    pub async fn closes(self) {
        let lease = self.lease.expect("the home is in a folder");
        lease.release().await.unwrap();
    }

    async fn of(
        gate: Gate<'_>,
        (worker, host_api, hosts, egress): (&str, &str, Hosts, EgressPolicy),
        custody: FakeCustody,
        teller: Custody,
    ) -> (Self, Option<sanctum::Caller>) {
        let clock = arca::testkit::clock();
        let tasks = Arc::new(sanctum::testing::Inline::default());
        let servers = Servers::default();
        let parts = Parts {
            clock: clock.clone(),
            tasks: tasks.clone(),
            catalog: opus::ops::declare(sanctum::ops::declare(Catalog::default())),
            custody: teller,
            handlers: Arc::new(servers.clone()),
            entries: Arc::new(compendium::ports::Facts),
            fences: Arc::new(RunFences),
            directory: Arc::new(Directory::holding(&[&alice(), &bob()])),
            // Opus owes the records of the work that ended.
            own: HEARING,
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
        let compendium = Arc::new(Compendium::new(sanctum.clone(), builds, quota, Vec::new()));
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
            worker: worker.to_owned(),
            service: SERVICE.to_owned(),
            host_api: host_api.to_owned(),
            root: root(),
            builds: None,
            egress,
            backends: None,
        };
        let opus = hosts
            .clone()
            .opus(sanctum.clone(), compendium.clone(), endpoint);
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
            papers,
            bare,
            servers,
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
        let RunStartAnswer::Started { run } = serde_json::from_str(answered.await?.get()).unwrap();
        Ok(run)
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
        let (opus, athanor) = (self.opus.clone(), self.athanor);
        let settled = self.sanctum.store().write(Lane::Normal, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            opus.runs().card_settled(&tx.athanor(&grant), card, allowed)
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
            compendium::ports::Facts.manifest(&tx.athanor(&grant), &entry)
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
        let made = MADE.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let root = format!("cyfr-opus-{}-{made}-{name}", std::process::id());
        let root = std::env::temp_dir().join(root);
        let version = root.join("entries/local/r").join(name).join(number);
        std::fs::create_dir_all(&version).unwrap();
        let mut manifest = json!({ "name": name, "publisher": "local", "version": number });
        let said = declares.as_object().unwrap().clone();
        manifest.as_object_mut().unwrap().extend(said);
        std::fs::write(version.join("cyfr-manifest.json"), manifest.to_string()).unwrap();
        // It is a component that does nothing, and its WIT says so.
        std::fs::write(version.join("reagent.wasm"), b"\0asm\x0d\0\x01\0").unwrap();
        std::fs::create_dir_all(version.join("wit")).unwrap();
        let wit = "package local:empty;\nworld empty {}\n";
        std::fs::write(version.join("wit/world.wit"), wit).unwrap();
        let entry = prima::EntryRef::parse(&format!("r:local.{name}:{number}")).unwrap();
        let shipped = [Shipped::read(&root, &entry).unwrap()];
        std::fs::remove_dir_all(&root).unwrap();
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

/// What a call was answered.
#[derive(PartialEq)]
pub enum Reply {
    /// Nothing at all: the connection ended without an answer.
    Nothing,
    /// Refused before its body was opened, in the clear.
    Plain(u16, String),
    Ok(Value),
    Refused(String, Members),
    Frames(Vec<Frame>),
}

/// Which answer it is, with a refusal's name and never a body: a failed
/// assertion prints nothing a response held.
impl std::fmt::Debug for Reply {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Nothing => f.write_str("nothing"),
            Self::Plain(status, _) => write!(f, "a refusal in the clear at status {status}"),
            Self::Ok(_) => f.write_str("ok"),
            Self::Refused(error, _) => write!(f, "refused {error}"),
            Self::Frames(frames) => write!(f, "{} frames", frames.len()),
        }
    }
}

impl Reply {
    /// Which answer it is, and nothing of what it carries.
    pub fn kind(&self) -> &'static str {
        match self {
            Self::Nothing => "nothing",
            Self::Plain(..) => "a refusal in the clear",
            Self::Ok(_) => "ok",
            Self::Refused(..) => "a refusal",
            Self::Frames(_) => "frames",
        }
    }

    pub fn ok(self) -> Value {
        match self {
            Self::Ok(value) => value,
            other => panic!("answered {}", other.kind()),
        }
    }

    /// The name of the refusal, and what it carries beside it as JSON.
    pub fn refused(self) -> (String, String) {
        match self {
            Self::Refused(error, fields) => (error, json::write(&Value::Object(fields))),
            other => panic!("answered {}", other.kind()),
        }
    }
}

/// The JSON `text` spells.
pub fn value(text: &str) -> Value {
    json::read(text.as_bytes()).unwrap()
}

/// A runner as a home meets one: it holds its attempt's keys, and signs
/// and seals each call as the shipped runner does.
pub struct Runner {
    pub attempt: Attempt,
    pub boot: String,
    pub runner: String,
    pub member: String,
    pub keys: AttemptKeys,
    /// The home it calls, each call on a connection of its own.
    opus: Arc<Opus>,
    /// Which of a test's runners it is: no two present one nonce.
    id: u64,
    calls: u64,
}

/// A connection `opus` serves, as the island's network would bring it.
pub fn connection(opus: &Arc<Opus>) -> BufReader<tokio::io::DuplexStream> {
    let (here, there) = tokio::io::duplex(1 << 20);
    let serving = opus.clone();
    tokio::spawn(async move { serving.serve_host(there).await });
    BufReader::new(here)
}

static MADE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

impl Runner {
    /// The runner `started` is given to, on a connection `opus` serves.
    pub fn of(opus: &Arc<Opus>, started: &Started, runner: &str) -> Self {
        let keys = root()
            .attempt_keys(&started.assignment.attempt)
            .ok()
            .unwrap();
        assert!(keys.call.eq_ct(&started.keys.call) && keys.seal.eq_ct(&started.keys.seal));
        Self {
            attempt: started.assignment.attempt.clone(),
            boot: started.assignment.boot.clone(),
            runner: runner.to_owned(),
            member: started.assignment.member.clone(),
            keys,
            opus: opus.clone(),
            id: MADE.fetch_add(1, std::sync::atomic::Ordering::Relaxed),
            calls: 0,
        }
    }

    /// The runner of the child that `answer`, to an `admit_child` of this
    /// one's, hands over: its attempt's keys open under this one's alone.
    pub fn child(&self, answer: &Value) -> (Assignment, Self) {
        let text = |name: &str| answer.get(name).unwrap().as_text().unwrap().to_owned();
        let assignment = Assignment::read(&Token::from_wire(text("assignment"))).unwrap();
        let sealed = text("attempt_keys");
        let (attempt, keys) = open_attempt_keys(&self.keys.seal, &sealed)
            .expect("the keys are sealed for the attempt that asked");
        assert_eq!(attempt, assignment.attempt);
        let input = text("input");
        assert_eq!(assignment.input_digest, Digest::of(input.as_bytes()));
        let child = Self {
            attempt,
            boot: assignment.boot.clone(),
            runner: self.runner.clone(),
            member: assignment.member.clone(),
            keys,
            opus: self.opus.clone(),
            id: MADE.fetch_add(1, std::sync::atomic::Ordering::Relaxed),
            calls: 0,
        };
        (assignment, child)
    }

    pub fn fields(&mut self) -> CallFields {
        self.calls += 1;
        CallFields {
            attempt: self.attempt.clone(),
            boot: self.boot.clone(),
            runner: self.runner.clone(),
            member: self.member.clone(),
            ts: now_ms(),
            nonce: format!("n_{}_{}", self.id, self.calls),
        }
    }

    /// Posts `callback` with `args`, a JSON object, and reads its answer.
    pub async fn call(&mut self, callback: Callback, args: &str) -> Reply {
        let fields = self.fields();
        self.call_as(callback, args, fields, |_| {}).await
    }

    /// The same under `fields`, with `spoil` at the sealed body once its
    /// header is signed.
    pub async fn call_as(
        &mut self,
        callback: Callback,
        args: &str,
        fields: CallFields,
        spoil: impl FnOnce(&mut String),
    ) -> Reply {
        let args = value(args);
        let body = envelope::write_request(callback.name(), args.as_object().unwrap());
        let mut iv = [0; 12];
        getrandom::fill(&mut iv).unwrap();
        let seal = &self.keys.seal;
        let mut sealed = fields
            .seal(seal, Half::Body, body.as_bytes(), &iv)
            .ok()
            .unwrap();
        let header = fields
            .sign(&self.keys.call, sealed.as_bytes())
            .ok()
            .unwrap();
        spoil(&mut sealed);
        let request = format!(
            "POST {} HTTP/1.1\r\n{AUTH_HEADER}: {header}\r\ncontent-length: {}\r\n\r\n{sealed}",
            callback.route(),
            sealed.len()
        );
        let mut stream = connection(&self.opus);
        let posted = stream.get_mut().write_all(request.as_bytes());
        posted.await.unwrap();
        let Some((first, headers, body)) = message(&mut stream).await else {
            return Reply::Nothing;
        };
        // The home ends the connection with its one answer.
        assert!(message(&mut stream).await.is_none());
        let status: u16 = first.split(' ').nth(1).unwrap().parse().unwrap();
        let framed = headers.iter().any(|(name, value)| {
            name == "content-type" && value == prima::locus::host_api::FRAMES_CONTENT_TYPE
        });
        if framed {
            let call_id = args.get("call_id").and_then(Value::as_text).unwrap();
            let mut frames = Frames::new(&self.keys.seal, call_id);
            let (mut read, mut rest) = (Vec::new(), body.as_slice());
            while let Some((length, after)) = rest.split_first_chunk::<4>() {
                let (frame, after) = after.split_at(u32::from_be_bytes(*length) as usize);
                read.push(frames.read(frame).unwrap());
                rest = after;
            }
            assert!(frames.done() && rest.is_empty());
            return Reply::Frames(read);
        }
        let text = String::from_utf8(body).unwrap();
        let Ok(plain) = fields.open(&self.keys.seal, Half::Answer, &text) else {
            return Reply::Plain(status, text);
        };
        assert_eq!(status, 200);
        match envelope::read_answer(&plain) {
            Answer::Ok(value) => Reply::Ok(value),
            Answer::Refused { error, fields } => Reply::Refused(error, fields),
            Answer::Lost => panic!("an answer of no wire"),
        }
    }

    /// Claims the attempt with the assignment it was started with.
    pub async fn attach(&mut self, started: &Started) -> Reply {
        let args = format!(r#"{{"assignment":"{}"}}"#, started.token);
        self.call(Callback::Attach, &args).await
    }
}

/// A report of a worker service, signed as one signs it, posted to `opus`.
pub async fn report(opus: &Arc<Opus>, callback: Callback, args: &str) -> (u16, String) {
    let (header, body) = signed_report(callback, args);
    posts_report(opus, callback, &header, &body).await
}

/// The header and the body of a report.
pub fn signed_report(callback: Callback, args: &str) -> (String, String) {
    let body = envelope::write_request(callback.name(), value(args).as_object().unwrap());
    let dispatch = Dispatch {
        service: SERVICE.to_owned(),
        boot: BOOT.to_owned(),
        ts: now_ms(),
        nonce: format!(
            "n_report_{}",
            MADE.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
        ),
    };
    let key = root().worker_key(SERVICE).ok().unwrap().dispatch();
    let header = dispatch
        .sign(DispatchKind::Report, &key, body.as_bytes())
        .ok()
        .unwrap();
    (header, body)
}

/// Posts a signed report where `callback` is answered.
pub async fn posts_report(
    opus: &Arc<Opus>,
    callback: Callback,
    header: &str,
    body: &str,
) -> (u16, String) {
    let request = format!(
        "POST {} HTTP/1.1\r\n{AUTH_HEADER}: {header}\r\ncontent-length: {}\r\n\r\n{body}",
        callback.route(),
        body.len()
    );
    let mut stream = connection(opus);
    stream
        .get_mut()
        .write_all(request.as_bytes())
        .await
        .unwrap();
    let (first, _, body) = message(&mut stream).await.unwrap();
    let status = first.split(' ').nth(1).unwrap().parse().unwrap();
    (status, String::from_utf8(body).unwrap())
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

/// `who`, who is Alice, signs `card`.
pub async fn signs(sanctum: &Arc<Sanctum>, who: &Caller, card: CardId) {
    let subject = RawSubject(to_raw_value(&json!({})).unwrap().into());
    let gate = sanctum.gate();
    let grant = gate.open::<SystemCards>(who, subject).await.unwrap();
    let cards = SystemHandlers::cards(&**sanctum, grant, None::<Seq>).await;
    let mut cards = cards.unwrap();
    let shown = loop {
        let shown = cards.next().await.unwrap().data;
        if shown.card == card {
            break shown;
        }
    };
    let signed = alice().passkey_signs(shown.signing.as_deref().unwrap());
    let args = json!({
        "card": card, "revision": shown.revision, "verdict": "sign", "signed": signed,
    });
    let first = sanctum.clone();
    let settled = gate.answer::<SystemSettle>(
        who,
        RawCall::new(to_raw_value(&args).unwrap().into()),
        move |call| Box::pin(async move { SystemHandlers::settle(&*first, call).await }),
        sanctum::unrepeatable,
    );
    settled.await.map(|it| it.answer).unwrap();
}
