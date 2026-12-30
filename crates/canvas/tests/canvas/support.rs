// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home with three people, a canvas in each thread they have or sit in,
//! and an Aqua that acts where a test says it was asked to.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};

use arca::testkit::{Clock, opening_in};
use arca::{AthanorRead, ScopedRead as _};
use canvas::Canvas;
use canvas::ops::{
    CanvasAct, CanvasApply, CanvasAsset, CanvasChanges, CanvasHandlers, CanvasPresence, CanvasRead,
    CanvasTell,
};
use canvas::testkit::{FakeFiles, FakeThreads};
use prima::task::{BoxFuture, Tasks};
use prima::{
    AthanorId, Catalog, Generation, Ingress, Operation, PersonId, Refusal, Revision, ScopeId,
    ScopeSet, Seq, SharedThreadId, ThreadId, ThreadRef, TurnId,
};
use sanctum::ops::{SystemCards, SystemHandlers, SystemSettle};
use sanctum::testing::{
    Account, Directory, Inline, LiveGate, NoQuota, Parts, alice, athanor_kept, bob, carol, let_in,
    seat, signs_in, unseat,
};
use sanctum::{
    Admitted, Caller, Event, Execution, ExecutionFences, Foundation, Outcome, Place, RawCall,
    RawSubject, Repeat, Sanctum, Source, TurnClaim,
};
use serde_json::{Value as Json, json};

const ORIGIN: &str = "http://h-abcdefghijklmnop.localhost:8080";

/// One step of a turn that goes on: whose it is, what it has read and where
/// it may act.
#[derive(Clone)]
struct Step {
    of: ScopeId,
    fence: Generation,
    read: ScopeSet,
    place: Place,
}

/// The turns that go on, as Aqua's own rows would say it.
#[derive(Default)]
pub(crate) struct Turns(Mutex<BTreeMap<TurnId, Step>>);

impl Turns {
    fn held(&self) -> MutexGuard<'_, BTreeMap<TurnId, Step>> {
        self.0.lock().unwrap()
    }

    pub(crate) fn end(&self, turn: &Caller) {
        self.held().remove(&turn_of(turn));
    }

    fn step(&self, rows: &AthanorRead<'_, '_>, execution: Execution) -> Option<Step> {
        let Execution::Turn { turn, fence } = execution else {
            return None;
        };
        let step = self.held().get(&turn).cloned();
        step.filter(|it| it.of == rows.scope() && it.fence == fence)
    }
}

impl ExecutionFences for Turns {
    fn holds(&self, rows: &AthanorRead<'_, '_>, of: Execution) -> Result<bool, Refusal> {
        Ok(self.step(rows, of).is_some())
    }

    fn read_scopes(
        &self,
        rows: &AthanorRead<'_, '_>,
        of: Execution,
    ) -> Result<Option<ScopeSet>, Refusal> {
        Ok(self.step(rows, of).map(|it| it.read))
    }

    fn place(&self, rows: &AthanorRead<'_, '_>, of: Execution) -> Result<Option<Place>, Refusal> {
        Ok(self.step(rows, of).map(|it| it.place))
    }
}

fn turn_of(caller: &Caller) -> TurnId {
    let Some(Execution::Turn { turn, .. }) = caller.execution() else {
        panic!("a step of a turn")
    };
    turn
}

pub(crate) struct Home {
    athanors: BTreeMap<PersonId, AthanorId>,
    pub(crate) sanctum: Arc<Sanctum>,
    pub(crate) canvas: Canvas,
    pub(crate) clock: Clock,
    pub(crate) turns: Arc<Turns>,
    pub(crate) threads: FakeThreads,
    pub(crate) files: FakeFiles,
    pub(crate) alice: Caller,
    pub(crate) bob: Caller,
    pub(crate) carol: Caller,
    /// Alice's own.
    pub(crate) own: ThreadRef,
    pub(crate) other: ThreadRef,
    /// All three sit in the first, and Alice and Bob in the second.
    pub(crate) shared: ThreadRef,
    pub(crate) pair: ThreadRef,
}

/// A home's folder, which goes with it.
pub(crate) struct Folder(pub(crate) PathBuf);

impl Folder {
    pub(crate) fn new() -> Self {
        static MADE: AtomicUsize = AtomicUsize::new(0);
        let (process, nth) = (std::process::id(), MADE.fetch_add(1, Ordering::Relaxed));
        let name = format!("cyfr-canvas-{process}-{nth}");
        Self(std::path::Path::new(env!("CARGO_TARGET_TMPDIR")).join(name))
    }
}

impl Drop for Folder {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// What a call came to.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Came(pub(crate) Result<Json, Refusal>, pub(crate) ScopeSet);

impl Came {
    fn of(outcome: Outcome) -> Self {
        match outcome {
            Ok(answered) => Self(
                Ok(serde_json::from_str(answered.get()).unwrap()),
                answered.read,
            ),
            Err(why) => Self(Err(why.refusal().clone()), why.read().clone()),
        }
    }

    /// The answer `case`, or a panic with what came instead.
    #[track_caller]
    pub(crate) fn is(&self, case: &str) -> Json {
        let Ok(answer) = &self.0 else {
            panic!("{case}: {:?}", self.0)
        };
        answer
            .get(case)
            .unwrap_or_else(|| panic!("{case}: {answer}"))
            .clone()
    }

    #[track_caller]
    pub(crate) fn refused(&self) -> String {
        let why = self.0.as_ref().expect_err("it is refused");
        why.reason.as_str().to_owned()
    }
}

pub(crate) fn person_of(caller: &Caller) -> PersonId {
    caller.person().unwrap()
}

pub(crate) fn own_id(thread: ThreadRef) -> ThreadId {
    let ThreadRef::Own(thread) = thread else {
        panic!("a thread of somebody's own")
    };
    thread
}

pub(crate) fn shared_id(thread: ThreadRef) -> SharedThreadId {
    let ThreadRef::Shared(thread) = thread else {
        panic!("a shared thread")
    };
    thread
}

pub(crate) fn raw(args: &Json) -> RawCall {
    RawCall::new(serde_json::value::to_raw_value(args).unwrap().into())
}

pub(crate) fn keyed(key: &str, args: &Json) -> RawCall {
    RawCall {
        idem: Some(key.to_owned()),
        ..raw(args)
    }
}

/// What nobody waits for between the Gate's yes and the handler.
pub(crate) type Meanwhile = Box<dyn FnOnce() -> BoxFuture<'static, ()> + Send>;

macro_rules! calls {
    ($($name:ident: $op:ty, $method:ident;)+) => {$(
        pub(crate) async fn $name(&self, caller: &Caller, args: Json) -> Came {
            let canvas = self.canvas.clone();
            let gate = self.sanctum.gate();
            let first = move |call: Admitted<$op>| -> BoxFuture<'static, _> {
                Box::pin(async move { canvas.$method(call).await })
            };
            let outcome = gate.answer::<$op>(caller, raw(&args), first, sanctum::unrepeatable::<$op>);
            Came::of(outcome.await)
        }
    )+};
}

impl Home {
    pub(crate) async fn new() -> Self {
        Self::whose(Arc::new(Inline::default()), None).await
    }

    /// One whose work is started by `tasks`.
    pub(crate) async fn started_by(tasks: Arc<dyn Tasks>) -> Self {
        Self::whose(tasks, None).await
    }

    /// One whose rows are in `folder`, for a test that looks at them by hand.
    pub(crate) async fn in_folder(folder: &Path) -> Self {
        Self::whose(Arc::new(Inline::default()), Some(folder)).await
    }

    async fn whose(tasks: Arc<dyn Tasks>, folder: Option<&Path>) -> Self {
        let clock = arca::testkit::clock();
        let turns = Arc::new(Turns::default());
        let accounts = [alice(), bob(), carol()];
        let all: Vec<&Account> = accounts.iter().collect();
        let parts = Parts {
            clock: clock.clone(),
            catalog: canvas::ops::declare(sanctum::ops::declare(Catalog::default())),
            fences: turns.clone(),
            directory: Arc::new(Directory::holding(&all)),
            tasks,
            ..Parts::default()
        };
        let parts = parts.with_domains(&[canvas::DOMAIN]);
        let sanctum = Arc::new(match folder {
            None => LiveGate.sanctum(parts),
            Some(folder) => {
                let opening = opening_in(folder, None, &parts.domains(), &clock);
                let opening = opening.unwrap();
                Foundation::new(opening.store, opening.cap).open(parts.ports())
            }
        });
        let (mut callers, mut athanors) = (Vec::new(), BTreeMap::new());
        for (nth, account) in accounts.iter().enumerate() {
            if nth > 0 {
                let_in(&sanctum, account).await;
            }
            let caller = Self::signs_in(&sanctum, account).await;
            let person = person_of(&caller);
            athanors.insert(person, athanor_kept(&sanctum, person).await);
            callers.push(caller);
        }
        let [alice, bob, carol] = &callers[..] else {
            panic!("three people")
        };
        let (threads, files) = (FakeThreads::default(), FakeFiles::default());
        let canvas = Canvas::new(
            sanctum.clone(),
            Arc::new(files.clone()),
            Arc::new(threads.clone()),
            Arc::new(NoQuota),
        );
        let thread = |n: u8| ThreadRef::Own(ThreadId::mint(1, [n; 10]));
        let shared = |n: u8| ThreadRef::Shared(SharedThreadId::mint(1, [n; 10]));
        let home = Self {
            athanors,
            canvas,
            clock,
            turns,
            threads,
            files,
            alice: alice.clone(),
            bob: bob.clone(),
            carol: carol.clone(),
            own: thread(1),
            other: thread(2),
            shared: shared(1),
            pair: shared(2),
            sanctum,
        };
        for own in [home.own, home.other] {
            home.threads.has(home.athanor(&home.alice), own_id(own));
        }
        for caller in &callers {
            seat(&home.sanctum, shared_id(home.shared), person_of(caller)).await;
        }
        for caller in &callers[..2] {
            seat(&home.sanctum, shared_id(home.pair), person_of(caller)).await;
        }
        home
    }

    async fn signs_in(sanctum: &Sanctum, account: &Account) -> Caller {
        let session = signs_in(sanctum, account, ORIGIN).await.unwrap();
        let people = sanctum.people();
        let caller = people.session(&session.token, ORIGIN, Ingress::Loopback);
        caller.await.unwrap().into()
    }

    pub(crate) fn athanor(&self, caller: &Caller) -> AthanorId {
        self.athanors[&person_of(caller)]
    }

    /// What `caller`'s own rows are of.
    pub(crate) fn scope(&self, caller: &Caller) -> ScopeId {
        ScopeId::Athanor(self.athanor(caller))
    }

    /// Another session of Alice's.
    pub(crate) async fn alice_again(&self) -> Caller {
        Self::signs_in(&self.sanctum, &alice()).await
    }

    /// The step `n` of a turn of `caller`'s, that is of `thread` and was asked
    /// beside `beside`.
    pub(crate) fn turn(
        &self,
        caller: &Caller,
        n: u8,
        thread: ThreadRef,
        beside: Option<ThreadRef>,
    ) -> Caller {
        let (person, turn) = (person_of(caller), TurnId::mint(1, [n; 10]));
        let step = Step {
            of: self.scope(caller),
            fence: Generation::FIRST,
            read: ScopeSet::from_iter([self.scope(caller)]),
            place: Place::new(own_id(thread), beside.map(shared_id)),
        };
        self.turns.held().insert(turn, step);
        Caller::Turn(TurnClaim::new(turn, Generation::FIRST, person, None))
    }

    /// The turn drew on `scopes`, and on nothing besides.
    pub(crate) fn drew_on(&self, turn: &Caller, scopes: &[ScopeId]) {
        let read = ScopeSet::from_iter(scopes.iter().copied());
        self.turns.held().get_mut(&turn_of(turn)).unwrap().read = read;
    }

    /// Nothing that `caller`'s own thread `thread` did can be undone any more.
    pub(crate) async fn forgets(&self, caller: &Caller, thread: ThreadRef) {
        let own = self.athanor(caller);
        canvas::testkit::forget_history(self.sanctum.store(), own, own_id(thread)).await;
    }

    pub(crate) async fn unseats(&self, thread: ThreadRef, caller: &Caller) {
        unseat(&self.sanctum, shared_id(thread), person_of(caller)).await;
    }

    /// One batch, under `key` if one is given, with `meanwhile` between the
    /// Gate's yes and the handler's own transaction.
    pub(crate) async fn applies(
        &self,
        caller: &Caller,
        call: RawCall,
        meanwhile: Option<Meanwhile>,
    ) -> Came {
        let (first, again) = (self.canvas.clone(), self.canvas.clone());
        let between = Arc::new(Mutex::new(meanwhile));
        let before = between.clone();
        let wait = |held: Arc<Mutex<Option<Meanwhile>>>| async move {
            let meanwhile = held.lock().unwrap().take();
            if let Some(meanwhile) = meanwhile {
                meanwhile().await;
            }
        };
        let outcome = self.sanctum.gate().answer::<CanvasApply>(
            caller,
            call,
            move |call: Admitted<CanvasApply>| {
                Box::pin(async move {
                    wait(between).await;
                    first.apply(call).await
                })
            },
            move |call: Repeat<CanvasApply>| {
                Box::pin(async move {
                    wait(before).await;
                    again.apply_repeat(call).await
                })
            },
        );
        Came::of(outcome.await)
    }

    pub(crate) async fn apply(&self, caller: &Caller, args: Json) -> Came {
        self.applies(caller, raw(&args), None).await
    }

    /// Draws `ops` on `thread` as it is now, and answers the revision.
    pub(crate) async fn draws(&self, caller: &Caller, thread: ThreadRef, ops: Json) -> u64 {
        let base = self.revision(caller, thread).await;
        let came = self
            .apply(
                caller,
                json!({ "thread": thread, "base": base, "ops": ops }),
            )
            .await;
        came.is("applied")["revision"].as_u64().unwrap()
    }

    pub(crate) async fn revision(&self, caller: &Caller, thread: ThreadRef) -> u64 {
        let outline = json!({ "thread": thread, "of": { "outline": {} } });
        let read = self.read(caller, outline).await;
        read.is("outline")["revision"].as_u64().unwrap()
    }

    /// One node as `caller` is told it.
    pub(crate) async fn node(&self, caller: &Caller, thread: ThreadRef, node: &str) -> Json {
        let of = json!({ "thread": thread, "of": { "nodes": [node] } });
        let canvas = self.read(caller, of).await.is("canvas");
        let nodes = canvas["nodes"].as_array().unwrap();
        nodes
            .iter()
            .find(|it| it["node"] == node)
            .cloned()
            .unwrap_or(Json::Null)
    }

    calls! {
        read: CanvasRead, read;
        asset: CanvasAsset, asset;
        tell: CanvasTell, tell;
    }

    pub(crate) async fn acts(&self, caller: &Caller, call: RawCall) -> Came {
        let (first, again) = (self.canvas.clone(), self.canvas.clone());
        let outcome = self.sanctum.gate().answer::<CanvasAct>(
            caller,
            call,
            move |call| Box::pin(async move { first.act(call).await }),
            move |call| Box::pin(async move { again.act_repeat(call).await }),
        );
        Came::of(outcome.await)
    }

    pub(crate) async fn changes(
        &self,
        caller: &Caller,
        thread: ThreadRef,
        after: Option<u64>,
    ) -> Result<Source<Event<canvas::ops::canvas::Change>>, Refusal> {
        let subject = RawSubject(raw(&json!({ "thread": thread })).args);
        let grant = self
            .sanctum
            .gate()
            .open::<CanvasChanges>(caller, subject)
            .await?;
        self.canvas.changes(grant, after.map(Seq)).await
    }

    pub(crate) async fn presence(
        &self,
        caller: &Caller,
        thread: ThreadRef,
    ) -> Result<Source<Event<canvas::ops::canvas::Present>>, Refusal> {
        let subject = RawSubject(raw(&json!({ "thread": thread })).args);
        let grant = self
            .sanctum
            .gate()
            .open::<CanvasPresence>(caller, subject)
            .await?;
        self.canvas.presence(grant, None).await
    }

    /// `card` as its person is shown it.
    pub(crate) async fn card(&self, caller: &Caller, card: &Json) -> Json {
        let subject = RawSubject(raw(&json!({})).args);
        let gate = self.sanctum.gate();
        let grant = gate.open::<SystemCards>(caller, subject).await.unwrap();
        let mut cards = SystemHandlers::cards(&*self.sanctum, grant, None)
            .await
            .unwrap();
        loop {
            let waits = std::time::Duration::from_secs(5);
            let next = tokio::time::timeout(waits, cards.next()).await;
            let shown = serde_json::to_value(&next.expect("the card is shown").unwrap().data);
            let shown = shown.unwrap();
            if let Some(found) = holds(&shown, card) {
                return found.clone();
            }
        }
    }

    /// `caller` answers `card` with `verdict`.
    pub(crate) async fn settles(&self, caller: &Caller, card: &Json, verdict: &str) {
        let revision = self.card(caller, card).await["revision"].clone();
        let args = json!({ "card": card, "revision": revision, "verdict": verdict });
        let sanctum = self.sanctum.clone();
        let outcome = self.sanctum.gate().answer::<SystemSettle>(
            caller,
            keyed(card.as_str().unwrap(), &args),
            move |call| Box::pin(async move { SystemHandlers::settle(&*sanctum, call).await }),
            sanctum::unrepeatable::<SystemSettle>,
        );
        Came::of(outcome.await).is("settled");
    }

    /// Writes a file of `caller`'s.
    pub(crate) async fn writes(&self, caller: &Caller, path: &str, bytes: Vec<u8>) -> Revision {
        let (store, own) = (self.sanctum.store(), self.athanor(caller));
        self.files
            .write(store, own, path, bytes, ScopeSet::new())
            .await
    }
}

/// The object of `value` that has a revision and names `card`.
fn holds<'a>(value: &'a Json, card: &Json) -> Option<&'a Json> {
    match value {
        Json::Object(held) => {
            let is_it = held.contains_key("revision") && held.values().any(|it| it == card);
            let mut within = held.values();
            is_it
                .then_some(value)
                .or_else(|| within.find_map(|it| holds(it, card)))
        }
        Json::Array(held) => held.iter().find_map(|it| holds(it, card)),
        _ => None,
    }
}

/// A file of `tests/fixtures/canvas_assets`.
pub(crate) fn fixture(name: &str) -> Vec<u8> {
    let folder = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../tests/fixtures/canvas_assets/"
    );
    std::fs::read(format!("{folder}{name}")).unwrap()
}

/// The model `glb` with its description as `f` leaves it.
pub(crate) fn described(glb: &[u8], f: impl FnOnce(&mut Json)) -> Vec<u8> {
    let length = |at: usize| u32::from_le_bytes(glb[at..at + 4].try_into().unwrap()) as usize;
    let end = 20 + length(12);
    let mut described: Json = serde_json::from_slice(&glb[20..end]).unwrap();
    f(&mut described);
    let mut described = described.to_string().into_bytes();
    described.resize(described.len().next_multiple_of(4), b' ');
    let whole = 20 + described.len() + glb.len() - end;
    let size = |size: usize| (size as u32).to_le_bytes();
    let head = [
        &glb[..8],
        &size(whole),
        &size(described.len()),
        &glb[16..20],
    ];
    [&head.concat(), &described[..], &glb[end..]].concat()
}

/// A model of a part for each of `names`, which all draw the same plate.
pub(crate) fn parts_named(names: impl Iterator<Item = String>) -> Vec<u8> {
    described(&fixture("plate.glb"), |file| {
        let nodes = names.map(|name| json!({ "name": name, "mesh": 0 }));
        file["nodes"] = nodes.collect();
        file["scenes"] = json!([]);
        file.as_object_mut().unwrap().remove("scene");
    })
}

/// The name an operation goes by, for what a test says of one.
pub(crate) fn name<O: Operation>() -> String {
    O::NAME.to_string()
}

pub(crate) fn note(node: &str, text: &str) -> Json {
    json!({ "add": { "node": node, "is": { "note": { "text": text } } } })
}

pub(crate) fn text(node: &str, text: &str) -> Json {
    json!({ "set": { "node": node, "to": { "note": { "text": text } } } })
}

pub(crate) fn batch(thread: ThreadRef, base: u64, ops: Json) -> Json {
    json!({ "thread": thread, "base": base, "ops": ops })
}

/// A PNG of that size, by its header.
pub(crate) fn png(width: u32, height: u32) -> Vec<u8> {
    let mut bytes = b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR".to_vec();
    bytes.extend(width.to_be_bytes());
    bytes.extend(height.to_be_bytes());
    bytes.extend([8, 6, 0, 0, 0, 1, 2, 3, 4]);
    bytes
}
