// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home's own Gate, deciding by its own rows: who signed in, what they
//! confirmed, which cards they answered and the chat they paired.

#![expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]

use std::collections::{BTreeMap, BTreeSet};
use std::future::Future;
use std::path::{Path, PathBuf};
use std::pin::{Pin, pin};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock, Weak};
use std::task::{Context, Poll, Waker};

use arca::testkit::{Clock, opening_in};
use arca::{AthanorRead, Delivery, DomainSpec, Head, Lane, ScopedRead};
use prima::chat::Platform;
use prima::confirm::Detail;
use prima::dest::{Destination, HostPattern, Method, Scheme};
use prima::digest::Digest;
use prima::op::{
    Bounded, CallerClass, CameTo, Door, Effect, OutOfBounds, Reduces, Replay, Resource, ScopeClass,
};
use prima::placement::Placement;
use prima::secret::Secret;
use prima::task::{BoxFuture, Token};
use prima::teller::{Answer, Envelope, IntakeKey, Job, RequestHead, SendLimits, VERSION};
use prima::{
    Actor, CardId, Catalog, Class, EntryId, EntryRef, GateRejection, Generation, Ingress, OpDecl,
    OpName, Operation, PersonId, Plane, Refusal, RunId, ScopeId, ScopeSet, SharedThreadId, Stage,
    StandingId, Stream, ThreadRef, TurnId,
};
use sanctum::cards::{
    Also, Chain, Checked, Code, Defined, Defining, Definition, Fact, FactKind, Line, LineKind,
    Link, To, ToolVersion, credential_sent, credential_shown, one_of_several,
};
use sanctum::ops::system::{Card, CardKind, CardState, Verdict};
use sanctum::ops::{
    ChannelHandlers, ChannelList, ChannelPair, SystemCards, SystemHandlers, SystemSettle,
    VaultHandlers, VaultIntake, VaultPut,
};
use sanctum::testing::{
    self, Account, AllowGate, Directory, FakeCustody, LiveGate, Parts, Rights, alice, bob,
};
use sanctum::{
    Admitted, Attach, BegunBy, Caller, Credentials, Definitions, Dispatch, EntryFacts, Event,
    Execution, ExecutionFences, Foundation, Freshness, Gate, Handlers, OfTheCrew, Outcome, Paired,
    Place, RawCall, RawSubject, Repeat, RunClaim, Sanctum, Session, SessionToken, SignInAnswer,
    Source, Subscribe, Subscription, ToolFacts, ToolProxy, TurnClaim, Writer, Written,
};
use serde_json::{Value, json};
use tokio::sync::watch;
use tokio::task::JoinHandle;

#[path = "home/accounts.rs"]
mod accounts;
#[path = "home/authority.rs"]
mod authority;
#[path = "home/cards.rs"]
mod cards;
#[path = "home/channels.rs"]
mod channels;
#[path = "home/conformance.rs"]
mod conformance;
#[path = "home/consumers.rs"]
mod consumers;
#[path = "home/door.rs"]
mod door;
#[path = "home/flow.rs"]
mod flow;
#[path = "home/grants_of.rs"]
mod grants_of;
#[path = "home/heard.rs"]
mod heard;
#[path = "home/kept.rs"]
mod kept;
#[path = "home/letting.rs"]
mod letting;
#[path = "home/names.rs"]
mod names;
#[path = "home/older.rs"]
mod older;
#[path = "home/orders.rs"]
mod orders;
#[path = "home/places.rs"]
mod places;
#[path = "home/rates.rs"]
mod rates;
#[path = "home/reached.rs"]
mod reached;
#[path = "home/removal.rs"]
mod removal;
#[path = "home/restore.rs"]
mod restore;
#[path = "home/sessions.rs"]
mod sessions;
#[path = "home/setup.rs"]
mod setup;
#[path = "home/shares.rs"]
mod shares;
#[path = "home/standings.rs"]
mod standings;
#[path = "home/tally.rs"]
mod tally;
#[path = "home/threads.rs"]
mod threads;
#[path = "home/turn_cards.rs"]
mod turn_cards;
#[path = "home/vault.rs"]
mod vault;
#[path = "home/witness.rs"]
mod witness;

/// Where the test's home is reached.
const ORIGIN: &str = "https://home.example";
const KEY: &str = "ent_01a09fee-045b-770b-b745-a62792bb8798";
const BOT: &str = "ent_01a09fee-045b-770b-b745-a62792bb8799";
const WEATHER: &str = "r:local.weather-lookup:0.5.0";
const REAGENT: &str = "r:local.http:2.0.4";
/// The same, whichever version of it.
const TOOL: &str = "r:local.http";
/// What a card says beside what is always allowed to it.
/// It answers what waits already too, which its card says.
const VERSIONS: &str = "Every version of r:local.http you use from the same maker, and cards already waiting for the same";
/// What is allowed for good to one of a crew is allowed to all of them.
const CREW: &str = "Your Aqua and everyone in your crew";
const CREW_TOO: &str =
    "Your Aqua and everyone in your crew, and cards already waiting for the same";
/// What a test's teller seals a secret into.
const SEALED: &str = "sealed-by-the-teller";

const MINUTE_MS: u64 = 60_000;

/// Something anyone may ask for, from any plane.
struct Probe;
/// A run of a reagent, by the name and on the planes Opus declares it.
struct Start;
/// Something its person signs for that only takes authority away, as
/// removing a device is.
struct Remove;
/// Something that is done and not recorded, as typing into a program is.
struct Typing;

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct ProbeArgs {
    #[serde(default)]
    #[allow(dead_code, reason = "it only makes one call another")]
    said: String,
}

impl Bounded for ProbeArgs {
    fn check(&self) -> Result<(), OutOfBounds> {
        Ok(())
    }
}

const fn declared(
    name: OpName,
    effect: Effect,
    planes: &'static [Plane],
    resource: Option<Resource>,
) -> OpDecl {
    OpDecl {
        name,
        owner: "test",
        effect,
        planes,
        turn_card: None,
        caller: CallerClass::Any,
        scope: ScopeClass::Athanor,
        kernel_only: false,
        door: Door::Sync,
        fresh: None,
        replay: Replay::Keyed,
        reduces_authority: Reduces::No,
        gives_room: false,
        recorded: true,
        resource,
        labels: &[],
        worded: &[],
        as_written: &[],
        whether: &[],
        summary: "",
        args_schema: None,
        title: "Act",
        sentence: None,
    }
}

impl Operation for Probe {
    const NAME: OpName = OpName::declared("test.probe");
    const DECL: &'static OpDecl = &declared(
        Self::NAME,
        Effect::Write,
        &[Plane::External, Plane::Run, Plane::Turn],
        None,
    );
    type Args = ProbeArgs;
    type Answer = ();

    fn thread(_args: &ProbeArgs) -> Option<ThreadRef> {
        None
    }

    fn comes_to((): &()) -> Option<CameTo> {
        Some(CameTo::Done)
    }
}

impl Operation for Remove {
    const NAME: OpName = OpName::declared("test.remove");
    const DECL: &'static OpDecl = &{
        let mut decl = declared(Self::NAME, Effect::Write, &[Plane::External], None);
        decl.fresh = Some(prima::op::Fresh::PairingRevocation);
        decl.reduces_authority = Reduces::Yes;
        decl
    };
    type Args = ProbeArgs;
    type Answer = ();

    fn thread(_args: &ProbeArgs) -> Option<ThreadRef> {
        None
    }
}

impl Operation for Start {
    const NAME: OpName = OpName::declared("run.start");
    const DECL: &'static OpDecl = &declared(
        Self::NAME,
        Effect::Execute,
        &[Plane::External, Plane::Turn],
        None,
    );
    type Args = ProbeArgs;
    type Answer = ();

    fn thread(_args: &ProbeArgs) -> Option<ThreadRef> {
        None
    }
}

impl Operation for Typing {
    const NAME: OpName = OpName::declared("test.typing");
    const DECL: &'static OpDecl = &{
        let mut decl = declared(Self::NAME, Effect::Execute, &[Plane::External], None);
        decl.replay = Replay::Never;
        decl.recorded = false;
        decl
    };
    type Args = ProbeArgs;
    type Answer = ();

    fn thread(_args: &ProbeArgs) -> Option<ThreadRef> {
        None
    }
}

/// Makes one call of `O`, which does nothing once it is let through.
async fn done<O: Operation<Answer = ()>>(gate: &Gate, caller: &Caller, raw: RawCall) -> Outcome {
    let first = |_| -> BoxFuture<'static, Result<(), Refusal>> { Box::pin(async { Ok(()) }) };
    gate.answer::<O>(caller, raw, first, sanctum::unrepeatable)
        .await
}

/// What answers the calls that name their operation, as `cyfrd` binds each
/// to its owner.
#[derive(Default)]
struct ByName(OnceLock<Weak<Sanctum>>);

impl Handlers for ByName {
    fn call(&self, call: Dispatch) -> BoxFuture<'_, Outcome> {
        Box::pin(async move {
            let sanctum = self.0.get().and_then(Weak::upgrade).unwrap();
            let Dispatch { caller, name, raw } = call;
            if name == Start::NAME {
                done::<Start>(sanctum.gate(), &caller, raw).await
            } else if name == Probe::NAME {
                done::<Probe>(sanctum.gate(), &caller, raw).await
            } else {
                panic!("no test asks for {name} by its name")
            }
        })
    }

    fn subscribe(&self, subscribe: Subscribe) -> BoxFuture<'_, Result<Subscription, Refusal>> {
        panic!("no test asks for {} by its name", subscribe.name)
    }
}

/// The two reagents of the test's home.
struct Reagents;

fn manifest() -> Digest {
    Digest::of(b"a reagent's manifest")
}

impl EntryFacts for Reagents {
    fn in_use(
        &self,
        _rows: &AthanorRead<'_, '_>,
        entry: &EntryRef,
    ) -> Result<Option<Code>, Refusal> {
        let held = [WEATHER, REAGENT].map(|held| EntryRef::parse(held).unwrap());
        let held = held
            .iter()
            .any(|held| held == entry || held.unversioned() == *entry);
        Ok(held.then(|| Code::whole(manifest())))
    }

    fn makers(
        &self,
        _rows: &AthanorRead<'_, '_>,
        entry: &EntryRef,
    ) -> Result<Vec<(Digest, String)>, Refusal> {
        // Versions of this one from two makers were chosen.
        let is_of_two = entry.to_string() == "r:local.twice";
        let makers = ["one", "another"].into_iter().filter(|_| is_of_two);
        let maker = |it: &str| (Digest::of(it.as_bytes()), format!("{it} maker"));
        Ok(makers.map(maker).collect())
    }
}

/// The tools the servers of a test's home declare, each by its server and
/// its name, and the digest of what was declared of it.
#[derive(Clone, Default)]
struct Served(Arc<Mutex<BTreeMap<(String, String), Digest>>>);

impl Served {
    /// `server` declares `tool` as `said`, in the place of what it said.
    fn declares(&self, server: &str, tool: &str, said: &str) {
        let (named, digest) = ((server.to_owned(), tool.to_owned()), said.as_bytes());
        self.0.lock().unwrap().insert(named, Digest::of(digest));
    }
}

impl ToolProxy for Served {
    fn tool(
        &self,
        _rows: &AthanorRead<'_, '_>,
        server: &str,
        tool: &str,
    ) -> Result<Option<ToolFacts>, Refusal> {
        let named = (server.to_owned(), tool.to_owned());
        let declared = self.0.lock().unwrap().get(&named).copied();
        Ok(declared.map(|digest| ToolFacts {
            digest,
            input_schema: "{}".to_owned(),
        }))
    }
}

/// The attempts and the steps a test holds open, whoever's rows they are
/// asked of.
#[derive(Clone, Default)]
struct Open {
    runs: Arc<Mutex<BTreeSet<(RunId, u64)>>>,
    turns: Arc<Mutex<BTreeSet<(TurnId, u64)>>>,
    /// Where each turn of a test that says so may act.
    places: Arc<Mutex<BTreeMap<TurnId, Place>>>,
    /// What began whatever asks from here on, where a test says.
    begun_by: Arc<Mutex<Option<BegunBy>>>,
    /// Who of their crew makes each turn that asks from here on, where a test says.
    of_the_crew: Arc<Mutex<Option<OfTheCrew>>>,
    /// Each program that a test has its person sign for, by what it is known as.
    signed: Arc<Mutex<BTreeMap<(bool, String), Definition>>>,
    /// What each schedule, webhook and feed that a test names is called.
    called: Arc<Mutex<BTreeMap<StandingId, String>>>,
}

impl ExecutionFences for Open {
    fn holds(&self, _rows: &AthanorRead<'_, '_>, execution: Execution) -> Result<bool, Refusal> {
        Ok(match execution {
            Execution::Run { run, attempt } => {
                self.runs.lock().unwrap().contains(&(run, attempt.get()))
            }
            Execution::Turn { turn, fence } => {
                self.turns.lock().unwrap().contains(&(turn, fence.get()))
            }
        })
    }

    fn place(
        &self,
        rows: &AthanorRead<'_, '_>,
        execution: Execution,
    ) -> Result<Option<Place>, Refusal> {
        let place = match execution {
            Execution::Run { .. } => None,
            Execution::Turn { turn, .. } => self.places.lock().unwrap().get(&turn).copied(),
        };
        Ok(place.filter(|_| self.holds(rows, execution) == Ok(true)))
    }

    fn begun_by(
        &self,
        _rows: &AthanorRead<'_, '_>,
        _execution: Execution,
    ) -> Result<Option<BegunBy>, Refusal> {
        Ok(*self.begun_by.lock().unwrap())
    }

    fn of_the_crew(
        &self,
        _rows: &AthanorRead<'_, '_>,
        execution: Execution,
    ) -> Result<Option<OfTheCrew>, Refusal> {
        let who = self.of_the_crew.lock().unwrap().clone();
        Ok(who.filter(|_| matches!(execution, Execution::Turn { .. })))
    }
}

/// What the owner of a program says on its card of what it is given, in Sanctum's
/// own words for that.
fn of_a_program(args: &Value, named: &dyn Fn(EntryId) -> String) -> Vec<Also> {
    let called = |of: &Value| named(EntryId::parse(of["entry"].as_str().unwrap()).unwrap());
    let listed = |name: &'static str, label: &'static str, said: &dyn Fn(&Value) -> String| {
        let items = args[name].as_array().into_iter().flatten().map(said);
        let value = Detail::List(items.collect());
        Also { name, label, value }
    };
    let variable = |it: &Value| {
        let (name, shown) = (it["name"].as_str().unwrap(), &it["is"]["credential"]);
        let says = credential_shown(&called(shown), shown["field"].as_str());
        one_of_several(name, &says)
    };
    let key = |it: &Value| {
        let says = credential_sent(&called(it), it["url"].as_str().unwrap());
        one_of_several(it["provider"].as_str().unwrap(), &says)
    };
    let lists = [
        listed("environment", "Environment variables", &variable),
        listed("keys", "Provider keys", &key),
    ];
    let is_any = |also: &Also| matches!(&also.value, Detail::List(items) if !items.is_empty());
    lists.into_iter().filter(is_any).collect()
}

/// The same of a tool server.
fn of_a_server(args: &Value, named: &dyn Fn(EntryId) -> String) -> Vec<Also> {
    let says = |name, label, value: String| Also {
        name,
        label,
        value: Detail::Text(value),
    };
    let at = &args["at"]["url"];
    let url = at["url"]
        .as_str()
        .map(|url| says("at", "Address", url.to_owned()));
    let entry = at["attached"]["entry"].as_str();
    let entry = entry.map(|it| named(EntryId::parse(it).unwrap()));
    let entry = entry.map(|it| says("at_entry", "Credential", it));
    url.into_iter().chain(entry).collect()
}

impl Definitions for Open {
    fn shows(
        &self,
        _rows: &AthanorRead<'_, '_>,
        operation: &OpName,
        args: &str,
        credentials: &Credentials<'_>,
    ) -> Result<Defining, Refusal> {
        let args: Value = serde_json::from_str(args).unwrap();
        let first = match operation.as_str() {
            "program.create" => of_a_program(&args, credentials.named),
            "toolserver.create" => of_a_server(&args, credentials.named),
            _ => Vec::new(),
        };
        Ok(Defining {
            first,
            ..Defining::default()
        })
    }

    fn signed(
        &self,
        _rows: &AthanorRead<'_, '_>,
        named: Defined<'_>,
    ) -> Result<Option<Definition>, Refusal> {
        let named = match named {
            Defined::ToolServer(name) => (false, name.to_owned()),
            Defined::Program(server) => (true, server.to_owned()),
        };
        Ok(self.signed.lock().unwrap().get(&named).cloned())
    }

    fn called(
        &self,
        _rows: &AthanorRead<'_, '_>,
        standing: StandingId,
    ) -> Result<Option<String>, Refusal> {
        Ok(self.called.lock().unwrap().get(&standing).cloned())
    }
}

struct Home {
    sanctum: Arc<Sanctum>,
    clock: Clock,
    directory: Arc<Directory>,
    teller: FakeCustody,
    open: Open,
    served: Served,
    /// Rises with each record the end of a card's waiting owes.
    owed: watch::Receiver<u64>,
    /// The folder of a home that is kept in a file, and what holds the
    /// home open there.
    file: Option<(Folder, arca::LeaseKeeper)>,
}

/// A folder of a test's own, gone when the test is. The home that opens
/// in it makes it, shut to everyone else.
struct Folder(PathBuf);

impl Folder {
    fn new() -> Self {
        static MADE: AtomicUsize = AtomicUsize::new(0);
        let nth = MADE.fetch_add(1, Ordering::Relaxed);
        let name = format!("sanctum-{}-{nth}", std::process::id());
        Self(Path::new(env!("CARGO_TARGET_TMPDIR")).join(name))
    }
}

impl Drop for Folder {
    fn drop(&mut self) {
        // A test that failed is already on its way out.
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// A home whose rows are in memory. Each of its transactions runs to its
/// end as it is first polled.
fn home() -> Home {
    home_of(None)
}

/// A home in a file, as `cyfrd` opens one: its writer is a thread of its
/// own, and what it keeps can be read off the disk.
fn home_in_a_file() -> Home {
    home_of(Some(Folder::new()))
}

fn home_of(folder: Option<Folder>) -> Home {
    home_with(folder, Directory::holding(&[&alice(), &bob()]), &[])
}

/// The same, reading its accounts from `directory` and with the tables of
/// `domains` beside Sanctum's own.
fn home_with(folder: Option<Folder>, directory: Directory, domains: &[DomainSpec]) -> Home {
    home_of_parts(folder, directory, |parts| parts.with_domains(domains))
}

/// The same with bridges that send a chat's tokens where `chats` says.
fn home_that_carries(chats: sanctum::Chats) -> Home {
    let directory = Directory::holding(&[&alice(), &bob()]);
    home_of_parts(None, directory, |parts| Parts { chats, ..parts })
}

fn home_of_parts(
    folder: Option<Folder>,
    directory: Directory,
    more: impl FnOnce(Parts) -> Parts,
) -> Home {
    let (clock, open) = (arca::testkit::clock(), Open::default());
    let served = Served::default();
    let directory = Arc::new(directory);
    let (teller, by_name) = (FakeCustody::default(), Arc::new(ByName::default()));
    let catalog = sanctum::ops::declare(Catalog::default());
    let parts = Parts {
        clock: clock.clone(),
        catalog: catalog
            .with::<Probe>()
            .with::<Typing>()
            .with::<Start>()
            .with::<Remove>()
            .with::<places::Draw>()
            .with::<turn_cards::Fetch>()
            .with::<turn_cards::Discard>()
            .with::<turn_cards::Activate>()
            .with::<turn_cards::Look>()
            .with_stream::<threads::Said>()
            .with::<standings::Administer>()
            .with::<grants_of::Connect>()
            .with::<grants_of::Add>()
            .with::<grants_of::Issue>()
            .with::<tally::Forget>()
            .with::<tally::Clear>(),
        handlers: by_name.clone(),
        directory: directory.clone(),
        // What the teller is asked of is what the home's own rows keep.
        custody: teller.unkept(),
        entries: Arc::new(Reagents),
        fences: Arc::new(open.clone()),
        definitions: Arc::new(open.clone()),
        tools: Arc::new(served.clone()),
        ..Parts::default()
    };
    let parts = more(parts);
    let (sanctum, file) = match folder {
        None => (LiveGate.sanctum(parts), None),
        Some(folder) => {
            let opening = opening_in(&folder.0, None, &parts.domains(), &clock);
            let opening = opening.unwrap_or_else(|why| panic!("{why:?}"));
            let base = Foundation::new(opening.store, opening.cap);
            (base.open(parts.ports()), Some((folder, opening.lease)))
        }
    };
    let owed = sanctum.store().signal(Head::of(sanctum::CARD_SETTLED));
    let sanctum = Arc::new(sanctum);
    by_name.0.set(Arc::downgrade(&sanctum)).unwrap();
    Home {
        sanctum,
        clock,
        directory,
        teller,
        open,
        served,
        owed,
        file,
    }
}

fn raw(args: Value) -> RawCall {
    RawCall::new(serde_json::value::to_raw_value(&args).unwrap().into())
}

fn keyed(key: &str, args: Value) -> RawCall {
    RawCall {
        idem: Some(key.to_owned()),
        ..raw(args)
    }
}

fn with(card: CardId, args: Value) -> RawCall {
    RawCall {
        confirmation: Some(card),
        ..raw(args)
    }
}

/// What a refused call was refused with.
fn why(answered: Outcome) -> (Class, String, Stage) {
    let refused = answered.map(drop).unwrap_err();
    assert_eq!(refused.card(), None);
    let refusal = refused.refusal();
    (
        refusal.class,
        refusal.reason.as_str().to_owned(),
        refusal.stage,
    )
}

fn at(class: Class, reason: &str, stage: Stage) -> (Class, String, Stage) {
    (class, reason.to_owned(), stage)
}

/// The card a call waits for.
fn asked(answered: Outcome) -> CardId {
    let refused: GateRejection = answered.map(drop).unwrap_err();
    assert_eq!(refused.class(), Class::ConfirmationRequired);
    refused.card().unwrap()
}

fn answer(answered: Outcome) -> Value {
    let answered = answered.unwrap_or_else(|why| panic!("{why}"));
    serde_json::from_str(answered.get()).unwrap()
}

/// What `work` answers at once, or none while it waits.
fn ready<T>(work: impl Future<Output = T>) -> Option<T> {
    // Tokio has a task that has done much wait for what is there already.
    let work = pin!(tokio::task::unconstrained(work));
    match work.poll(&mut Context::from_waker(Waker::noop())) {
        Poll::Ready(answer) => Some(answer),
        Poll::Pending => None,
    }
}

/// A credential to store. One of a kind that goes in requests goes in their
/// `authorization` header.
fn a_key(name: &str, kind: &str, entry: &str, revision: u64) -> Value {
    let mut key = json!({
        "entry": entry, "revision": revision, "name": name, "kind": kind, "disclosable": false,
        "destination": {
            "hosts": ["api.example.com"], "scheme": "https", "port": 443, "methods": ["POST"],
            "paths": []
        },
        "sealed": { "kid": "intake-1", "enc": "e".repeat(87), "ciphertext": "c".repeat(40) },
    });
    if !matches!(kind, "oauth_client" | "signing" | "bundle") {
        key["placement"] = json!("authorization: Bearer {}");
    }
    key
}

fn a_pairing() -> Value {
    json!({ "platform": "telegram", "bot": BOT })
}

impl Home {
    /// How many records the ends of cards have owed so far.
    fn owed(&self) -> u64 {
        *self.owed.borrow()
    }

    /// Whether the home's file says `text` anywhere, in what was written
    /// to it or in what is still on its way there.
    fn keeps(&self, text: &str) -> bool {
        let (folder, _) = self.file.as_ref().expect("the home is in a file");
        let says = |name: &str| {
            let bytes = std::fs::read(folder.0.join(name)).unwrap_or_default();
            bytes.windows(text.len()).any(|at| at == text.as_bytes())
        };
        says("home.db") || says("home.db-wal")
    }

    /// Whether a change of any session's row fails as it commits, and not
    /// before: everything asked of the rows until then went well.
    fn sessions_commit(&self, commits: bool) {
        let (folder, _) = self.file.as_ref().expect("the home is in a file");
        let sql = if commits {
            "DROP TRIGGER never_commits"
        } else {
            "ALTER TABLE sanctum_sessions ADD COLUMN never TEXT
                REFERENCES sanctum_people (person_id) DEFERRABLE INITIALLY DEFERRED;
             CREATE TRIGGER never_commits AFTER UPDATE OF ended ON sanctum_sessions BEGIN
                UPDATE sanctum_sessions SET never = 'nobody'
                WHERE session_id = NEW.session_id; END;"
        };
        arca::testkit::by_hand(&folder.0, sql);
    }

    /// Keeps the home's one writer at work until what this answers is told
    /// to let it go on, or is dropped.
    async fn keeps_the_writer(&self) -> (std::sync::mpsc::Sender<()>, JoinHandle<()>) {
        let (at_work, begun) = std::sync::mpsc::channel();
        let (release, released) = std::sync::mpsc::channel::<()>();
        let store = self.sanctum.store().clone();
        let busy = tokio::spawn(async move {
            let held = store.write(Lane::Normal, move |_tx| {
                let _ = at_work.send(());
                let _ = released.recv();
                Ok::<_, Refusal>(())
            });
            held.await.unwrap();
        });
        tokio::task::spawn_blocking(move || begun.recv())
            .await
            .unwrap()
            .unwrap();
        (release, busy)
    }

    async fn signs_in(&self, account: &Account) -> Result<(Caller, SessionToken), Refusal> {
        let session = testing::signs_in(&self.sanctum, account, ORIGIN).await?;
        let people = self.sanctum.people();
        let caller = people.session(&session.token, ORIGIN, Ingress::Loopback);
        Ok((caller.await?.into(), session.token))
    }

    /// Alice, signed in.
    async fn alice(&self) -> Caller {
        self.signs_in(&alice()).await.unwrap().0
    }

    async fn put(&self, caller: &Caller, raw: RawCall) -> Outcome {
        let (first, again) = (self.sanctum.clone(), self.sanctum.clone());
        let gate = self.sanctum.gate();
        gate.answer::<VaultPut>(
            caller,
            raw,
            move |call| Box::pin(async move { first.put(call).await }),
            move |call| Box::pin(async move { again.put_repeat(call).await }),
        )
        .await
    }

    async fn pair(&self, caller: &Caller, raw: RawCall) -> Outcome {
        let first = self.sanctum.clone();
        let gate = self.sanctum.gate();
        gate.answer::<ChannelPair>(
            caller,
            raw,
            move |call| Box::pin(async move { first.pair(call).await }),
            sanctum::unrepeatable,
        )
        .await
    }

    /// The chats `caller` is told of: the first page of them.
    async fn chats(&self, caller: &Caller) -> Outcome {
        self.chats_after(caller, None).await
    }

    /// The page of `caller`'s chats that comes after `after`.
    async fn chats_after(&self, caller: &Caller, after: Option<&Value>) -> Outcome {
        let first = self.sanctum.clone();
        let gate = self.sanctum.gate();
        let args = match after {
            Some(after) => json!({ "after": after }),
            None => json!({}),
        };
        gate.answer::<ChannelList>(
            caller,
            raw(args),
            move |call| Box::pin(async move { ChannelHandlers::list(&*first, call).await }),
            sanctum::unrepeatable,
        )
        .await
    }

    async fn settle(&self, caller: &Caller, raw: RawCall) -> Outcome {
        let (first, again) = (self.sanctum.clone(), self.sanctum.clone());
        let gate = self.sanctum.gate();
        gate.answer::<SystemSettle>(
            caller,
            raw,
            move |call| Box::pin(async move { SystemHandlers::settle(&*first, call).await }),
            move |call| Box::pin(async move { again.settle_repeat(call).await }),
        )
        .await
    }

    async fn probe(&self, caller: &Caller, raw: RawCall) -> Outcome {
        done::<Probe>(self.sanctum.gate(), caller, raw).await
    }

    /// The cards `caller` is shown, from no place.
    async fn cards(&self, caller: &Caller) -> Source<Event<Card>> {
        self.cards_after(caller, None).await
    }

    /// The changes to `caller`'s cards after `place`, or those that wait
    /// when it names none.
    async fn cards_after(&self, caller: &Caller, place: Option<u64>) -> Source<Event<Card>> {
        let subject = RawSubject(serde_json::value::to_raw_value(&json!({})).unwrap().into());
        let grant = self.sanctum.gate().open::<SystemCards>(caller, subject);
        let after = place.map(prima::Seq);
        SystemHandlers::cards(&*self.sanctum, grant.await.unwrap(), after)
            .await
            .unwrap()
    }

    /// Every card that waits for `caller`.
    async fn waiting(&self, caller: &Caller) -> Vec<Card> {
        // A task that did much without waiting is made to wait by its
        // runtime, and `ready` would take that for the end of the cards.
        tokio::task::yield_now().await;
        let mut cards = self.cards(caller).await;
        let mut waiting = Vec::new();
        while let Some(Some(event)) = ready(cards.next()) {
            waiting.push(event.data);
            // A task that never waits is made to, however much is ready.
            tokio::task::yield_now().await;
        }
        waiting
    }

    async fn card(&self, caller: &Caller, card: CardId) -> Card {
        let mut cards = self.cards(caller).await;
        let found = async {
            loop {
                let shown = cards.next().await.expect("the card waits").data;
                if shown.card == card {
                    return shown;
                }
            }
        };
        let found = tokio::time::timeout(std::time::Duration::from_secs(30), found);
        found.await.expect("the card waits")
    }

    /// Settles `card` with `verdict`, as it is shown now.
    async fn says(&self, caller: &Caller, card: CardId, verdict: &str) -> Outcome {
        let revision = self.card(caller, card).await.revision;
        let args = json!({ "card": card, "revision": revision, "verdict": verdict });
        self.settle(caller, raw(args)).await
    }

    /// Has `account`'s passkey sign `card`, and settles it so.
    async fn signs(&self, caller: &Caller, account: &Account, card: CardId) -> Outcome {
        let shown = self.card(caller, card).await;
        let signed = account.passkey_signs(shown.signing.as_deref().unwrap());
        let args = json!({
            "card": card, "revision": shown.revision, "verdict": "sign", "signed": signed,
        });
        self.settle(caller, raw(args)).await
    }

    /// The same by the key of `account`'s device.
    async fn signs_by_device(&self, caller: &Caller, account: &Account, card: CardId) -> Outcome {
        let shown = self.card(caller, card).await;
        let signed = account.device_signs(shown.signing.as_deref().unwrap());
        let args = json!({
            "card": card, "revision": shown.revision, "verdict": "sign", "signed": signed,
        });
        self.settle(caller, raw(args)).await
    }

    /// The teller seals the next secret it is handed.
    fn seals(&self) {
        let sealed = Answer::Sealed {
            envelope: Envelope(SEALED.to_owned()),
        };
        let _ = self.teller.clone().answers(Ok(sealed));
    }

    /// Stores a credential under a confirmation of its own.
    async fn stores(&self, caller: &Caller, args: Value) -> Value {
        let card = asked(self.put(caller, raw(args.clone())).await);
        answer(self.signs(caller, &alice(), card).await);
        self.seals();
        answer(self.put(caller, with(card, args)).await)
    }

    /// Asks for a pairing under a confirmation of its own, with Alice's bot
    /// in her vault. It answers the channel and its code.
    async fn pairs(&self, caller: &Caller) -> (StandingId, String) {
        let card = asked(self.pair(caller, raw(a_pairing())).await);
        answer(self.signs(caller, &alice(), card).await);
        let paired = answer(self.pair(caller, with(card, a_pairing())).await);
        let unpaired = &paired["unpaired"];
        (
            serde_json::from_value(unpaired["channel"].clone()).unwrap(),
            unpaired["code"].as_str().unwrap().to_owned(),
        )
    }

    /// Somebody writes `code` to Alice's bot, in the chat the tests pair.
    async fn redeems(&self, code: &str) -> Result<Caller, Refusal> {
        self.redeems_in(&written("1"), code)
            .await
            .map(|it| it.caller)
    }

    async fn redeems_in(&self, written: &Written, code: &str) -> Result<Paired, Refusal> {
        let code = Secret::new(code.to_owned());
        self.sanctum.channels().redeem(written, code).await
    }

    /// The channels a bridge should be carrying, and whether each is paired.
    async fn carried(&self) -> Vec<(StandingId, bool)> {
        let live = self.sanctum.channels().live().await.unwrap();
        live.iter()
            .map(|it| (it.channel, it.paired.is_some()))
            .collect()
    }

    /// Who wrote `written`: the channel they are paired by, and whether it is
    /// what paired them.
    async fn wrote(&self, written: &Written) -> Option<(Paired, bool)> {
        match self.sanctum.channels().writer(written).await.unwrap() {
            Writer::Theirs(paired) => Some((paired, false)),
            Writer::TheirCode(paired) => Some((paired, true)),
            Writer::Stranger => None,
        }
    }

    /// Whatever asks from here on was begun by `by`, or by nobody knows what.
    fn begins_by(&self, by: impl Into<Option<BegunBy>>) {
        *self.open.begun_by.lock().unwrap() = by.into();
    }

    /// What is decided of `line`, in a transaction of its own.
    /// Asks about `line`, for the attempt or the step that asks it: its
    /// owner holds that open from here on, as it does while one is at work.
    async fn checks(&self, line: Line) -> Checked {
        self.decides(line, true).await
    }

    /// The same of a line whose run nobody watches.
    async fn checks_unwatched(&self, line: Line) -> Checked {
        self.decides(line, false).await
    }

    async fn decides(&self, line: Line, is_watched: bool) -> Checked {
        let fence = line.fence.get();
        match line.by {
            Actor::Run { id, .. } => drop(self.open.runs.lock().unwrap().insert((id, fence))),
            Actor::Turn { id, .. } => drop(self.open.turns.lock().unwrap().insert((id, fence))),
            Actor::Person(_) | Actor::Standing { .. } | Actor::Home => {}
        }
        let cards = self.sanctum.cards();
        let checked = self.sanctum.store().write(Lane::Normal, move |tx| {
            if is_watched {
                cards.check(tx, line)
            } else {
                cards.check_unwatched(tx, line)
            }
        });
        checked.await.unwrap()
    }
}

/// What is written to Alice's bot in the chat the tests pair, as `message`.
fn written(message: &str) -> Written {
    Written {
        platform: Platform::Telegram,
        bot: EntryId::parse(BOT).unwrap(),
        chat: "chat-1".to_owned(),
        user: "user-1".to_owned(),
        message: message.to_owned(),
    }
}

fn person_of(caller: &Caller) -> PersonId {
    caller.person().unwrap()
}

#[tokio::test]
async fn the_first_account_to_sign_in_is_the_homes_and_has_one_athanor() {
    let home = home();
    let (first, token) = home.signs_in(&alice()).await.unwrap();
    let (again, _) = home.signs_in(&alice()).await.unwrap();
    assert_eq!(person_of(&first), person_of(&again));
    // Two sessions of one person, each its own.
    let ids: Vec<_> = [&first, &again]
        .map(|caller| caller.session().unwrap().id())
        .into();
    assert_ne!(ids[0], ids[1]);

    // The one athanor is theirs, whichever session asks.
    let mut athanors = Vec::new();
    for caller in [&first, &again] {
        let hello = Answer::Hello {
            v: VERSION.to_owned(),
            floor: None,
            intake: IntakeKey {
                kid: "intake-1".to_owned(),
                public_key: "p".repeat(87),
            },
        };
        let _ = home.teller.clone().answers(Ok(hello));
        let (owner, gate) = (home.sanctum.clone(), home.sanctum.gate());
        // A read that is not recorded leaves no decision.
        let written = testing::decided(&home.sanctum).await;
        let intake = gate.answer::<VaultIntake>(
            caller,
            raw(json!({})),
            move |call| Box::pin(async move { owner.intake(call).await }),
            sanctum::unrepeatable,
        );
        let intake = answer(intake.await);
        assert_eq!(intake["intake"]["kid"], "intake-1");
        assert_eq!(testing::decided(&home.sanctum).await, written);
        athanors.push(intake["intake"]["athanor"].clone());
    }
    assert_eq!(athanors[0], athanors[1]);

    // Nobody else is let in, however well they sign.
    let stranger = home.signs_in(&bob()).await.map(drop).unwrap_err();
    assert_eq!(
        (stranger.class, stranger.reason.as_str()),
        (Class::Forbidden, "not_admitted")
    );
    drop(token);
}

#[tokio::test]
async fn a_sign_in_is_believed_only_as_asked_as_signed_and_once() {
    let home = home();
    home.alice().await;
    let people = home.sanctum.people();
    let refused = |signed: String| {
        let people = home.sanctum.people();
        async move {
            let answer = SignInAnswer {
                signed,
                origin: ORIGIN.to_owned(),
                ingress: Ingress::Loopback,
            };
            let why = people.sign_in(answer).await.map(drop).unwrap_err();
            (why.class, why.reason.as_str().to_owned())
        }
    };
    let no = (Class::Unauthenticated, "signature_refused".to_owned());

    // Signed somewhere that is not the account's own pages.
    let asked = people.challenge(ORIGIN).await.unwrap();
    let returns = testing::request(&asked.request).return_to;
    assert_eq!(returns.unwrap().as_str(), "https://home.example/login");
    let elsewhere = alice().passkey_signs_at(&asked.request, "https://evil.test");
    assert_eq!(refused(elsewhere).await, no);
    // The request it answered waits no more, even for a true answer.
    assert_eq!(refused(alice().passkey_signs(&asked.request)).await, no);

    // An answer to a request another home made.
    let other = self::home().sanctum.people().challenge(ORIGIN).await;
    assert_eq!(
        refused(alice().passkey_signs(&other.unwrap().request)).await,
        no
    );

    // An answer that comes after its time.
    let asked = people.challenge(ORIGIN).await.unwrap();
    home.clock.advance_ms(5 * MINUTE_MS);
    assert_eq!(refused(alice().passkey_signs(&asked.request)).await, no);

    // A device's own answer names no account, and signs nobody in here.
    let asked = people.challenge(ORIGIN).await.unwrap();
    assert_eq!(refused(alice().device_signs(&asked.request)).await, no);
    assert_eq!(refused("not a fragment".to_owned()).await, no);

    // One answer signs in once.
    let asked = people.challenge(ORIGIN).await.unwrap();
    let signed = alice().passkey_signs(&asked.request);
    let answer = |signed: &str| SignInAnswer {
        signed: signed.to_owned(),
        origin: ORIGIN.to_owned(),
        ingress: Ingress::Loopback,
    };
    assert!(people.sign_in(answer(&signed)).await.is_ok());
    assert_eq!(refused(signed).await, no);

    // An address that is no home's asks nobody.
    let nowhere = people.challenge("home.example/").await.unwrap_err();
    assert_eq!(nowhere.class, Class::InvalidArgument);
}

#[tokio::test]
async fn a_session_is_good_at_its_address_until_it_ends() {
    let home = home();
    let people = home.sanctum.people();
    let (caller, token) = home.signs_in(&alice()).await.unwrap();
    let session = |token: &SessionToken, origin: &'static str| {
        let (people, token) = (
            home.sanctum.people(),
            Secret::new(token.expose_secret().clone()),
        );
        async move {
            let found = people.session(&token, origin, Ingress::Loopback).await;
            found.map(|caller| caller.session().unwrap().id())
        }
    };
    let own = caller.session().unwrap().clone();
    assert_eq!(session(&token, ORIGIN).await, Ok(own.id()));
    assert_eq!(
        own.expires_at().0,
        home.clock.now().0 + 14 * 24 * 60 * MINUTE_MS
    );
    for (token, origin) in [
        (&token, "https://other.example"),
        (&Secret::new("no-such-token".to_owned()), ORIGIN),
    ] {
        let refused = session(token, origin).await.unwrap_err();
        assert_eq!(refused.class, Class::Unauthenticated);
    }

    // A call admitted in the session enters nothing once it is signed out.
    let admitted = home.sanctum.gate().admit::<Probe>(&caller, raw(json!({})));
    let admitted = admitted.await.unwrap();
    assert!(!own.revoked().is_cancelled());
    people.sign_out(&token, ORIGIN).await.unwrap();
    assert!(own.revoked().is_cancelled());
    let entered = home
        .sanctum
        .store()
        .write(Lane::Normal, move |tx| admitted.enter(tx).map(drop));
    let ended = entered.await.unwrap_err();
    assert_eq!(
        (ended.class, ended.reason.as_str()),
        (Class::Unauthenticated, "right_ended")
    );
    assert_eq!(
        session(&token, ORIGIN).await.unwrap_err().class,
        Class::Unauthenticated
    );
    assert_eq!(
        why(home.probe(&caller, raw(json!({}))).await).0,
        Class::Unauthenticated
    );
    // Signing out twice, or with what is no token, ends nothing and fails
    // nobody.
    assert_eq!(people.sign_out(&token, ORIGIN).await, Ok(()));

    // Another session ends at its time, by itself.
    let (later, token) = home.signs_in(&alice()).await.unwrap();
    home.clock.advance_ms(14 * 24 * 60 * MINUTE_MS);
    assert_eq!(
        session(&token, ORIGIN).await.unwrap_err().class,
        Class::Unauthenticated
    );
    assert_eq!(
        why(home.probe(&later, raw(json!({}))).await).0,
        Class::Unauthenticated
    );
}

#[tokio::test]
async fn a_session_whose_row_says_it_ended_opens_nothing_though_nobody_was_told() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let gate = home.sanctum.gate();
    let admitted = gate.admit::<Probe>(&me, raw(json!({}))).await.unwrap();
    let admitted = Arc::new(admitted);
    let subject = || RawSubject(serde_json::value::to_raw_value(&json!({})).unwrap().into());
    let opened = Arc::new(gate.open::<SystemCards>(&me, subject()).await.unwrap());
    let read = async || {
        let (admitted, opened) = (admitted.clone(), opened.clone());
        let read = home.sanctum.store().read(move |tx| {
            let nowhere = prima::SharedThreadId::mint(1, [1; 10]);
            let found = [
                admitted.enter(tx).map(drop),
                admitted.seat(tx, nowhere).map(drop),
                opened.read(tx).map(drop),
            ];
            Ok::<_, Refusal>(found.map(|it| it.map_err(|why| why.reason.as_str().to_owned())))
        });
        read.await.unwrap()
    };
    let is = |reason: &str| Err(reason.to_owned());
    assert_eq!(read().await, [Ok(()), is("not_found"), Ok(())]);

    // As a reader finds it once a sign-out has committed and before the
    // writer has told whoever holds the session.
    let (folder, _) = home.file.as_ref().unwrap();
    arca::testkit::by_hand(&folder.0, "UPDATE sanctum_sessions SET ended = 1");
    let over = is("right_ended");
    assert_eq!(read().await, [&over; 3].map(Clone::clone));
    assert_eq!(enters(&home, &admitted).await, over);
    let refused = why(home.probe(&me, raw(json!({}))).await);
    assert_eq!(refused.1, "right_ended");
    let again = gate.open::<SystemCards>(&me, subject()).await;
    assert_eq!(again.map(drop).unwrap_err().reason.as_str(), "right_ended");
    assert!(!me.session().unwrap().revoked().is_cancelled());
    assert!(!opened.revoked().is_cancelled());
}

#[tokio::test]
async fn a_session_that_anyone_finds_past_its_time_is_over_though_the_clock_be_set_back() {
    const LASTS: u64 = 14 * 24 * 60 * MINUTE_MS;
    const WAYS: [&str; 6] = [
        "nobody",
        "a lookup",
        "a call",
        "an entry",
        "a reading",
        "an item",
    ];
    // Nobody signs in after the first, so no session is ever forgotten.
    for way in WAYS {
        let home = home();
        let (me, token) = home.signs_in(&alice()).await.unwrap();
        let own = me.session().unwrap().clone();
        let (people, gate) = (home.sanctum.people(), home.sanctum.gate());
        let admitted = gate.admit::<Probe>(&me, raw(json!({}))).await.unwrap();
        let admitted = Arc::new(admitted);
        let subject = RawSubject(serde_json::value::to_raw_value(&json!({})).unwrap().into());
        let opened = Arc::new(gate.open::<SystemCards>(&me, subject).await.unwrap());
        let items = home.cards(&me).await.into_json();
        let mut stream = Subscription::new(SystemCards::DECL, items, opened.ends().clone());
        let store = home.sanctum.store();
        let look = || people.session(&token, ORIGIN, Ingress::Loopback);

        home.clock.advance_ms(LASTS);
        let let_in = match way {
            "nobody" => false,
            "a lookup" => look().await.is_ok(),
            "a call" => home.probe(&me, raw(json!({}))).await.is_ok(),
            "an entry" => enters(&home, &admitted).await.is_ok(),
            "a reading" => {
                let read = opened.clone();
                store.read(move |tx| read.read(tx).map(drop)).await.is_ok()
            }
            _ => !matches!(ready(stream.items.next()), Some(None)),
        };
        assert!(!let_in, "{way}");
        home.clock.set_back_ms(LASTS);

        // Whoever asks next, in whatever way, is told the same. The control:
        // where nobody looked, it goes on.
        let goes_on = way == "nobody";
        assert_eq!(own.revoked().is_cancelled(), !goes_on, "{way}");
        assert_eq!(look().await.is_ok(), goes_on, "{way}");
        let called = home.probe(&me, raw(json!({}))).await;
        assert_eq!(called.is_ok(), goes_on, "{way}");
        assert_eq!(enters(&home, &admitted).await.is_ok(), goes_on, "{way}");
        assert_eq!(ready(stream.items.next()).is_none(), goes_on, "{way}");
    }
}

#[tokio::test]
async fn a_home_lets_people_in_once_its_clock_was_set_back() {
    const FAST: u64 = 30 * 24 * 60 * MINUTE_MS;
    let home = home();
    let before = home.alice().await;
    home.clock.advance_ms(FAST);
    let fast = home.alice().await;
    home.clock.set_back_ms(FAST);
    // What was over by the fast clock stays so, and whoever signs in again
    // is let in, by whichever clock.
    let refused = why(home.probe(&before, raw(json!({}))).await);
    assert_eq!(refused.1, "right_ended");
    for caller in [fast, home.alice().await] {
        assert!(home.probe(&caller, raw(json!({}))).await.is_ok());
    }
}

#[tokio::test]
async fn a_session_goes_on_when_what_would_end_it_does_not_commit() {
    let home = home_in_a_file();
    let (me, token) = home.signs_in(&alice()).await.unwrap();
    let own = me.session().unwrap().clone();
    let card = asked(home.put(&me, raw(a_key("OpenAI", "api_key", KEY, 1))).await);
    let signing = home.card(&me, card).await.signing.unwrap();
    let people = home.sanctum.people();
    // Whoever has it, and whoever looks it up only now.
    let goes_on = async || {
        assert!(!own.revoked().is_cancelled());
        let found = people.session(&token, ORIGIN, Ingress::Loopback).await;
        let found = Caller::from(found.unwrap());
        assert!(!found.session().unwrap().revoked().is_cancelled());
        for caller in [&me, &found] {
            assert!(home.probe(caller, raw(json!({}))).await.is_ok());
        }
    };

    home.sessions_commit(false);
    let lost = people.sign_out(&token, ORIGIN).await.unwrap_err();
    assert_eq!(lost.reason.as_str(), "store_conflict");
    goes_on().await;
    // The account removed the key that opened it, and the home could not
    // keep what it read.
    let alice = alice();
    home.directory
        .serve(&alice.identifier, alice.without_its_passkey());
    let sign = || {
        raw(json!({
            "card": card, "revision": 0, "verdict": "sign",
            "signed": alice.passkey_signs(&signing),
        }))
    };
    assert_eq!(why(home.settle(&me, sign()).await).1, "store_conflict");
    goes_on().await;

    // The control: the same, committed.
    home.sessions_commit(true);
    let refused = why(home.settle(&me, sign()).await);
    assert_eq!(refused.1, "signature_refused");
    assert!(own.revoked().is_cancelled());
    let over = people.session(&token, ORIGIN, Ingress::Loopback).await;
    assert_eq!(over.map(drop).unwrap_err().class, Class::Unauthenticated);
}

/// A call's key is an `IdempotencyKey` and nothing else. It is kept of a call
/// the home took, and of no other: whoever is refused leaves no text of their
/// own choosing in the home, however often they try.
#[tokio::test]
async fn a_calls_key_is_bounded_and_none_is_kept_of_a_call_that_was_refused() {
    let home = home();
    let me = home.alice().await;
    let since = testing::decided(&home.sanctum).await.len();
    let longest = "k".repeat(128);
    for key in [&*longest, "k", "order-17/a~!"] {
        assert!(home.probe(&me, keyed(key, json!({}))).await.is_ok());
    }
    let unreadable = at(
        Class::InvalidArgument,
        "idempotency_key_unreadable",
        Stage::Known,
    );
    let longer = "k".repeat(129);
    let none = ["", &longer, "k 1", "k\tk", "k\u{7f}", "cl\u{e9}"];
    for key in none {
        let refused = home.probe(&me, keyed(key, json!({}))).await;
        assert_eq!(why(refused), unreadable, "{key:?}");
    }
    // One that is a key, of a call that is refused for something else.
    let refused = home.probe(&me, keyed("k2", json!(7))).await;
    assert_eq!(why(refused).2, Stage::Shaped);

    let written = testing::decided(&home.sanctum).await.split_off(since);
    let written: Vec<_> = written.into_iter().map(|it| (it.idem, it.ended)).collect();
    let taken = [&*longest, "k", "order-17/a~!"];
    let taken = taken.map(|key| (Some(key.to_owned()), Some(Ok(()))));
    let refused = vec![(None, Some(Err(Class::InvalidArgument))); none.len() + 1];
    assert_eq!(written, [taken.to_vec(), refused].concat());
}

/// Whoever is nobody here writes nothing into the home, however often they
/// are refused, at whichever step, and whether or not it has room. Each time
/// is counted. Whoever is somebody is written down while it has.
#[tokio::test]
async fn what_nobody_asks_is_counted_and_takes_no_storage() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let nobody = Caller::Anonymous(Ingress::Loopback);
    let (sanctum, gate) = (&home.sanctum, home.sanctum.gate());
    // What each of five is refused with: one that reads, one that does not,
    // one under no key, one that names nothing and a subscription.
    let ask = async |caller: &Caller, key: &str| {
        let probe = async |raw| home.probe(caller, raw).await.map(drop);
        let unknown = OpName::parse("nobody.knows").unwrap();
        let subject = serde_json::value::to_raw_value(&json!({})).unwrap();
        let opened = gate.open::<SystemCards>(caller, RawSubject(subject.into()));
        let refused = [
            probe(keyed(key, json!({}))).await,
            probe(keyed(key, json!(7))).await,
            probe(keyed(&"k".repeat(300), json!({}))).await,
            gate.dispatch(caller, unknown, raw(json!({})))
                .await
                .map(drop),
            opened.await.map(drop).map_err(GateRejection::from),
        ];
        refused.map(|it| it.err().map(|why| why.class()))
    };
    let kept = async || {
        let (folder, _) = home.file.as_ref().unwrap();
        let size = |name| std::fs::metadata(folder.0.join(name)).map_or(0, |it| it.len());
        let sizes = ["home.db", "home.db-wal"].map(size);
        (testing::decisions(sanctum, 0).await, sizes)
    };
    let comes = |first, last| {
        let malformed = Some(Class::InvalidArgument);
        [first, malformed, malformed, Some(Class::NotFound), last]
    };
    let unknown = Some(Class::Unauthenticated);
    for depleted in [false, true] {
        if depleted {
            home.depletes();
        }
        let (before, counted) = (kept().await, sanctum.refused_of_nobody());
        for _ in 0..50 {
            assert_eq!(ask(&nobody, "k1").await, comes(unknown, unknown));
        }
        assert_eq!(kept().await, before);
        assert_eq!(sanctum.refused_of_nobody(), counted + 5 * 50);

        let refused = comes(depleted.then_some(Class::Unavailable), None);
        assert_eq!(ask(&me, if depleted { "k2" } else { "k1" }).await, refused);
        let written = testing::decisions(sanctum, before.0.len() as u64).await;
        let written = written
            .into_iter()
            .filter_map(|it| Some((it.person, it.actor, it.refusal?.class)));
        // What is refused somebody of a home with no room is counted too.
        let mine = refused.into_iter().flatten().filter(|_| !depleted);
        let mine = mine.map(|class| (person_of(&me), me.actor(), class));
        assert_eq!(Vec::from_iter(written), Vec::from_iter(mine));
        assert_eq!(sanctum.refused_of_nobody(), counted + 5 * 50);
    }
}

/// What an answer was read from is kept with its call's key, so whoever
/// makes the call again is told the same of it, though the home was shut in
/// between.
#[tokio::test]
async fn a_repeat_is_read_from_what_its_first_was_though_the_home_opened_again() {
    let home = home_in_a_file();
    let (me, token) = home.signs_in(&alice()).await.unwrap();
    let lent = ScopeId::Shared(SharedThreadId::mint(1, [4; 10]));
    let probe = async |home: &Home, me: &Caller, key: &str, draws: bool| {
        let first = move |call: Admitted<Probe>| -> BoxFuture<'static, Result<(), Refusal>> {
            if draws {
                call.drew_on(lent);
            }
            Box::pin(async { Ok(()) })
        };
        let repeat = |_: Repeat<Probe>| -> BoxFuture<'static, Result<(), Refusal>> {
            Box::pin(async { Ok(()) })
        };
        let gate = home.sanctum.gate();
        let answered = gate.answer::<Probe>(me, keyed(key, json!({})), first, repeat);
        answered.await.unwrap().read
    };
    let own = probe(&home, &me, "own", false).await;
    assert!(matches!(
        own.iter().collect::<Vec<_>>()[..],
        [ScopeId::Athanor(_)]
    ));
    let mut both = own.clone();
    both.insert(lent);
    assert_eq!(probe(&home, &me, "both", true).await, both);
    let again = async |home: &Home, me: &Caller| {
        for (key, read) in [("own", &own), ("both", &both)] {
            assert_eq!(probe(home, me, key, false).await, *read, "{key}");
        }
    };
    again(&home, &me).await;

    let Home { sanctum, file, .. } = home;
    let (folder, lease) = file.unwrap();
    drop(sanctum);
    lease.release().await.unwrap();
    let home = home_of(Some(folder));
    let people = home.sanctum.people();
    let me = people.session(&token, ORIGIN, Ingress::Loopback).await;
    let me = Caller::from(me.unwrap());
    again(&home, &me).await;
}

/// A call that its owner refused is refused so again under its key, from
/// what the first refusal was told from: whatever the owner would find by
/// then, and though the home was shut in between.
#[tokio::test]
async fn a_refusal_told_again_is_told_from_what_it_was_at_first() {
    let home = home_in_a_file();
    let (me, token) = home.signs_in(&alice()).await.unwrap();
    let lent = ScopeId::Shared(SharedThreadId::mint(1, [4; 10]));
    let asks = async |home: &Home, me: &Caller, finds: Option<ScopeId>| {
        let first = move |call: Admitted<Probe>| -> BoxFuture<'static, Result<(), Refusal>> {
            call.drew_on(finds.expect("it is asked once"));
            Box::pin(async { Err(Repeat::<Probe>::unanswerable()) })
        };
        let repeat = |_: Repeat<Probe>| -> BoxFuture<'static, Result<(), Refusal>> {
            unreachable!("it was not answered")
        };
        let gate = home.sanctum.gate();
        let refused = gate.answer::<Probe>(me, keyed("k1", json!({})), first, repeat);
        refused.await.unwrap_err()
    };
    let refused = asks(&home, &me, Some(lent)).await;
    assert_eq!(*refused.read(), ScopeSet::from_iter([lent]));
    assert_eq!(asks(&home, &me, None).await, refused);

    let Home { sanctum, file, .. } = home;
    let (folder, lease) = file.unwrap();
    drop(sanctum);
    lease.release().await.unwrap();
    let home = home_of(Some(folder));
    let people = home.sanctum.people();
    let me = people.session(&token, ORIGIN, Ingress::Loopback).await;
    let me = Caller::from(me.unwrap());
    assert_eq!(asks(&home, &me, None).await, refused);
}

/// Whether an answer says what became of a call is in the answer itself. The
/// home's own trouble before its owner had the call says nothing, and whoever
/// asked asks again; what the owner refused is refused so again, though the
/// class be one of trouble too. The desktop app goes by that
/// (`apps/prism/host`, `realm.rs`).
#[tokio::test]
async fn an_answer_says_whether_it_says_what_became_of_the_call() {
    const LATE: Refusal = Refusal::new(Class::Unavailable, prima::Reason::new("late"), "Late.");
    let mut home = home_in_a_file();
    let me = home.alice().await;
    let gate = home.sanctum.gate();
    let first = |_: Admitted<Probe>| -> BoxFuture<'static, Result<(), Refusal>> {
        Box::pin(async { Err(LATE) })
    };
    let repeat = |_: Repeat<Probe>| -> BoxFuture<'static, Result<(), Refusal>> {
        unreachable!("it was not answered")
    };
    for _ in 0..2 {
        let refused = gate.answer::<Probe>(&me, keyed("k1", json!({})), first, repeat);
        let refused = refused.await.unwrap_err();
        assert_eq!((refused.refusal(), refused.says_nothing()), (&LATE, false));
    }

    // One that was done says nothing either while its answer cannot be read, and
    // is not refused for that. What its owner says of whoever asks is theirs.
    let done = |_: Admitted<Probe>| -> BoxFuture<'static, Result<(), Refusal>> {
        Box::pin(async { Ok(()) })
    };
    let done = gate.answer::<Probe>(&me, keyed("k3", json!({})), done, repeat);
    assert!(done.await.is_ok());
    let unread = Refusal::from(arca::StoreError::Timeout);
    let left = Refusal::new(Class::Forbidden, prima::Reason::new("left"), "You left.");
    for (why, step, says_nothing) in [(unread, Stage::Room, true), (left, Stage::Handler, false)] {
        let again = move |_: Repeat<Probe>| -> BoxFuture<'static, Result<(), Refusal>> {
            Box::pin(async { Err(why) })
        };
        let first = |_: Admitted<Probe>| -> BoxFuture<'static, Result<(), Refusal>> {
            unreachable!("it was done")
        };
        let refused = gate.answer::<Probe>(&me, keyed("k3", json!({})), first, again);
        let refused = refused.await.unwrap_err();
        assert_eq!(
            (refused.stage(), refused.says_nothing()),
            (step, says_nothing)
        );
    }

    // Another opening may have the home: this one can take nothing more.
    let args = json!({ "label": "A script" });
    let card = asked(home.creates(&me, keyed("k2", args.clone())).await);
    let (_folder, lease) = home.file.take().unwrap();
    lease.release().await.unwrap();
    for raw in [keyed("k2", args.clone()), with(card, args)] {
        let refused = home.creates(&me, raw).await.map(drop).unwrap_err();
        assert_eq!(refused.class(), Class::NotOwner);
        assert!(refused.says_nothing(), "{:?}", refused.stage());
    }
}

/// What a refusal was told from is kept with it. Where that does not read by the
/// time it is asked again, nobody knows what was answered: it is not told as
/// one that was from nothing. One from before that was kept is told as it was.
#[tokio::test]
async fn a_refusal_whose_sources_do_not_read_is_not_told_again() {
    const SO: Refusal = Refusal::new(Class::Conflict, prima::Reason::new("it_is_so"), "It is so.");
    let mut home = home_in_a_file();
    let (mut me, token) = home.signs_in(&alice()).await.unwrap();
    let lent = ScopeId::Shared(SharedThreadId::mint(1, [4; 10]));
    let (whole, nothing) = (ScopeSet::from_iter([lent]), ScopeSet::new());
    for (kept, reason, read) in [
        (None, "it_is_so", &whole),
        (Some("'[{'"), "answer_lost", &nothing),
        (Some("NULL"), "it_is_so", &nothing),
    ] {
        if let Some(kept) = kept {
            let Home { sanctum, file, .. } = home;
            let (folder, lease) = file.unwrap();
            drop(sanctum);
            lease.release().await.unwrap();
            let sql =
                format!("UPDATE sanctum_decisions SET read_scopes = {kept} WHERE idem = 'k1'");
            arca::testkit::by_hand(&folder.0, &sql);
            home = home_of(Some(folder));
            let people = home.sanctum.people();
            let session = people.session(&token, ORIGIN, Ingress::Loopback).await;
            me = Caller::from(session.unwrap());
        }
        let first = |call: Admitted<Probe>| -> BoxFuture<'static, Result<(), Refusal>> {
            assert_eq!(kept, None, "it is asked once");
            call.drew_on(lent);
            Box::pin(async { Err(SO) })
        };
        let repeat = |_: Repeat<Probe>| -> BoxFuture<'static, Result<(), Refusal>> {
            unreachable!("it was not answered")
        };
        let gate = home.sanctum.gate();
        let refused = gate.answer::<Probe>(&me, keyed("k1", json!({})), first, repeat);
        let refused = refused.await.unwrap_err();
        assert_eq!(refused.refusal().reason.as_str(), reason, "{kept:?}");
        assert_eq!(refused.read(), read, "{kept:?}");
    }
}

#[tokio::test]
async fn each_step_refuses_what_it_must_and_every_decision_of_somebody_is_written() {
    let home = &home();
    let me = home.alice().await;
    let probe = |caller: Caller| async move { why(home.probe(&caller, raw(json!({}))).await) };

    // Nobody, of whom nothing is written.
    let nobody = Caller::Anonymous(Ingress::Loopback);
    assert_eq!(
        probe(nobody).await,
        at(Class::Unauthenticated, "not_signed_in", Stage::Who)
    );
    // Someone this home does not know, whatever session they show.
    let unknown = testing::person(PersonId::mint(1, [7; 10]));
    assert_eq!(
        probe(unknown).await,
        at(Class::Unauthenticated, "not_signed_in", Stage::Whose)
    );
    // A chat is no person who is there.
    let chat = testing::chat_of(&home.sanctum, person_of(&me)).await;
    let chat = testing::channel(chat, person_of(&me));
    assert_eq!(
        why(home.put(&chat, raw(a_key("Key", "api_key", KEY, 1))).await),
        at(Class::Forbidden, "caller_not_allowed", Stage::Who)
    );
    // An attempt nobody holds open is believed by nobody.
    let run = RunId::mint(1, [1; 10]);
    let attempt = Caller::Run(RunClaim::new(run, Generation::FIRST, person_of(&me), None));
    assert_eq!(
        probe(attempt.clone()).await,
        at(Class::Stale, "execution_superseded", Stage::Who)
    );
    home.open.runs.lock().unwrap().insert((run, 1));
    assert!(home.probe(&attempt, raw(json!({}))).await.is_ok());

    let written = testing::decided(&home.sanctum).await;
    let ended: Vec<_> = written.iter().map(|it| it.ended).collect();
    assert_eq!(
        ended,
        [
            Some(Err(Class::Unauthenticated)),
            Some(Err(Class::Forbidden)),
            Some(Err(Class::Stale)),
            Some(Ok(())),
        ]
    );
    assert_eq!(written[1].named, "vault.put");
}

#[tokio::test]
async fn a_credential_is_stored_once_its_person_signed_for_it() {
    let home = home();
    let me = home.alice().await;
    let mut shown = home.cards(&me).await;
    assert!(ready(shown.next()).is_none());

    let args = a_key("OpenAI", "api_key", KEY, 1);
    let card = asked(home.put(&me, raw(args.clone())).await);
    // The same change waits for the same card, and another for its own.
    assert_eq!(asked(home.put(&me, raw(args.clone())).await), card);
    let other = asked(home.put(&me, raw(a_key("Other", "api_key", KEY, 1))).await);
    assert_ne!(other, card);
    // A card signed for one change is no signature for another.
    let not_this = with(other, args.clone());
    assert_eq!(asked(home.put(&me, not_this).await), card);

    // Whoever shows cards is told at once, and shown what is signed.
    let raised = ready(shown.next()).unwrap().unwrap().data;
    assert_eq!(
        (raised.card, raised.kind, raised.state),
        (card, CardKind::FreshConfirmation, CardState::Open)
    );
    assert_eq!(raised.title, "Store this credential");
    assert_eq!(raised.verdicts, [Verdict::Cancel, Verdict::Sign]);
    let facts: Vec<_> = raised
        .facts
        .iter()
        .map(|fact| (fact.label.as_str(), fact.value.as_str()))
        .collect();
    // It is known by its name alone, and the digest nobody reads is the last of it.
    let at = |label| facts.iter().position(|fact| fact.0 == label);
    assert_eq!(facts[at("Name").unwrap()].1, "OpenAI");
    assert_eq!(at("On"), None, "{facts:?}");
    assert_eq!(
        at("Fingerprint of what this credential is limited to"),
        Some(facts.len() - 1),
        "{facts:?}"
    );
    let request = testing::request(raised.signing.as_deref().unwrap());
    assert_eq!(request.audience.as_str(), ORIGIN);
    let returns = request.return_to.expect("a browser comes back");
    assert_eq!(returns.as_str(), "https://home.example/login");
    assert_eq!(raised.deadline, Some(request.expires_at));

    // Nothing is stored while nobody signed, even by naming the card.
    assert_eq!(asked(home.put(&me, with(card, args.clone())).await), card);
    assert!(home.teller.asked().is_empty());

    let settled = answer(home.signs(&me, &alice(), card).await);
    assert_eq!(settled["settled"]["verdict"], "sign");
    home.seals();
    let signed = || RawCall {
        idem: Some("put-1".to_owned()),
        ..with(card, args.clone())
    };
    let stored = answer(home.put(&me, signed()).await);
    assert_eq!(stored, json!({ "stored": { "entry": KEY, "revision": 1 } }));

    // The teller was handed the binding the call itself spelt, and the
    // home keeps what came back and nothing of what went in.
    let [
        (
            Job::Seal {
                binding, sealed, ..
            },
            _,
        ),
    ] = &home.teller.asked()[..]
    else {
        panic!("one secret was sealed");
    };
    assert_eq!(
        (binding.entry.to_string(), binding.revision),
        (KEY.to_owned(), 1)
    );
    assert_eq!(binding.home, home.sanctum.store().home());
    assert_eq!(sealed.kid, "intake-1");

    // The same call again under its key is answered what it was, and does
    // nothing: no secret is sealed twice.
    assert_eq!(answer(home.put(&me, signed()).await), stored);
    assert_eq!(home.teller.asked().len(), 1);
    // And the signature is used up: it stores nothing a second time.
    let reused = why(home.put(&me, with(card, args)).await);
    assert_eq!(reused.0, Class::Stale);
}

#[tokio::test]
async fn a_confirmation_is_signed_by_a_key_of_the_account_and_no_other() {
    let home = home();
    let me = home.alice().await;
    drop(home.lets_device_in(&alice()).await);
    let args = a_key("OpenAI", "api_key", KEY, 1);
    let card = asked(home.put(&me, raw(args.clone())).await);
    let shown = home.card(&me, card).await;
    let signing = shown.signing.clone().unwrap();
    let sign = |signed: String, revision: u64| {
        let args = json!({
            "card": card, "revision": revision, "verdict": "sign", "signed": signed,
        });
        home.settle(&me, raw(args))
    };
    let no = at(Class::Unauthenticated, "signature_refused", Stage::Handler);

    assert_eq!(why(sign("not a fragment".to_owned(), 0).await), no);
    // Another account's key, however truly it signs.
    assert_eq!(why(sign(bob().passkey_signs(&signing), 0).await), no);
    // The account's own key, at an origin that is not its pages'.
    let elsewhere = alice().passkey_signs_at(&signing, "https://evil.test");
    assert_eq!(why(sign(elsewhere, 0).await), no);
    // A true signature over another record.
    let other = asked(home.put(&me, raw(a_key("Other", "api_key", KEY, 1))).await);
    let of_other = home.card(&me, other).await.signing.unwrap();
    assert_eq!(why(sign(alice().passkey_signs(&of_other), 0).await), no);
    // No signature at all.
    let bare = json!({ "card": card, "revision": 0, "verdict": "sign" });
    assert_eq!(
        why(home.settle(&me, raw(bare)).await).0,
        Class::InvalidArgument
    );
    // The card as it was not shown.
    let stale = why(sign(alice().passkey_signs(&signing), 7).await);
    assert_eq!(stale, at(Class::Stale, "card_changed", Stage::Handler));

    // While the directory cannot be read, what was read lately stands.
    home.directory.reachable(false);
    let signed = answer(sign(alice().device_signs(&signing), 0).await);
    assert_eq!(signed["settled"]["revision"], 1);
    // The first answer wins.
    let twice = why(sign(alice().passkey_signs(&signing), 1).await);
    assert_eq!(twice, at(Class::Conflict, "card_settled", Stage::Handler));
    home.seals();
    assert!(home.put(&me, with(card, args)).await.is_ok());

    // Past the freshness window nothing is believed of keys nobody can read.
    home.clock.advance_ms(25 * 60 * MINUTE_MS);
    let args = a_key("OpenAI", "api_key", KEY, 2);
    let card = asked(home.put(&me, raw(args.clone())).await);
    let unread = why(home.signs(&me, &alice(), card).await);
    assert_eq!(unread.0, Class::Unavailable);
    home.directory.reachable(true);
    assert!(home.signs(&me, &alice(), card).await.is_ok());
}

#[tokio::test]
async fn a_confirmation_waits_only_so_long_and_a_cancelled_one_confirms_nothing() {
    let home = home();
    let me = home.alice().await;
    let args = a_key("OpenAI", "api_key", KEY, 1);

    let cancelled = asked(home.put(&me, raw(args.clone())).await);
    answer(home.says(&me, cancelled, "cancel").await);
    // A no stands for the call that names it, as often as that comes, and for
    // no other: whoever asks anew is asked, and that card is left alone.
    let refused = || home.put(&me, with(cancelled, args.clone()));
    let no = at(Class::Forbidden, "card_refused", Stage::Fresh);
    assert_eq!(why(refused().await), no);
    let second = asked(home.put(&me, raw(args.clone())).await);
    assert_ne!(second, cancelled);
    assert_eq!(why(refused().await), no);
    assert_eq!(asked(home.put(&me, raw(args.clone())).await), second);

    // A card nobody signed in time has expired.
    // An answer that comes too late is refused, whichever it is, and is
    // told that the card expired. The card's end is kept and owed all the
    // same, once.
    assert_eq!(home.owed(), 1, "only the cancelled one");
    let mut late = second;
    for (signs, ended) in [(true, 2), (false, 3)] {
        let shown = home.card(&me, late).await;
        let signed = alice().passkey_signs(shown.signing.as_deref().unwrap());
        home.clock.advance_ms(5 * MINUTE_MS);
        let answer = if signs {
            json!({
                "card": late, "revision": shown.revision, "verdict": "sign", "signed": signed,
            })
        } else {
            json!({ "card": late, "revision": shown.revision, "verdict": "cancel" })
        };
        for _ in 0..2 {
            let too_late = home.settle(&me, raw(answer.clone())).await.unwrap_err();
            let too_late = too_late.refusal();
            assert_eq!(
                (too_late.class, too_late.reason.as_str()),
                (Class::Conflict, "card_settled")
            );
            assert!(too_late.message.contains("timed out"), "{too_late}");
            assert_eq!(home.owed(), ended);
        }
        late = asked(home.put(&me, raw(args.clone())).await);
        assert_ne!(late, second);
    }
    answer(home.says(&me, late, "cancel").await);
    let third = asked(home.put(&me, raw(args.clone())).await);
    assert!(![cancelled, second].contains(&third));
    assert_eq!(home.waiting(&me).await.len(), 1);

    // A signature nobody used in time is no signature: the call it was
    // given for is let on by it no more, and its person is asked anew.
    answer(home.signs(&me, &alice(), third).await);
    home.clock.advance_ms(2 * MINUTE_MS);
    let fourth = asked(home.put(&me, with(third, args)).await);
    assert!(![cancelled, second, third].contains(&fourth));
    assert_eq!(testing::card_state(&home.sanctum, third).await, "settled");
}

#[tokio::test]
async fn a_chat_is_paired_by_the_one_code_its_person_was_shown() {
    let home = home_in_a_file();
    let me = home.alice().await;

    // There is no pairing through a bot that is not in the vault, and nobody
    // is asked to sign for one.
    let no_bot = |stage| at(Class::NotFound, "bot_not_found", stage);
    let unknown = why(home.pair(&me, raw(a_pairing())).await);
    assert_eq!(unknown, no_bot(Stage::Fresh));
    assert!(home.waiting(&me).await.is_empty());

    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let card = asked(home.pair(&me, raw(a_pairing())).await);
    // What is signed for says, by the chat app's own name, who else reads
    // what is said there.
    let shown = home.card(&me, card).await;
    assert_eq!(shown.title, "Connect a chat");
    let sentence = shown.sentence.unwrap();
    assert!(
        sentence.contains("can talk to your Aqua as you"),
        "{sentence}"
    );
    assert!(
        sentence.contains(
            "Telegram can read every message you and your Aqua send there, and the names of people"
        ),
        "{sentence}"
    );
    answer(home.signs(&me, &alice(), card).await);
    // The bot is looked for again as it is paired: it may be gone since.
    let (folder, _) = home.file.as_ref().unwrap();
    let has_it_be = |state: &str| {
        let sql = format!("UPDATE sanctum_vault_entries SET state = '{state}'");
        arca::testkit::by_hand(&folder.0, &sql);
    };
    has_it_be("suspended");
    let gone = why(home.pair(&me, with(card, a_pairing())).await);
    assert_eq!(gone, no_bot(Stage::Handler));
    assert_eq!(home.carried().await, []);
    has_it_be("live");
    // The signature was not used by the call that was refused.
    let paired = home.pair(
        &me,
        RawCall {
            idem: Some("pair-1".into()),
            ..with(card, a_pairing())
        },
    );
    let paired = answer(paired.await);
    let channel: StandingId =
        serde_json::from_value(paired["unpaired"]["channel"].clone()).unwrap();
    let code = paired["unpaired"]["code"].as_str().unwrap().to_owned();
    assert_eq!(code.len(), 10);
    assert_eq!(
        paired["unpaired"]["expires_at"],
        home.clock.now().0 + 10 * MINUTE_MS
    );
    // The same call is never made again to see the code.
    let again = RawCall {
        idem: Some("pair-1".into()),
        ..with(card, a_pairing())
    };
    assert_eq!(
        why(home.pair(&me, again).await),
        at(Class::Conflict, "already_answered", Stage::Once)
    );
    // Nor does its signature pair a second chat.
    let reused = why(home.pair(&me, with(card, a_pairing())).await);
    assert_eq!(
        reused,
        at(Class::Conflict, "confirmation_used", Stage::Handler)
    );

    // A bridge carries the channel while it waits, and nobody is known by it.
    assert_eq!(home.carried().await, [(channel, false)]);
    assert!(home.wrote(&written("1")).await.is_none());
    assert!(home.redeems("WRONGCODE2").await.is_err());
    let other = Written {
        bot: EntryId::parse(KEY).unwrap(),
        ..written("1")
    };
    assert!(home.redeems_in(&other, &code).await.is_err());

    let chat = home
        .redeems(&format!(" {} ", code.to_lowercase()))
        .await
        .unwrap();
    assert_eq!(chat.person(), me.person());
    assert!(matches!(chat, Caller::Standing(_)));
    assert_eq!(chat.standing(), Some(channel));
    // A code works once.
    assert!(home.redeems(&code).await.is_err());
    assert_eq!(home.carried().await, [(channel, true)]);
    // The message that held it is known for what it was, however often it
    // comes, and the next is its person's own.
    for (message, was_it) in [("1", true), ("2", false), ("1", true)] {
        let (paired, code) = home.wrote(&written(message)).await.unwrap();
        assert_eq!((paired.channel, code), (channel, was_it), "{message}");
        assert_eq!(paired.chat, "chat-1");
        assert_eq!(paired.caller.person(), me.person());
    }
    let elsewhere = Written {
        chat: "chat-2".to_owned(),
        ..written("2")
    };
    let another = Written {
        user: "user-2".to_owned(),
        ..written("2")
    };
    for unknown in [elsewhere, another, other] {
        assert!(home.wrote(&unknown).await.is_none());
    }
    // Its bot's token is attached for it, and for no channel that is none.
    assert!(home.sanctum.cards().channel(channel).await.is_ok());
    let nothing = StandingId::mint(1, [9; 10]);
    assert!(home.sanctum.cards().channel(nothing).await.is_err());
    // Nor for one whose person's athanor is not live, though it acted when
    // that was read last.
    testing::archive(&home.sanctum, person_of(&me)).await;
    assert!(home.sanctum.cards().channel(channel).await.is_err());
}

#[tokio::test]
async fn a_new_code_ends_the_one_before_it_and_leaves_a_paired_chat_alone() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;

    let (first, first_code) = home.pairs(&me).await;
    let (second, second_code) = home.pairs(&me).await;
    assert_ne!(first, second);
    // One code is live at most: the earlier one pairs nothing any more.
    assert_eq!(home.carried().await, [(second, false)]);
    assert!(home.redeems(&first_code).await.is_err());
    assert!(home.sanctum.cards().channel(first).await.is_err());
    home.redeems(&second_code).await.unwrap();

    // A chat that is paired stays paired when another code is asked for, and
    // when another chat sends it: both are of the one bot.
    let (third, third_code) = home.pairs(&me).await;
    assert_eq!(
        BTreeSet::from_iter(home.carried().await),
        BTreeSet::from([(second, true), (third, false)])
    );
    let beside = Written {
        chat: "chat-2".to_owned(),
        user: "user-2".to_owned(),
        ..written("7")
    };
    let paired = home.redeems_in(&beside, &third_code).await.unwrap();
    assert_eq!(paired.channel, third);
    for (from, channel) in [(written("8"), second), (beside, third)] {
        let (paired, _) = home.wrote(&from).await.unwrap();
        assert_eq!(paired.channel, channel);
    }
}

#[tokio::test]
async fn a_chat_that_is_paired_anew_is_carried_once() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (first, code) = home.pairs(&me).await;
    home.redeems(&code).await.unwrap();
    let (second, code) = home.pairs(&me).await;
    // What its person writes there is no guess at the code that waits.
    for _ in 0..6 {
        assert!(home.redeems("TOMORROW").await.is_err());
    }
    let paired = home.redeems_in(&written("9"), &code).await.unwrap();
    assert_eq!(paired.channel, second);
    assert_eq!(home.carried().await, [(second, true)]);
    assert!(home.sanctum.cards().channel(first).await.is_err());
    // And the message that paired it is the last one that did.
    assert!(!home.wrote(&written("1")).await.unwrap().1);
    assert!(home.wrote(&written("9")).await.unwrap().1);
}

#[tokio::test]
async fn a_code_ends_at_its_time_and_with_its_fifth_wrong_try() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;

    let (_, code) = home.pairs(&me).await;
    for _ in 0..5 {
        assert!(home.redeems("AAAAAAAAAA").await.is_err());
    }
    // The right code comes too late.
    assert!(home.redeems(&code).await.is_err());
    assert_eq!(home.carried().await, []);

    let (_, code) = home.pairs(&me).await;
    home.clock.advance_ms(10 * MINUTE_MS);
    assert!(home.redeems(&code).await.is_err());
    assert_eq!(home.carried().await, []);

    // One that nobody tried ends at its time all the same, when a bridge
    // next asks what to carry.
    let (unsent, _) = home.pairs(&me).await;
    assert_eq!(home.carried().await, [(unsent, false)]);
    home.clock.advance_ms(10 * MINUTE_MS);
    assert_eq!(home.carried().await, []);
    assert!(home.sanctum.cards().channel(unsent).await.is_err());
}

/// A request to `host` by what a manifest names that only reads.
fn gets(host: &str) -> LineKind {
    LineKind::Http {
        host: host.to_owned(),
        schemes: vec![Scheme::Https],
        methods: vec![Method::Get],
    }
}

/// Each of these reagents started the next, and the last asks.
fn reagents<const N: usize>(links: [(&str, Code); N]) -> Chain {
    let links = links.into_iter().map(|(entry, code)| Link {
        code,
        entry: Some(EntryRef::parse(entry).unwrap()),
    });
    let mut links: Vec<_> = links.collect();
    let asks = links.pop().unwrap();
    Chain::of(links, asks)
}

fn http(run: RunId, me: PersonId, number: u64, code: &str) -> Line {
    Line {
        by: Actor::Run {
            id: run,
            principal: me,
        },
        fence: Generation::FIRST,
        number,
        chain: reagents([(REAGENT, Code::whole(Digest::of(code.as_bytes())))]),
        digest: Digest::of(format!("GET https://example.com/{number}").as_bytes()),
        kind: gets("example.com"),
        facts: vec![Fact {
            label: "Address".to_owned(),
            value: "example.com".to_owned(),
            untrusted: false,
            kind: FactKind::Plain,
        }],
        until: None,
    }
}

/// A line is its attempt's or its step's, at the fence it holds: whoever
/// asks for one that ended, or that another took over, is answered nothing
/// and raises no card.
#[tokio::test]
async fn a_line_is_decided_for_an_attempt_its_owner_holds_open_and_for_no_other() {
    let home = home();
    let me = home.alice().await;
    let run = RunId::mint(1, [3; 10]);
    let line = http(run, person_of(&me), 1, "the reagent");
    let unheld = |line: Line| {
        let cards = home.sanctum.cards();
        let checked = home
            .sanctum
            .store()
            .write(Lane::Normal, move |tx| cards.check(tx, line));
        async move {
            match checked.await.unwrap() {
                Checked::Refused(why) => (why.class, why.reason.as_str().to_owned()),
                Checked::Allowed(_) | Checked::Asked(_) => panic!("it was decided"),
            }
        }
    };
    let over = (Class::Stale, "execution_superseded".to_owned());
    assert_eq!(unheld(line.clone()).await, over);
    assert!(home.waiting(&me).await.is_empty());

    // Held open, it is asked about. The attempt after it is another's.
    let card = asked_card(home.checks(line.clone()).await);
    let next = Line {
        fence: Generation::new(2).unwrap(),
        ..line.clone()
    };
    assert_eq!(unheld(next).await, over);
    // Once it has ended, what its person answered allows nothing.
    answer(home.says(&me, card, "allow_once").await);
    home.open.runs.lock().unwrap().clear();
    assert_eq!(unheld(line).await, over);
}

fn asked_card(checked: Checked) -> CardId {
    match checked {
        Checked::Asked(card) => card,
        Checked::Allowed(_) => panic!("it was allowed"),
        Checked::Refused(why) => panic!("{why}"),
    }
}

fn refused(checked: Checked) -> String {
    match checked {
        Checked::Refused(why) => why.reason.as_str().to_owned(),
        Checked::Allowed(_) | Checked::Asked(_) => panic!("it was not refused"),
    }
}

#[tokio::test]
async fn a_line_is_asked_once_and_answered_by_its_person() {
    let home = home();
    let me = home.alice().await;
    let (run, person) = (RunId::mint(1, [1; 10]), person_of(&me));
    let line = |number| http(run, person, number, "the reagent");

    let card = asked_card(home.checks(line(1)).await);
    // The same call is the same question, and another under its number is
    // refused.
    assert_eq!(asked_card(home.checks(line(1)).await), card);
    let mut other = line(1);
    other.digest = Digest::of(b"something else");
    assert_eq!(refused(home.checks(other).await), "line_number_reused");

    let shown = home.card(&me, card).await;
    assert_eq!((shown.kind, shown.state), (CardKind::Line, CardState::Open));
    assert_eq!(
        shown.verdicts,
        [Verdict::Deny, Verdict::AllowOnce, Verdict::AllowAlways]
    );
    let facts = shown.facts.iter();
    let facts: Vec<_> = facts.map(|it| (&*it.label, &*it.value)).collect();
    let asked = [
        ("Asked by", REAGENT),
        ("Address", "example.com"),
        (
            "Always allow covers",
            "Send GET requests to example.com over https",
        ),
        ("Always allow counts for", VERSIONS),
    ];
    assert_eq!(facts, asked);
    let ends = home.sanctum.store().now().0 + 5 * MINUTE_MS;
    assert_eq!((shown.signing, shown.deadline), (None, Some(ends)));
    // A line is not signed for.
    let signed = json!({ "card": card, "revision": 0, "verdict": "sign", "signed": "x" });
    assert!(home.settle(&me, raw(signed)).await.is_err());

    assert_eq!(home.owed(), 0);
    let settled = home.says(&me, card, "allow_once");
    assert_eq!(answer(settled.await)["settled"]["verdict"], "allow_once");
    assert_eq!(home.owed(), 1);
    // The first answer wins, and a later one is told what it was.
    let later = json!({ "card": card, "revision": 1, "verdict": "deny" });
    let later = home.settle(&me, raw(later)).await.unwrap_err();
    let later = later.refusal();
    assert_eq!(
        (later.class, later.reason.as_str()),
        (Class::Conflict, "card_settled")
    );
    assert!(later.message.contains("allowed once"), "{later}");
    // Allowed, once.
    assert!(matches!(home.checks(line(1)).await, Checked::Allowed(_)));
    assert_eq!(refused(home.checks(line(1)).await), "line_denied");

    let denied = asked_card(home.checks(line(2)).await);
    answer(home.says(&me, denied, "deny").await);
    assert_eq!(refused(home.checks(line(2)).await), "line_denied");

    // Allowed always: the same code is not asked again for the same host,
    // and other code is.
    let always = asked_card(home.checks(line(3)).await);
    answer(home.says(&me, always, "allow_always").await);
    for number in [3, 4, 5] {
        assert!(matches!(
            home.checks(line(number)).await,
            Checked::Allowed(_)
        ));
    }
    let stranger = http(run, person, 6, "other code");
    asked_card(home.checks(stranger).await);

    // Its asker ends, and what it still asked is withdrawn.
    let cards = home.sanctum.cards();
    let by = Actor::Run {
        id: run,
        principal: person,
    };
    let withdrawn = home.sanctum.store().write(Lane::Normal, move |tx| {
        cards.withdraw(tx, by, sanctum::cards::Withdrawal::AskerEnded)
    });
    withdrawn.await.unwrap();
    assert!(home.waiting(&me).await.is_empty());
    // Only a run or a turn asks.
    let mut person_asks = line(9);
    person_asks.by = Actor::Person(person);
    assert_eq!(
        refused(home.checks(person_asks).await),
        "line_without_asker"
    );
}

/// One request to where the test's credentials go.
fn to_example() -> Attach {
    Attach {
        line: Digest::of(b"the leave says which"),
        head: RequestHead {
            method: Method::Post,
            url: "https://api.example.com/v1/chat".to_owned(),
            headers: Vec::new(),
        },
        address: "203.0.113.7:443".parse().unwrap(),
        limits: SendLimits {
            request_bytes: 1_024,
            response_bytes: 1_024,
            timeout_ms: 1_000,
        },
        body: b"{}".to_vec(),
    }
}

#[tokio::test]
async fn a_credential_line_attaches_the_stored_key_through_the_teller() {
    let home = home();
    let me = home.alice().await;
    let (run, person) = (RunId::mint(1, [1; 10]), person_of(&me));
    let to = |host: &str| Destination {
        hosts: vec![HostPattern::parse(host).unwrap()],
        scheme: Scheme::Https,
        port: 443,
        methods: vec![Method::Post],
        paths: Vec::new(),
    };
    let line = |number, host: &str| Line {
        kind: LineKind::Credential {
            need: "openai".to_owned(),
            destination: to(host),
            placement: Placement::declared("authorization: Bearer {}"),
            to: To {
                method: Method::Post,
                host: host.to_owned(),
                path: "/v1/chat".to_owned(),
            },
        },
        ..http(run, person, number, "the reagent")
    };

    // No credential of this person fits yet.
    assert_eq!(
        refused(home.checks(line(1, "api.example.com")).await),
        "no_credential_fits"
    );
    home.stores(&me, a_key("OpenAI", "api_key", KEY, 1)).await;
    assert_eq!(
        refused(home.checks(line(1, "evil.example.com")).await),
        "no_credential_fits"
    );

    let card = asked_card(home.checks(line(1, "api.example.com")).await);
    let shown = home.card(&me, card).await;
    assert_eq!(shown.title, "Use a credential");
    let named = shown.facts.iter().find(|fact| fact.label == "Credential");
    assert_eq!(named.map(|fact| fact.value.as_str()), Some("OpenAI"));
    answer(home.says(&me, card, "allow_once").await);
    let Checked::Allowed(allowed) = home.checks(line(1, "api.example.com")).await else {
        panic!("it was allowed");
    };

    let head = Answer::Head {
        status: 200,
        headers: Vec::new(),
    };
    let _ = home.teller.clone().answers(Ok(head));
    let sent = sanctum::testing::custody::sends(home.sanctum.custody(), allowed, to_example())
        .await
        .unwrap();
    assert_eq!(sent.status, 200);
    let asked = home.teller.asked();
    let Some((
        Job::Send {
            binding, envelope, ..
        },
        body,
    )) = asked.last()
    else {
        panic!("a request was sent");
    };
    assert_eq!(
        (binding.entry.to_string(), binding.revision),
        (KEY.to_owned(), 1)
    );
    assert_eq!(
        (envelope.0.as_str(), body.as_slice()),
        (SEALED, b"{}".as_slice())
    );
}

#[tokio::test]
async fn a_credential_bound_to_less_than_a_manifest_asks_for_fits_what_it_covers() {
    let home = home();
    let me = home.alice().await;
    let (run, person) = (RunId::mint(1, [1; 10]), person_of(&me));
    // The manifest reads and writes anywhere at the host.
    let destination = Destination {
        hosts: vec![HostPattern::parse("api.example.com").unwrap()],
        scheme: Scheme::Https,
        port: 443,
        methods: vec![Method::Get, Method::Post],
        paths: Vec::new(),
    };
    let line = |number, method, path: &str| Line {
        kind: LineKind::Credential {
            need: "openai".to_owned(),
            destination: destination.clone(),
            placement: Placement::declared("authorization: Bearer {}"),
            to: To {
                method,
                host: "api.example.com".to_owned(),
                path: path.to_owned(),
            },
        },
        ..http(run, person, number, "the reagent")
    };
    // Its person's key only writes, and only under one path.
    let mut key = a_key("OpenAI", "api_key", KEY, 1);
    key["destination"]["paths"] = json!(["/v1"]);
    home.stores(&me, key).await;

    let card = asked_card(home.checks(line(1, Method::Post, "/v1/chat")).await);
    answer(home.says(&me, card, "allow_always").await);
    for (number, path) in [(1, "/v1/chat"), (2, "/v1/embeddings")] {
        let checked = home.checks(line(number, Method::Post, path)).await;
        assert!(matches!(checked, Checked::Allowed(_)), "{path}");
    }
    // What was always allowed is no more than the key covers.
    for (number, method, path) in [(3, Method::Get, "/v1/chat"), (4, Method::Post, "/v2/chat")] {
        assert_eq!(
            refused(home.checks(line(number, method, path)).await),
            "no_credential_fits"
        );
    }
    // What would fit is said by the kind of request too, and nothing of what
    // there is: the code that asked reads it.
    let get = |number| line(number, Method::Get, "/v1/chat");
    let mut elsewhere = get(6);
    let LineKind::Credential { destination, .. } = &mut elsewhere.kind else {
        unreachable!("it is one of a credential")
    };
    destination.port = 8443;
    for (line, at) in [
        (get(5), "api.example.com"),
        (elsewhere, "api.example.com:8443"),
    ] {
        let Checked::Refused(why) = home.checks(line).await else {
            panic!("a key that only writes was used to read")
        };
        let said = format!(
            "No credential you can use fits this request. It needs one for GET at {at}, sent as authorization: Bearer {{}}. Add one under Settings → Credentials, or replace yours there."
        );
        assert_eq!(why.message, said);
    }
}

#[tokio::test]
async fn a_card_is_redeemed_with_the_credential_it_showed_and_no_other() {
    let home = home();
    let me = home.alice().await;
    let (run, person) = (RunId::mint(1, [1; 10]), person_of(&me));
    let line = |number| Line {
        kind: LineKind::Credential {
            need: "openai".to_owned(),
            destination: Destination {
                hosts: vec![HostPattern::parse("api.example.com").unwrap()],
                scheme: Scheme::Https,
                port: 443,
                methods: vec![Method::Post],
                paths: Vec::new(),
            },
            placement: Placement::declared("authorization: Bearer {}"),
            to: To {
                method: Method::Post,
                host: "api.example.com".to_owned(),
                path: "/v1/chat".to_owned(),
            },
        },
        ..http(run, person, number, "the reagent")
    };
    home.stores(&me, a_key("Work", "api_key", KEY, 1)).await;
    let cards = [
        asked_card(home.checks(line(1)).await),
        asked_card(home.checks(line(2)).await),
    ];
    for card in cards {
        let shown = home.card(&me, card).await;
        let named = shown.facts.iter().rfind(|fact| fact.label == "Credential");
        assert_eq!(named.map(|fact| fact.value.as_str()), Some("Work"));
        answer(home.says(&me, card, "allow_once").await);
    }

    // Another that fits is stored before the first is used, under the very
    // name the manifest asks by, which a new question would choose.
    const OTHER: &str = "ent_01a09fee-045b-770b-b745-a62792bb8797";
    home.stores(&me, a_key("openai", "api_key", OTHER, 1)).await;
    let Checked::Allowed(allowed) = home.checks(line(1)).await else {
        panic!("it was allowed");
    };
    let head = Answer::Head {
        status: 200,
        headers: Vec::new(),
    };
    let _ = home.teller.clone().answers(Ok(head));
    sanctum::testing::custody::sends(home.sanctum.custody(), allowed, to_example())
        .await
        .unwrap();
    let asked = home.teller.asked();
    let Some((Job::Send { binding, .. }, _)) = asked.last() else {
        panic!("a request was sent");
    };
    assert_eq!(binding.entry.to_string(), KEY);

    // The one it showed goes there no more: what else would is not used.
    let mut narrowed = a_key("Work", "api_key", KEY, 2);
    narrowed["destination"]["paths"] = json!(["/v2"]);
    home.stores(&me, narrowed).await;
    assert_eq!(refused(home.checks(line(2)).await), "no_credential_fits");
    let new = asked_card(home.checks(line(3)).await);
    let shown = home.card(&me, new).await;
    let named = shown.facts.iter().rfind(|fact| fact.label == "Credential");
    assert_eq!(named.map(|fact| fact.value.as_str()), Some("openai"));
}

#[tokio::test]
async fn a_paired_chat_is_held_to_its_ceiling() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (_, code) = home.pairs(&me).await;
    let chat = home.redeems(&code).await.unwrap();

    // It reads its person's cards and answers them, and asks nothing else.
    assert_eq!(
        why(home.probe(&chat, raw(json!({}))).await),
        at(Class::Forbidden, "above_ceiling", Stage::May)
    );
    let (run, person) = (RunId::mint(1, [1; 10]), person_of(&me));
    let card = asked_card(home.checks(http(run, person, 1, "the reagent")).await);
    assert_eq!(home.card(&chat, card).await.verdicts, [Verdict::Deny]);
    assert_eq!(
        why(home.says(&chat, card, "allow_once").await),
        at(Class::Forbidden, "verdict_not_allowed_here", Stage::Handler)
    );
    assert!(home.says(&me, card, "allow_always").await.is_ok());
    let card = asked_card(home.checks(http(run, person, 2, "other code")).await);
    assert!(home.says(&chat, card, "deny").await.is_ok());

    // A confirmation is cancelled from a chat, and signed nowhere but in
    // the home's own pages.
    let confirm = asked(home.put(&me, raw(a_key("OpenAI", "api_key", KEY, 1))).await);
    let shown = home.card(&chat, confirm).await;
    assert_eq!(
        (shown.verdicts.as_slice(), shown.signing),
        ([Verdict::Cancel].as_slice(), None)
    );
    let signing = home.card(&me, confirm).await.signing.unwrap();
    let signed = json!({
        "card": confirm, "revision": 0, "verdict": "sign",
        "signed": alice().passkey_signs(&signing),
    });
    assert_eq!(
        why(home.settle(&chat, raw(signed)).await).0,
        Class::Forbidden
    );
    assert!(home.says(&chat, confirm, "cancel").await.is_ok());

    // Nobody else's card is there to answer.
    let nothing = json!({
        "card": CardId::mint(1, [3; 10]), "revision": 0, "verdict": "deny",
    });
    assert_eq!(
        why(home.settle(&chat, raw(nothing)).await),
        at(Class::NotFound, "card_not_found", Stage::Handler)
    );
}

#[tokio::test]
async fn a_call_whose_right_ended_as_it_ran_frees_its_key() {
    let home = home();
    let (first, token) = home.signs_in(&alice()).await.unwrap();
    let gate = home.sanctum.gate();
    let said = || keyed("once", json!({ "said": "hello" }));

    // The session ends while the call is being answered: the transaction it
    // enters refuses it, and it did nothing.
    let (people, store) = (home.sanctum.people(), home.sanctum.store().clone());
    let interrupted = gate.answer::<Probe>(
        &first,
        said(),
        move |call| {
            Box::pin(async move {
                people.sign_out(&token, ORIGIN).await?;
                store
                    .write(Lane::Normal, move |tx| call.enter(tx).map(drop))
                    .await
            })
        },
        sanctum::unrepeatable,
    );
    assert_eq!(
        why(interrupted.await),
        at(Class::Unauthenticated, "right_ended", Stage::Whose)
    );

    // Signed in again, the same call under the same key is made, and is not
    // answered with the ending of the first.
    let (again, _) = home.signs_in(&alice()).await.unwrap();
    assert!(home.probe(&again, said()).await.is_ok());
    // It holds its key from then on.
    assert_eq!(
        why(home.probe(&again, said()).await),
        at(Class::Conflict, "already_answered", Stage::Once)
    );
    assert_eq!(
        why(home
            .probe(&again, keyed("once", json!({ "said": "other" })))
            .await),
        at(Class::Conflict, "idempotency_key_reused", Stage::Once)
    );

    // A call that got into a transaction before its right ended did
    // something there. It is its owner's to answer for, and keeps its key.
    let (third, token) = home.signs_in(&alice()).await.unwrap();
    let (people, store) = (home.sanctum.people(), home.sanctum.store().clone());
    let partly = gate.answer::<Probe>(
        &third,
        keyed("partly", json!({})),
        move |call| {
            Box::pin(async move {
                let call = Arc::new(call);
                let first = call.clone();
                let entered = store.write(Lane::Normal, move |tx| first.enter(tx).map(drop));
                entered.await?;
                people.sign_out(&token, ORIGIN).await?;
                store
                    .write(Lane::Normal, move |tx| call.enter(tx).map(drop))
                    .await
            })
        },
        sanctum::unrepeatable,
    );
    let ended = at(Class::Unauthenticated, "right_ended", Stage::Whose);
    assert_eq!(why(partly.await), ended);
    assert_eq!(
        why(home.probe(&again, keyed("partly", json!({}))).await),
        ended
    );

    // A call its owner refused is refused so again, by whichever session.
    let no = Refusal::new(Class::Conflict, prima::Reason::new("not_now"), "Not now.");
    let refusing = |caller: &Caller| {
        let (gate, caller, no) = (gate.clone(), caller.clone(), no.clone());
        async move {
            let first =
                |_| -> BoxFuture<'static, Result<(), Refusal>> { Box::pin(async move { Err(no) }) };
            let key = keyed("refused", json!({}));
            why(gate
                .answer::<Probe>(&caller, key, first, sanctum::unrepeatable)
                .await)
        }
    };
    let owner = at(Class::Conflict, "not_now", Stage::Handler);
    assert_eq!(refusing(&again).await, owner);
    assert_eq!(
        why(home.probe(&again, keyed("refused", json!({}))).await),
        owner
    );
}

#[tokio::test]
async fn an_attempt_commits_only_while_its_owner_holds_it_open() {
    let home = home();
    let me = home.alice().await;
    let run = RunId::mint(1, [1; 10]);
    let attempt = |number: u64| {
        let attempt = Generation::new(number).unwrap();
        Caller::Run(RunClaim::new(run, attempt, person_of(&me), None))
    };
    home.open.runs.lock().unwrap().insert((run, 1));
    let gate = home.sanctum.gate();
    let admitted = gate
        .admit::<Probe>(&attempt(1), raw(json!({})))
        .await
        .unwrap();
    assert_eq!(admitted.execution(), attempt(1).execution());
    // Another attempt of the run was never the one that is open.
    let other = gate.admit::<Probe>(&attempt(2), raw(json!({}))).await;
    assert_eq!(other.map(drop).unwrap_err().class(), Class::Stale);

    // The run is taken over between the decision and the commit.
    *home.open.runs.lock().unwrap() = BTreeSet::from([(run, 2)]);
    let entered = home.sanctum.store().write(Lane::Normal, move |tx| {
        Ok::<_, Refusal>(admitted.enter(tx).map(drop))
    });
    let superseded = entered.await.unwrap().unwrap_err();
    assert_eq!(
        (superseded.class, superseded.reason.as_str()),
        (Class::Stale, "execution_superseded")
    );
    assert!(
        gate.admit::<Probe>(&attempt(2), raw(json!({})))
            .await
            .is_ok()
    );
    // Its rows are its own person's.
    let admitted = gate
        .admit::<Probe>(&attempt(2), raw(json!({})))
        .await
        .unwrap();
    let scope = home.sanctum.store().read(move |tx| {
        let grant = admitted.enter(tx)?;
        Ok::<_, Refusal>(tx.athanor(&grant).scope())
    });
    assert!(matches!(scope.await, Ok(prima::ScopeId::Athanor(_))));
}

/// Whether `claim` of `person` may go on by itself, started by `standing`.
async fn goes_on(
    home: &Home,
    person: PersonId,
    claim: Execution,
    standing: Option<StandingId>,
) -> Result<(), (Class, String)> {
    let sanctum = home.sanctum.clone();
    let entered = home.sanctum.store().write(Lane::Normal, move |tx| {
        let grant = sanctum.enter_execution(tx, person, claim, standing);
        Ok::<_, Refusal>(grant.map(|grant| tx.athanor(&grant).scope()))
    });
    match entered.await.unwrap() {
        Ok(scope) => {
            assert!(matches!(scope, prima::ScopeId::Athanor(_)));
            Ok(())
        }
        Err(why) => Err((why.class, why.reason.as_str().to_owned())),
    }
}

#[tokio::test]
async fn work_goes_on_after_the_session_that_started_it_has_ended() {
    let home = home();
    let (me, token) = home.signs_in(&alice()).await.unwrap();
    let person = person_of(&me);
    let run = RunId::mint(1, [1; 10]);
    let attempt = move |number| Execution::Run {
        run,
        attempt: Generation::new(number).unwrap(),
    };
    let stale = Err((Class::Stale, "execution_superseded".to_owned()));
    let ended = Err((Class::Unauthenticated, "right_ended".to_owned()));

    // Nobody holds it open yet.
    assert_eq!(goes_on(&home, person, attempt(1), None).await, stale);
    home.open.runs.lock().unwrap().insert((run, 1));
    assert_eq!(goes_on(&home, person, attempt(1), None).await, Ok(()));

    // The browser signs out. What it started goes on, and it does not.
    home.sanctum
        .people()
        .sign_out(&token, ORIGIN)
        .await
        .unwrap();
    assert_eq!(
        why(home.probe(&me, raw(json!({}))).await).0,
        Class::Unauthenticated
    );
    assert_eq!(goes_on(&home, person, attempt(1), None).await, Ok(()));

    // Another attempt of the run, another run, a step of a turn nobody
    // holds, and someone else's name on this very attempt.
    assert_eq!(goes_on(&home, person, attempt(2), None).await, stale);
    let other = Execution::Run {
        run: RunId::mint(1, [2; 10]),
        attempt: Generation::FIRST,
    };
    assert_eq!(goes_on(&home, person, other, None).await, stale);
    let step = Execution::Turn {
        turn: prima::TurnId::mint(1, [1; 10]),
        fence: Generation::FIRST,
    };
    assert_eq!(goes_on(&home, person, step, None).await, stale);
    let somebody = PersonId::mint(1, [7; 10]);
    assert_eq!(goes_on(&home, somebody, attempt(1), None).await, ended);

    // Taken over, the earlier attempt opens nothing more.
    *home.open.runs.lock().unwrap() = BTreeSet::from([(run, 2)]);
    assert_eq!(goes_on(&home, person, attempt(1), None).await, stale);
    assert_eq!(goes_on(&home, person, attempt(2), None).await, Ok(()));
    // No seat is found where nobody sits.
    let sanctum = home.sanctum.clone();
    let seat = home.sanctum.store().read(move |tx| {
        let nowhere = prima::SharedThreadId::mint(1, [1; 10]);
        let seat = sanctum.seat_execution(tx, person, attempt(2), None, nowhere);
        Ok::<_, Refusal>(seat.map(drop))
    });
    assert_eq!(seat.await.unwrap().unwrap_err().class, Class::NotFound);

    // The run ends, and nothing is left to go on.
    home.open.runs.lock().unwrap().clear();
    assert_eq!(goes_on(&home, person, attempt(2), None).await, stale);
}

#[tokio::test]
async fn work_goes_on_only_while_what_started_it_still_stands() {
    let home = home();
    let (me, token) = home.signs_in(&alice()).await.unwrap();
    let person = person_of(&me);
    let run = RunId::mint(1, [1; 10]);
    let claim = Execution::Run {
        run,
        attempt: Generation::FIRST,
    };
    home.open.runs.lock().unwrap().insert((run, 1));
    let ended = Err((Class::Unauthenticated, "right_ended".to_owned()));

    // Started by a chat: it goes on while the chat's standing acts.
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (waiting, _) = home.pairs(&me).await;
    assert_eq!(goes_on(&home, person, claim, Some(waiting)).await, ended);
    let (channel, code) = home.pairs(&me).await;
    home.redeems(&code).await.unwrap();
    assert_eq!(goes_on(&home, person, claim, Some(channel)).await, Ok(()));
    let nothing = StandingId::mint(1, [9; 10]);
    assert_eq!(goes_on(&home, person, claim, Some(nothing)).await, ended);

    let subject = RawSubject(serde_json::value::to_raw_value(&json!({})).unwrap().into());
    let (Paired { caller: chat, .. }, _) = home.wrote(&written("2")).await.unwrap();
    let opened = home.sanctum.gate().open::<SystemCards>(&chat, subject);
    let opened = opened.await.unwrap();
    assert!(!opened.revoked().is_cancelled());
    testing::stop(&home.sanctum, channel, false).await;
    assert_eq!(goes_on(&home, person, claim, Some(channel)).await, ended);
    testing::stop(&home.sanctum, channel, true).await;
    assert_eq!(goes_on(&home, person, claim, Some(channel)).await, ended);
    // Whoever sends the chat what it reads is told, and is shown no more.
    assert!(opened.revoked().is_cancelled());
    let read = home
        .sanctum
        .store()
        .read(move |tx| Ok::<_, Refusal>(opened.read(tx).map(|rows| rows.scope())));
    assert_eq!(
        read.await.unwrap().unwrap_err().class,
        Class::Unauthenticated
    );
    // What its person started themselves is none of the chat's.
    assert_eq!(goes_on(&home, person, claim, None).await, Ok(()));

    // A call admitted before the home let its person go enters nothing
    // after, and neither does their work.
    let admitted = home.sanctum.gate().admit::<Probe>(&me, raw(json!({})));
    let admitted = admitted.await.unwrap();
    testing::deny(&home.sanctum, person).await;
    let entered = home.sanctum.store().write(Lane::Normal, move |tx| {
        Ok::<_, Refusal>(admitted.enter(tx).map(drop))
    });
    assert_eq!(
        entered.await.unwrap().unwrap_err().reason.as_str(),
        "right_ended"
    );
    assert_eq!(goes_on(&home, person, claim, None).await, ended);
    let people = home.sanctum.people();
    let session = people.session(&token, ORIGIN, Ingress::Loopback);
    assert_eq!(
        session.await.map(drop).unwrap_err().class,
        Class::Unauthenticated
    );
    assert_eq!(
        why(home.probe(&me, raw(json!({}))).await).0,
        Class::Unauthenticated
    );
}

/// Whether `admitted` gets to its person's rows, or the reason it does not.
async fn enters<O: Operation<Args = ProbeArgs>>(
    home: &Home,
    admitted: &Arc<Admitted<O>>,
) -> Result<(), String> {
    let admitted = admitted.clone();
    let entered = home.sanctum.store().write(Lane::Normal, move |tx| {
        Ok::<_, Refusal>(admitted.enter(tx).map(drop))
    });
    let entered = entered.await.unwrap();
    entered.map_err(|why| why.reason.as_str().to_owned())
}

/// What `claim` says it is asks for `O` by name while the chat that started
/// it is paired, though the chat itself may not, and not after.
async fn asks_while_its_chat_is_paired<O: Operation<Args = ProbeArgs, Answer = ()>>(
    home: &Home,
    me: &Caller,
    claim: impl Fn(Option<StandingId>) -> Caller,
) {
    let gate = home.sanctum.gate();
    let ask = async |caller: &Caller| gate.dispatch(caller, O::NAME, raw(json!({}))).await;
    let (channel, code) = home.pairs(me).await;
    let started = claim(Some(channel));
    // A chat that is not paired yet has started nothing.
    let gone = at(Class::Unauthenticated, "not_signed_in", Stage::Whose);
    assert_eq!(why(ask(&started).await), gone);
    let chat = home.redeems(&code).await.unwrap();
    assert_eq!(
        why(ask(&chat).await),
        at(Class::Forbidden, "above_ceiling", Stage::May)
    );
    assert!(ask(&started).await.is_ok());
    let admitted = gate.admit::<O>(&started, raw(json!({}))).await.unwrap();
    let admitted = Arc::new(admitted);
    assert_eq!(enters(home, &admitted).await, Ok(()));

    testing::stop(&home.sanctum, channel, true).await;
    assert_eq!(why(ask(&started).await), gone);
    assert_eq!(enters(home, &admitted).await, Err("right_ended".to_owned()));
    // What its person started themselves is none of the chat's.
    assert!(ask(&claim(None)).await.is_ok());
}

#[tokio::test]
async fn what_a_chat_started_asks_only_while_the_chat_is_paired() {
    let home = home();
    let me = home.alice().await;
    let (person, first) = (person_of(&me), Generation::FIRST);
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;

    let turn = TurnId::mint(1, [1; 10]);
    home.open.turns.lock().unwrap().insert((turn, 1));
    let step = |standing| Caller::Turn(TurnClaim::new(turn, first, person, standing));
    asks_while_its_chat_is_paired::<Start>(&home, &me, step).await;

    let run = RunId::mint(1, [1; 10]);
    home.open.runs.lock().unwrap().insert((run, 1));
    let attempt = |standing| Caller::Run(RunClaim::new(run, first, person, standing));
    asks_while_its_chat_is_paired::<Probe>(&home, &me, attempt).await;
}

#[tokio::test]
async fn whoever_waits_for_work_is_told_once_it_may_go_on_no_more() {
    let home = home();
    let (me, token) = home.signs_in(&alice()).await.unwrap();
    let person = person_of(&me);
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let mut chats = Vec::new();
    for chat in ["chat-1", "chat-2", "chat-3"] {
        let (channel, code) = home.pairs(&me).await;
        let from = Written {
            chat: chat.to_owned(),
            user: format!("user of {chat}"),
            ..written("1")
        };
        home.redeems_in(&from, &code).await.unwrap();
        chats.push(channel);
    }
    // Each is there to be ended by itself.
    assert_eq!(
        BTreeSet::from_iter(home.carried().await),
        chats.iter().map(|channel| (*channel, true)).collect()
    );
    let watch = |via| home.sanctum.watch_execution(person, via);
    let started_by = [None, Some(chats[0]), Some(chats[1]), Some(chats[2])];
    let watched = started_by.map(watch);

    // The browser signs out, and what was started in it goes on.
    let people = home.sanctum.people();
    people.sign_out(&token, ORIGIN).await.unwrap();
    assert!(me.session().unwrap().revoked().is_cancelled());
    assert_eq!(cancelled(&watched), [false; 4]);

    // A chat is let go, or paused: what it started ends, and nothing else.
    testing::stop(&home.sanctum, chats[0], true).await;
    assert_eq!(cancelled(&watched), [false, true, false, false]);
    testing::stop(&home.sanctum, chats[1], false).await;
    assert_eq!(cancelled(&watched), [false, true, true, false]);

    // The home lets the person in no more: all that is theirs ends.
    testing::deny(&home.sanctum, person).await;
    assert_eq!(cancelled(&watched), [true; 4]);
    // Whoever comes to wait only now is told by the rows.
    let run = RunId::mint(1, [1; 10]);
    home.open.runs.lock().unwrap().insert((run, 1));
    let claim = Execution::Run {
        run,
        attempt: Generation::FIRST,
    };
    for via in started_by {
        assert!(!watch(via).is_cancelled());
        let ended = Err((Class::Unauthenticated, "right_ended".to_owned()));
        assert_eq!(goes_on(&home, person, claim, via).await, ended);
    }
}

/// Which of `watched` are cancelled.
fn cancelled<const N: usize>(watched: &[Token; N]) -> [bool; N] {
    watched.each_ref().map(Token::is_cancelled)
}

#[tokio::test]
async fn whoever_waits_is_told_though_nobody_waits_for_the_change_itself() {
    for change in ["deny", "archive", "pause", "revoke"] {
        let home = home_in_a_file();
        let me = home.alice().await;
        let person = person_of(&me);
        home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
            .await;
        let (channel, code) = home.pairs(&me).await;
        home.redeems(&code).await.unwrap();
        let run = RunId::mint(1, [1; 10]);
        home.open.runs.lock().unwrap().insert((run, 1));
        let claim = Execution::Run {
            run,
            attempt: Generation::FIRST,
        };
        let started_by = [None, Some(channel)];
        let watched = started_by.map(|via| home.sanctum.watch_execution(person, via));

        // Whoever asked for it goes away while it waits for the writer.
        let (release, busy) = home.keeps_the_writer().await;
        let sanctum = &home.sanctum;
        let mut asked: Pin<Box<dyn Future<Output = ()> + '_>> = match change {
            "deny" => Box::pin(testing::deny(sanctum, person)),
            "archive" => Box::pin(testing::archive(sanctum, person)),
            _ => Box::pin(testing::stop(sanctum, channel, change == "revoke")),
        };
        assert!(ready(asked.as_mut()).is_none());
        drop(asked);
        assert_eq!(cancelled(&watched), [false, false], "{change}");
        release.send(()).unwrap();
        busy.await.unwrap();

        // It is written all the same, and what is asked next comes after it.
        let ended = Err((Class::Unauthenticated, "right_ended".to_owned()));
        assert_eq!(goes_on(&home, person, claim, Some(channel)).await, ended);
        let all = ["deny", "archive"].contains(&change);
        assert_eq!(cancelled(&watched), [all, true], "{change}");
        assert_eq!(goes_on(&home, person, claim, None).await.is_err(), all);
    }
}

#[tokio::test]
async fn a_gate_that_lets_everyone_in_tells_whoever_waits_of_every_right_that_ends() {
    let rights = Rights::default();
    let gate = AllowGate {
        rights: rights.clone(),
        ..AllowGate::default()
    };
    let sanctum = gate.sanctum(Parts::default());
    let [me, other, _] = testing::people().seated;
    let [chat, paused] = [1, 2].map(|n| StandingId::mint(1, [n; 10]));
    let watch = || {
        let started = [
            (me, None),
            (me, Some(chat)),
            (me, Some(paused)),
            (other, None),
        ];
        started.map(|(person, via)| sanctum.watch_execution(person, via))
    };
    let watched = watch();
    testing::stop(&sanctum, paused, false).await;
    assert_eq!(cancelled(&watched), [false, false, true, false]);
    testing::stop(&sanctum, chat, true).await;
    assert_eq!(cancelled(&watched), [false, true, true, false]);
    testing::archive(&sanctum, me).await;
    assert_eq!(cancelled(&watched), [true, true, true, false]);

    let watched = watch();
    testing::deny(&sanctum, me).await;
    assert_eq!(cancelled(&watched), [true, true, true, false]);
    let watched = watch();
    rights.deny(me);
    assert_eq!(cancelled(&watched), [true, true, true, false]);
}

#[tokio::test]
async fn work_that_goes_on_keeps_a_seat_only_while_its_person_sits_there() {
    let (rights, fences) = (Rights::default(), testing::Fences::default());
    let gate = AllowGate {
        rights: rights.clone(),
        ..AllowGate::default()
    };
    let sanctum = Arc::new(gate.sanctum(Parts {
        fences: Arc::new(fences.clone()),
        ..Parts::default()
    }));
    let people = testing::people();
    let (me, thread) = (people.seated[0], people.thread);
    let claim = Execution::Turn {
        turn: prima::TurnId::mint(1, [1; 10]),
        fence: Generation::FIRST,
    };
    let seat = |person: PersonId| {
        let held = sanctum.clone();
        let seated = sanctum.store().read(move |tx| {
            let seat = held.seat_execution(tx, person, claim, None, thread);
            Ok::<_, Refusal>(seat.map(|seat| (seat.person(), seat.thread())))
        });
        async move { seated.await.unwrap().map_err(|why| why.class) }
    };

    assert_eq!(seat(me).await, Err(Class::Stale));
    fences.open(me, claim);
    assert_eq!(seat(me).await, Ok((me, thread)));
    // The step is its own person's and nobody else's.
    assert_eq!(seat(people.seated[1]).await, Err(Class::Stale));

    rights.unseat(me, thread);
    assert_eq!(seat(me).await, Err(Class::NotFound));
    rights.seat_again(me, thread);
    assert_eq!(seat(me).await, Ok((me, thread)));

    fences.end(me, claim);
    assert_eq!(seat(me).await, Err(Class::Stale));
    fences.open(me, claim);
    rights.deny(me);
    assert_eq!(seat(me).await, Err(Class::Unauthenticated));

    // An administrator sits nowhere, whatever work of theirs goes on.
    fences.open(people.administrator, claim);
    assert_eq!(seat(people.administrator).await, Err(Class::NotFound));
}

#[tokio::test]
async fn a_key_its_account_removed_signs_nobody_in_and_keeps_nobody_in() {
    let home = home();
    let (me, token) = home.signs_in(&alice()).await.unwrap();
    let own = me.session().unwrap().clone();
    let args = a_key("OpenAI", "api_key", KEY, 1);
    let card = asked(home.put(&me, raw(args.clone())).await);
    let signing = home.card(&me, card).await.signing.unwrap();

    // Her device removes her passkey, and the home reads the log again when
    // it next believes a signature of hers.
    let alice = alice();
    home.directory
        .serve(&alice.identifier, alice.without_its_passkey());
    let by_passkey = json!({
        "card": card, "revision": 0, "verdict": "sign",
        "signed": alice.passkey_signs(&signing),
    });
    assert_eq!(
        why(home.settle(&me, raw(by_passkey)).await).0,
        Class::Unauthenticated
    );
    // The session that passkey opened ended with that reading.
    assert!(own.revoked().is_cancelled());
    let people = home.sanctum.people();
    let session = people.session(&token, ORIGIN, Ingress::Loopback).await;
    assert_eq!(session.map(drop).unwrap_err().class, Class::Unauthenticated);
    assert_eq!(
        why(home.probe(&me, raw(json!({}))).await).0,
        Class::Unauthenticated
    );
    // And it signs nobody in again.
    let again = home.signs_in(&alice).await.map(drop).unwrap_err();
    assert_eq!(again.reason.as_str(), "signature_refused");
}

#[tokio::test]
async fn a_log_that_lost_entries_or_goes_another_way_is_not_believed() {
    let home = home();
    let mut alice = alice();
    alice.log = alice.recovered();
    home.directory.serve(&alice.identifier, alice.log.clone());
    home.signs_in(&alice).await.unwrap();
    let refused = |log: Vec<String>| {
        home.directory.serve(&alice.identifier, log);
        let signed_in = home.signs_in(&alice);
        async move { signed_in.await.map(drop).unwrap_err().reason }
    };
    // Shorter than what the home read before: her passkey is in it, and it
    // is refused all the same.
    let shorter = alice.log[..2].to_vec();
    assert_eq!(
        refused(shorter.clone()).await.as_str(),
        "account_unfollowed"
    );
    // As long, with another entry where the last one was.
    let mut forked = shorter;
    forked.push(alice.without_its_passkey().pop().unwrap());
    assert_eq!(refused(forked).await.as_str(), "account_unfollowed");
    // The log it read, and the same log grown, are believed.
    home.directory.serve(&alice.identifier, alice.log.clone());
    assert!(home.signs_in(&alice).await.is_ok());
}

#[tokio::test]
async fn a_log_that_comes_in_pages_is_read_whole() {
    let alice = alice();
    for most in 1..=alice.log.len() {
        let directory = Directory::holding(&[&alice]).in_pages_of(most);
        let home = home_with(None, directory, &[]);
        // From its first entry, and again from the last one the home read.
        for _ in 0..2 {
            assert!(home.signs_in(&alice).await.is_ok(), "{most} at a time");
        }
    }
}

/// How often whoever waits on a future was woken.
#[derive(Default)]
struct Woken(std::sync::atomic::AtomicUsize);

impl std::task::Wake for Woken {
    fn wake(self: Arc<Self>) {
        self.0.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    }
}

/// How far apart the places are of what a person is told wherever they are.
const APART: u64 = 1 << 20;

#[tokio::test]
async fn every_change_to_a_card_is_read_in_its_order_from_any_earlier_place() {
    let home = home();
    let me = home.alice().await;
    let (run, person) = (RunId::mint(1, [1; 10]), person_of(&me));
    let first = asked_card(home.checks(http(run, person, 1, "the reagent")).await);
    let second = asked(home.put(&me, raw(a_key("OpenAI", "api_key", KEY, 1))).await);
    answer(home.says(&me, first, "allow_once").await);
    answer(home.says(&me, second, "cancel").await);
    assert!(matches!(
        home.checks(http(run, person, 1, "the reagent")).await,
        Checked::Allowed(_)
    ));

    let read = |place: u64| {
        let home = &home;
        let me = &me;
        async move {
            let mut cards = home.cards_after(me, Some(place)).await;
            let mut changes = Vec::new();
            while let Some(Some(event)) = ready(cards.next()) {
                let Card {
                    card,
                    revision,
                    state,
                    verdict,
                    ..
                } = event.data.clone();
                assert!(event.data.verdicts.is_empty() && event.data.signing.is_none());
                changes.push((event.seq.0, card, revision, state, verdict));
            }
            changes
        }
    };
    // Each card was raised, then answered, and one was used: five changes,
    // none of them in the place of another.
    let all = [
        (APART, first, 0, CardState::Open, None),
        (2 * APART, second, 0, CardState::Open, None),
        (
            3 * APART,
            first,
            1,
            CardState::Settled,
            Some(Verdict::AllowOnce),
        ),
        (
            4 * APART,
            second,
            1,
            CardState::Settled,
            Some(Verdict::Cancel),
        ),
        (
            5 * APART,
            first,
            2,
            CardState::Settled,
            Some(Verdict::AllowOnce),
        ),
    ];
    assert_eq!(read(0).await, all);
    assert_eq!(read(2 * APART).await, all[2..]);
    assert_eq!(read(5 * APART).await, []);
    // Nothing waits any more for one who asks from no place.
    assert!(home.waiting(&me).await.is_empty());
}

#[tokio::test(start_paused = true)]
async fn a_card_that_waits_out_its_time_ends_for_whoever_watches_and_whoever_asked() {
    let home = home();
    let me = home.alice().await;
    let mut shown = home.cards(&me).await;
    let card = asked(home.put(&me, raw(a_key("OpenAI", "api_key", KEY, 1))).await);
    let raised = ready(shown.next()).unwrap().unwrap();
    assert_eq!(
        (raised.data.card, raised.data.state),
        (card, CardState::Open)
    );

    // Whoever watches waits, and is woken when the card's time is up.
    let woken = Arc::new(Woken::default());
    let waker = Waker::from(woken.clone());
    {
        let mut next = pin!(shown.next());
        assert!(
            next.as_mut()
                .poll(&mut Context::from_waker(&waker))
                .is_pending()
        );
        home.clock.advance_ms(5 * MINUTE_MS);
        tokio::time::advance(std::time::Duration::from_millis(5 * MINUTE_MS)).await;
        assert_eq!(woken.0.load(std::sync::atomic::Ordering::Relaxed), 1);
        let Poll::Ready(Some(expired)) = next.as_mut().poll(&mut Context::from_waker(&waker))
        else {
            panic!("the card's end is told");
        };
        assert_eq!(
            (expired.data.card, expired.data.state, expired.seq.0),
            (card, CardState::Expired, raised.seq.0 + APART)
        );
        assert!(expired.data.verdicts.is_empty() && expired.data.signing.is_none());
    }
    // Whoever asked is owed the end, once.
    assert_eq!(home.owed(), 1);
    assert!(ready(shown.next()).is_none());
    assert_eq!(home.owed(), 1);

    // A card nobody watched is not shown waiting to whoever comes after
    // its time: it ends as they look.
    let unwatched = asked(home.put(&me, raw(a_key("Other", "api_key", KEY, 1))).await);
    home.clock.advance_ms(5 * MINUTE_MS);
    assert!(home.waiting(&me).await.is_empty());
    assert_eq!(home.owed(), 2);
    let mut history = home.cards_after(&me, Some(raised.seq.0 + APART)).await;
    let mut states = Vec::new();
    while let Some(Some(event)) = ready(history.next()) {
        states.push((event.data.card, event.data.state));
    }
    assert_eq!(
        states,
        [
            (unwatched, CardState::Open),
            (unwatched, CardState::Expired)
        ]
    );
}

/// What a reader is told of one change: its place, its card, the state it
/// shows, what may be answered, and whether there is anything to sign.
type Told = (u64, CardId, CardState, Vec<Verdict>, bool);

fn told(event: Option<Option<Event<Card>>>) -> Told {
    let event = event
        .expect("a change is ready")
        .expect("the stream goes on");
    let Card {
        card,
        state,
        verdicts,
        signing,
        ..
    } = event.data;
    (event.seq.0, card, state, verdicts, signing.is_some())
}

/// Two confirmations that wait, and the cards of whoever watches them, with
/// the first already read.
async fn two_waiting(home: &Home, me: &Caller) -> (CardId, CardId, Source<Event<Card>>) {
    let first = asked(home.put(me, raw(a_key("One", "api_key", KEY, 1))).await);
    let second = asked(home.put(me, raw(a_key("Two", "api_key", KEY, 1))).await);
    let mut shown = home.cards(me).await;
    let may = vec![Verdict::Cancel, Verdict::Sign];
    assert_eq!(
        told(ready(shown.next())),
        (APART, first, CardState::Open, may, true)
    );
    (first, second, shown)
}

#[tokio::test]
async fn a_card_whose_time_ran_out_before_it_was_handed_over_offers_nothing() {
    let home = home();
    let me = home.alice().await;
    let (first, second, mut shown) = two_waiting(&home, &me).await;

    // Both run out of time between one reading and the next.
    home.clock.advance_ms(5 * MINUTE_MS);
    assert_eq!(home.owed(), 0);
    // The second is told in its place, as it was, with nothing to answer
    // and nothing to sign. Both ends were kept and owed before it was.
    assert_eq!(
        told(ready(shown.next())),
        (2 * APART, second, CardState::Open, Vec::new(), false)
    );
    assert_eq!(home.owed(), 2);
    // Each end follows as a change of its own, in the order they were made.
    assert_eq!(
        told(ready(shown.next())),
        (3 * APART, first, CardState::Expired, Vec::new(), false)
    );
    assert_eq!(
        told(ready(shown.next())),
        (4 * APART, second, CardState::Expired, Vec::new(), false)
    );
    assert!(ready(shown.next()).is_none());
    assert_eq!(home.owed(), 2);
}

#[tokio::test]
async fn a_card_that_was_answered_before_it_was_handed_over_offers_nothing() {
    let home = home();
    let me = home.alice().await;
    let (first, second, mut shown) = two_waiting(&home, &me).await;

    // The second is cancelled between one reading and the next.
    answer(home.says(&me, second, "cancel").await);
    assert_eq!(
        told(ready(shown.next())),
        (2 * APART, second, CardState::Open, Vec::new(), false)
    );
    assert_eq!(
        told(ready(shown.next())),
        (3 * APART, second, CardState::Settled, Vec::new(), false)
    );
    assert!(ready(shown.next()).is_none());
    // The first still waits, and whoever comes now is shown it alone.
    let waiting = home.waiting(&me).await;
    assert_eq!(waiting.len(), 1);
    assert_eq!(
        (waiting[0].card, waiting[0].verdicts.as_slice()),
        (first, [Verdict::Cancel, Verdict::Sign].as_slice())
    );
    assert!(waiting[0].signing.is_some());
}

#[tokio::test]
async fn nothing_a_home_keeps_in_its_file_says_a_secret() {
    let home = home_in_a_file();
    let (me, token) = home.signs_in(&alice()).await.unwrap();
    // Only the hash of a session's token is kept.
    let token = token.expose_secret().clone();
    assert!(home.keeps(&Digest::of(token.as_bytes()).to_string()));
    assert!(!home.keeps(&token));

    // A credential is kept as the teller sealed it, and as nothing it was
    // sealed from.
    home.stores(&me, a_key("OpenAI", "api_key", KEY, 1)).await;
    assert!(home.keeps(SEALED));
    assert!(home.keeps("api.example.com"));
    assert!(!home.keeps(&"c".repeat(40)));
    assert!(!home.keeps(&"e".repeat(87)));

    // A pairing code is with its person alone: the home has its hash.
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (_, code) = home.pairs(&me).await;
    assert!(home.keeps(&Digest::of(code.as_bytes()).to_string()));
    assert!(!home.keeps(&code));
    // What was asked of the Gate is written by its digest and its size.
    let written = testing::decided(&home.sanctum).await;
    assert!(written.iter().any(|it| it.named == "channel.pair"));
}

#[tokio::test]
async fn an_athanor_that_is_archived_is_entered_by_nothing() {
    let home = home();
    let me = home.alice().await;
    let person = person_of(&me);
    let run = RunId::mint(1, [1; 10]);
    let claim = Execution::Run {
        run,
        attempt: Generation::FIRST,
    };
    home.open.runs.lock().unwrap().insert((run, 1));
    assert_eq!(goes_on(&home, person, claim, None).await, Ok(()));
    let admitted = home.sanctum.gate().admit::<Probe>(&me, raw(json!({})));
    let admitted = admitted.await.unwrap();

    let by_a_chat = Some(StandingId::mint(1, [1; 10]));
    let watched = [None, by_a_chat].map(|via| home.sanctum.watch_execution(person, via));
    testing::archive(&home.sanctum, person).await;
    // Whoever waits for their work is told, whatever started it.
    assert_eq!(cancelled(&watched), [true, true]);

    let ended = Err((Class::Unauthenticated, "right_ended".to_owned()));
    assert_eq!(goes_on(&home, person, claim, None).await, ended);
    let entered = home.sanctum.store().write(Lane::Normal, move |tx| {
        Ok::<_, Refusal>(admitted.enter(tx).map(drop))
    });
    assert_eq!(
        entered.await.unwrap().unwrap_err().reason.as_str(),
        "right_ended"
    );
    assert_eq!(
        why(home.probe(&me, raw(json!({}))).await).0,
        Class::Unauthenticated
    );
}

#[tokio::test]
async fn a_read_that_is_not_recorded_waits_for_no_writer() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let hello = Answer::Hello {
        v: VERSION.to_owned(),
        floor: None,
        intake: IntakeKey {
            kid: "intake-1".to_owned(),
            public_key: "p".repeat(87),
        },
    };
    let _ = home.teller.clone().answers(Ok(hello));

    // The home's one writer is kept at work, and stays so.
    let (release, busy) = home.keeps_the_writer().await;

    // A read the catalog does not record is answered all the same: it
    // writes nothing, and waits for nobody who does.
    let (owner, gate) = (home.sanctum.clone(), home.sanctum.gate());
    let intake = gate.answer::<VaultIntake>(
        &me,
        raw(json!({})),
        move |call| Box::pin(async move { owner.intake(call).await }),
        sanctum::unrepeatable,
    );
    let intake = tokio::time::timeout(std::time::Duration::from_secs(30), intake);
    let intake = answer(intake.await.expect("it waits for no writer"));
    assert_eq!(intake["intake"]["kid"], "intake-1");
    // A call that is recorded does wait for it.
    let recorded = home.probe(&me, raw(json!({})));
    let waits = tokio::time::timeout(std::time::Duration::from_millis(200), recorded);
    assert!(waits.await.is_err());

    release.send(()).unwrap();
    busy.await.unwrap();
}

/// While storage is depleted a card is denied or cancelled, and nothing that
/// would take more on settles: what waits offers no more, and a yes that
/// is sent all the same is refused as anything is that needs room.
#[tokio::test]
async fn a_depleted_home_takes_a_denial_and_a_cancellation_and_no_yes() {
    let home = home();
    let me = home.alice().await;
    let (run, person) = (RunId::mint(1, [1; 10]), person_of(&me));
    let line = asked_card(home.checks(http(run, person, 1, "the reagent")).await);
    let other = asked_card(home.checks(http(run, person, 2, "the reagent")).await);
    let change = asked(home.put(&me, raw(a_key("OpenAI", "api_key", KEY, 1))).await);
    let shown = home.card(&me, change).await;
    let signed = alice().passkey_signs(shown.signing.as_deref().unwrap());
    assert_eq!(shown.verdicts, [Verdict::Cancel, Verdict::Sign]);

    let store = home.sanctum.store();
    home.clock.leave_free(0);
    arca::testkit::look_at_disk(store);
    assert_eq!(store.reserve(), arca::ReserveState::Depleted);

    assert_eq!(home.card(&me, line).await.verdicts, [Verdict::Deny]);
    let waits = home.card(&me, change).await;
    assert_eq!(
        (waits.verdicts, waits.signing),
        (vec![Verdict::Cancel], None)
    );
    let no_room = at(Class::Unavailable, "storage_depleted", Stage::Handler);
    for verdict in ["allow_once", "allow_always"] {
        assert_eq!(why(home.says(&me, line, verdict).await), no_room);
    }
    // Storing a credential takes authority on, so its signature waits too.
    let sign = json!({
        "card": change, "revision": shown.revision, "verdict": "sign", "signed": signed,
    });
    assert_eq!(why(home.settle(&me, raw(sign.clone())).await), no_room);
    // No surface gives a verdict of another card's, depleted or not.
    let not_here = at(Class::Forbidden, "verdict_not_allowed_here", Stage::Handler);
    assert_eq!(why(home.says(&me, line, "cancel").await), not_here);
    assert_eq!(home.owed(), 0);

    answer(home.says(&me, line, "deny").await);
    answer(home.says(&me, change, "cancel").await);
    assert_eq!(home.owed(), 2);

    // With room again a yes is taken as it was before.
    home.clock.leave_free(4 * arca::testkit::MARK);
    arca::testkit::look_at_disk(store);
    assert_eq!(store.reserve(), arca::ReserveState::Ok);
    let offered = home.card(&me, other).await.verdicts;
    assert_eq!(
        offered,
        [Verdict::Deny, Verdict::AllowOnce, Verdict::AllowAlways]
    );
    answer(home.says(&me, other, "allow_once").await);
}

/// What a secret is bound to is on the card its person signs: the digest
/// the teller is handed with it, and another for another revision.
#[tokio::test]
async fn a_credentials_card_shows_what_its_secret_is_bound_to() {
    let home = home();
    let me = home.alice().await;
    let bound = |card: &Card| {
        let facts = card.facts.iter();
        let fact =
            facts.filter(|fact| fact.label == "Fingerprint of what this credential is limited to");
        let said: Vec<_> = fact.map(|fact| fact.value.clone()).collect();
        assert_eq!(said.len(), 1, "{:?}", card.facts);
        said[0].clone()
    };
    let args = a_key("OpenAI", "api_key", KEY, 1);
    let first = asked(home.put(&me, raw(args.clone())).await);
    let shown = bound(&home.card(&me, first).await);
    answer(home.signs(&me, &alice(), first).await);
    home.seals();
    answer(home.put(&me, with(first, args)).await);
    let sealed = home
        .teller
        .asked()
        .into_iter()
        .find_map(|(job, _)| match job {
            Job::Seal { binding, .. } => Some(binding.digest().unwrap().to_string()),
            _ => None,
        });
    assert_eq!(sealed, Some(shown.clone()));

    let again = asked(home.put(&me, raw(a_key("OpenAI", "api_key", KEY, 2))).await);
    assert_ne!(bound(&home.card(&me, again).await), shown);
    // And another where it may be sent to more.
    answer(home.says(&me, again, "cancel").await);
    let mut wider = a_key("OpenAI", "api_key", KEY, 2);
    wider["destination"]["methods"] = json!(["POST", "GET"]);
    let wider = asked(home.put(&me, raw(wider)).await);
    assert_ne!(bound(&home.card(&me, wider).await), shown);
}

/// Whoever claims work for a standing holds it in that transaction: live
/// there, with its person and the most it does, or refused.
#[tokio::test]
async fn a_standing_is_held_only_while_it_acts() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (channel, code) = home.pairs(&me).await;
    let held = |home: &Home| {
        let standings = home.sanctum.standings();
        let store = home.sanctum.store().clone();
        async move {
            let held = store.write(Lane::Normal, move |tx| {
                let live = standings.hold(tx, channel)?;
                // What it is handed opens its person's own rows.
                let own = ScopedRead::scope(&arca::Tx::read_athanor(tx, live.grant()));
                Ok::<_, Refusal>((live.person(), live.kind(), own))
            });
            held.await.map_err(|why| why.class)
        }
    };
    // One whose chat has not sent its code acts for nobody yet.
    assert_eq!(held(&home).await, Err(Class::Unauthenticated));
    home.redeems(&code).await.unwrap();
    let (person, kind, own) = held(&home).await.unwrap();
    assert_eq!(person, person_of(&me));
    assert!(matches!(own, prima::ScopeId::Athanor(_)), "{own:?}");
    assert_eq!(kind, sanctum::authority::StandingKind::Channel);

    testing::stop(&home.sanctum, channel, false).await;
    assert_eq!(held(&home).await, Err(Class::Unauthenticated));
    let nobodys = StandingId::mint(1, [9; 10]);
    let standings = home.sanctum.standings();
    let none = home.sanctum.store().write(Lane::Normal, move |tx| {
        standings.hold(tx, nobodys).map(|live| live.person())
    });
    assert_eq!(
        none.await.map_err(|why| why.class),
        Err(Class::Unauthenticated)
    );
}

/// A card nobody watches is left for its person in the transaction that
/// ends what asked: it waits for them with no time to wait out, and is
/// answered as any other but for the run that is over alone.
#[tokio::test]
async fn a_card_that_is_left_waits_for_its_person() {
    let home = home();
    let me = home.alice().await;
    let (run, person) = (RunId::mint(1, [1; 10]), person_of(&me));
    let card = asked_card(home.checks(http(run, person, 1, "the reagent")).await);
    let before = home.card(&me, card).await;
    assert_eq!(before.state, CardState::Open);

    let leaves = |home: &Home, card| {
        let cards = home.sanctum.cards();
        let store = home.sanctum.store().clone();
        async move {
            let left = store.write(Lane::Normal, move |tx| cards.leave(tx, card));
            left.await
        }
    };
    leaves(&home, card).await.unwrap();
    let left = home.card(&me, card).await;
    assert_eq!((left.state, left.deadline), (CardState::Left, None));
    assert_eq!(left.revision, before.revision + 1);
    assert_eq!(left.verdicts, [Verdict::Deny, Verdict::AllowAlways]);
    // Nobody is owed anything yet, and leaving it again changes nothing.
    leaves(&home, card).await.unwrap();
    leaves(&home, CardId::mint(1, [9; 10])).await.unwrap();
    assert_eq!(home.card(&me, card).await.revision, left.revision);
    assert_eq!(home.owed(), 0);
    // For as long as its person may answer anything, it waits.
    home.clock.advance_ms(50 * MINUTE_MS);
    assert_eq!(home.card(&me, card).await.state, CardState::Left);
    answer(home.says(&me, card, "allow_always").await);
    assert_eq!(home.owed(), 1);
    // One that was answered is not left: it waits no more.
    leaves(&home, card).await.unwrap();
    assert!(home.waiting(&me).await.is_empty());
    assert_eq!(home.owed(), 1);
}

/// A home whose storage is depleted still takes what only takes authority
/// away, start to end: the change is asked for, its card is signed and
/// believed against the account as its directory has it now, and the call
/// is made. A change that takes authority on is not asked for there.
#[tokio::test]
async fn a_depleted_home_asks_for_signs_and_makes_a_change_that_takes_authority_away() {
    // Whether its directory answers or not: where it does, the home keeps
    // its reading of the account as it settles, which takes no more room
    // than the reading before it.
    for reachable in [true, false] {
        let home = home();
        let me = home.alice().await;
        let store = home.sanctum.store();
        home.clock.leave_free(0);
        arca::testkit::look_at_disk(store);
        assert_eq!(store.reserve(), arca::ReserveState::Depleted);
        home.directory.reachable(reachable);

        let gate = home.sanctum.gate();
        let card = asked(done::<Remove>(gate, &me, raw(json!({}))).await);
        let shown = home.card(&me, card).await;
        assert_eq!(shown.verdicts, [Verdict::Cancel, Verdict::Sign]);
        assert!(shown.signing.is_some(), "{reachable}");
        answer(home.signs(&me, &alice(), card).await);
        let made = done::<Remove>(gate, &me, with(card, json!({}))).await;
        assert!(made.is_ok(), "{reachable}");

        let no_room = at(Class::Unavailable, "storage_depleted", Stage::Room);
        let put = home.put(&me, raw(a_key("OpenAI", "api_key", KEY, 1)));
        assert_eq!(why(put.await), no_room, "{reachable}");
    }
}

/// A card whose time is up ends while the home's storage is depleted too:
/// its end takes nothing on. What still waits is shown after it, with the
/// answer a depleted home takes.
#[tokio::test]
async fn a_depleted_home_ends_a_card_whose_time_is_up_and_shows_what_waits() {
    let home = home();
    let me = home.alice().await;
    let (run, person) = (RunId::mint(1, [1; 10]), person_of(&me));
    let change = asked(home.put(&me, raw(a_key("OpenAI", "api_key", KEY, 1))).await);
    home.clock.advance_ms(MINUTE_MS);
    let line = asked_card(home.checks(http(run, person, 1, "the reagent")).await);
    let (mut raised, mut place) = (home.cards(&me).await, 0);
    while let Some(Some(event)) = ready(raised.next()) {
        place = place.max(event.seq.0);
    }
    assert_eq!(home.waiting(&me).await.len(), 2);

    // The confirmation's time runs out with nobody watching, and the home
    // has no room left. The line has a minute more.
    home.clock.advance_ms(4 * MINUTE_MS);
    let store = home.sanctum.store();
    home.clock.leave_free(0);
    arca::testkit::look_at_disk(store);
    assert_eq!(store.reserve(), arca::ReserveState::Depleted);

    let shown = |cards: Vec<Card>| -> Vec<_> {
        let cards = cards.into_iter();
        cards.map(|it| (it.card, it.state, it.verdicts)).collect()
    };
    let waits = [(line, CardState::Open, vec![Verdict::Deny])];
    assert_eq!(shown(home.waiting(&me).await), waits);
    // Whoever asked for the change is owed its end, once.
    assert_eq!(home.owed(), 1);
    assert_eq!(shown(home.waiting(&me).await), waits);
    assert_eq!(home.owed(), 1);
    // Whoever reads on from where they were is told of the end in its place.
    let mut since = home.cards_after(&me, Some(place)).await;
    let mut ended = Vec::new();
    while let Some(Some(event)) = ready(since.next()) {
        ended.push((event.data.card, event.data.state));
    }
    assert_eq!(ended, [(change, CardState::Expired)]);
    answer(home.says(&me, line, "deny").await);
    assert!(home.waiting(&me).await.is_empty());
}

/// A run that ends with nobody watching leaves a card for its person and
/// withdraws the rest, in one transaction: the card it left waits on, and
/// the others end with the run. A card that was left ends only once what it
/// showed is no longer what would be done.
#[tokio::test]
async fn a_card_left_as_its_asker_ends_waits_for_its_person() {
    use sanctum::cards::Withdrawal;

    let home = home();
    let me = home.alice().await;
    let (run, person) = (RunId::mint(1, [1; 10]), person_of(&me));
    let other = RunId::mint(1, [2; 10]);
    let left = asked_card(home.checks(http(run, person, 1, "the reagent")).await);
    let open = asked_card(home.checks(http(run, person, 2, "other code")).await);
    let anothers = asked_card(home.checks(http(other, person, 1, "a third")).await);
    let change = asked(home.put(&me, raw(a_key("OpenAI", "api_key", KEY, 1))).await);
    let ends = |home: &Home, leaving: Vec<CardId>, why| {
        let cards = home.sanctum.cards();
        let store = home.sanctum.store().clone();
        let asker = Actor::Run {
            id: run,
            principal: person,
        };
        async move {
            let ended = store.write(Lane::Normal, move |tx| {
                for card in leaving {
                    cards.leave(tx, card)?;
                }
                cards.withdraw(tx, asker, why)
            });
            ended.await.unwrap();
        }
    };
    let states = async |home: &Home| -> Vec<_> {
        let cards = home.waiting(&me).await.into_iter();
        cards
            .map(|it| (it.card, it.state, it.deadline.is_some()))
            .collect()
    };

    // A confirmation is not left: it is its caller's own, and keeps its time.
    ends(&home, vec![left, change], Withdrawal::AskerEnded).await;
    assert_eq!(
        states(&home).await,
        [
            (anothers, CardState::Open, true),
            (change, CardState::Open, true),
            (left, CardState::Left, false),
        ]
    );
    // The card it did not leave ended with it.
    let mut all = home.cards_after(&me, Some(0)).await;
    let mut ended = Vec::new();
    while let Some(Some(event)) = ready(all.next()) {
        if event.data.state == CardState::Withdrawn {
            ended.push(event.data.card);
        }
    }
    assert_eq!(ended, [open]);
    // The run's end, told again, ends nothing more.
    ends(&home, Vec::new(), Withdrawal::AskerEnded).await;
    assert_eq!(states(&home).await.len(), 3);
    // Its person answers it for good, with nobody there to go on.
    assert_eq!(
        home.card(&me, left).await.verdicts,
        [Verdict::Deny, Verdict::AllowAlways]
    );

    // What it showed is no longer what would be done: it ends too.
    ends(&home, Vec::new(), Withdrawal::Superseded).await;
    assert_eq!(
        states(&home).await,
        [
            (anothers, CardState::Open, true),
            (change, CardState::Open, true),
        ]
    );
}

/// A person's own pull is allowed the credential they keep for a registry,
/// and no other of theirs, and nobody else's. What a run or a turn of
/// theirs calls is allowed none: it acts by itself, and asks on a line.
#[tokio::test]
async fn a_pull_is_allowed_the_registry_credential_its_person_keeps() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("ghcr", "registry", KEY, 1)).await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let allowed = |home: &Home, caller: &Caller, entry: &str| {
        let (cards, caller) = (home.sanctum.cards(), caller.clone());
        let entry = EntryId::parse(entry).unwrap();
        let gate = home.sanctum.gate().clone();
        let store = home.sanctum.store().clone();
        async move {
            let call = gate.admit::<Probe>(&caller, raw(json!({}))).await;
            let call = call.unwrap_or_else(|why| panic!("{why}"));
            let allowed = store.read(move |tx| {
                cards.registry(
                    tx,
                    &call,
                    entry,
                    &Placement::declared("authorization: Bearer {}"),
                )
            });
            allowed
                .await
                .map_err(|why| (why.class, why.reason.as_str().to_owned()))
        }
    };
    let pulled = allowed(&home, &me, KEY).await.unwrap();
    // It is what the teller attaches: the entry's own envelope and binding.
    let head = Answer::Head {
        status: 200,
        headers: Vec::new(),
    };
    let _ = home.teller.clone().answers(Ok(head));
    let sent = sanctum::testing::custody::sends(home.sanctum.custody(), pulled, to_example()).await;
    assert_eq!(sent.map(|it| it.status).map_err(|why| why.class), Ok(200));
    let attached = home
        .teller
        .asked()
        .into_iter()
        .find_map(|(job, _)| match job {
            Job::Send { binding, .. } => Some((binding.entry.to_string(), binding.kind)),
            _ => None,
        });
    let registry = prima::teller::CredentialKind::Registry;
    assert_eq!(attached, Some((KEY.to_owned(), registry)));

    let none = Err((Class::SetupRequired, "registry_credential_gone".to_owned()));
    assert_eq!(allowed(&home, &me, BOT).await.map(drop), none);
    let nobodys = "ent_01a09fee-045b-770b-b745-a62792bb8790";
    assert_eq!(allowed(&home, &me, nobodys).await.map(drop), none);

    // An attempt of a run and a step of a turn are admitted to the same
    // call as their person, enter the same athanor, and are allowed nothing
    // by it.
    let (person, first) = (person_of(&me), Generation::FIRST);
    let (run, turn) = (RunId::mint(1, [1; 10]), TurnId::mint(1, [1; 10]));
    home.open.runs.lock().unwrap().insert((run, 1));
    home.open.turns.lock().unwrap().insert((turn, 1));
    let not_theirs = Err((Class::Forbidden, "registry_not_its_person".to_owned()));
    for acting in [
        Caller::Run(RunClaim::new(run, first, person, None)),
        Caller::Turn(TurnClaim::new(turn, first, person, None)),
    ] {
        let admitted = home.sanctum.gate().admit::<Probe>(&acting, raw(json!({})));
        let admitted = Arc::new(admitted.await.unwrap());
        assert_eq!(enters(&home, &admitted).await, Ok(()));
        assert_eq!(allowed(&home, &acting, KEY).await.map(drop), not_theirs);
    }
    // A paired chat is admitted to answer its person's cards, and is
    // allowed no credential by that.
    let (_, code) = home.pairs(&me).await;
    let chat = home.redeems(&code).await.unwrap();
    let settle = json!({ "card": CardId::mint(1, [3; 10]), "revision": 0, "verdict": "deny" });
    let call = home
        .sanctum
        .gate()
        .admit::<SystemSettle>(&chat, raw(settle));
    let call = call.await.unwrap();
    assert!(matches!(call.actor(), Actor::Standing { .. }));
    let (cards, entry) = (home.sanctum.cards(), EntryId::parse(KEY).unwrap());
    let chats = home.sanctum.store();
    let chats = chats.read(move |tx| {
        cards.registry(
            tx,
            &call,
            entry,
            &Placement::declared("authorization: Bearer {}"),
        )
    });
    let chats = chats.await.map(drop).map_err(|why| (why.class, why.reason));
    let refused = (
        Class::Forbidden,
        prima::Reason::new("registry_not_its_person"),
    );
    assert_eq!(chats, Err(refused));

    // Its person is allowed it still, and is not once the right their call
    // was admitted by has ended.
    assert!(allowed(&home, &me, KEY).await.is_ok());
    let call = home.sanctum.gate().admit::<Probe>(&me, raw(json!({})));
    let call = call.await.unwrap();
    testing::deny(&home.sanctum, person).await;
    let (cards, entry) = (home.sanctum.cards(), EntryId::parse(KEY).unwrap());
    let store = home.sanctum.store();
    let late = store.read(move |tx| {
        cards.registry(
            tx,
            &call,
            entry,
            &Placement::declared("authorization: Bearer {}"),
        )
    });
    let late = late.await.map(drop).map_err(|why| why.reason);
    assert_eq!(late, Err(prima::Reason::new("right_ended")));
}
