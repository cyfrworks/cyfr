// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Aqua's own handlers and what carries its turns on, on rows of a home's
//! own store. Its runs go as a test says, and its Gate holds each step to
//! those rows.

use std::collections::{BTreeMap, VecDeque};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock, mpsc};
use std::task::{Context, Poll, Wake, Waker};

use aqua::Aqua;
use aqua::ops::thread::{Author, ThreadEvent, TurnChange, Unanswered};
use aqua::ops::{
    MessageHandlers, MessageSend, MessageSendAnswer, ThreadEvents, ThreadHandlers, ThreadStop,
    ThreadStopAnswer,
};
use aqua::ports::Capture;
use aqua_core::MessageKind;
use arca::{AthanorRead, Lane};
use canvas::Canvas;
use compendium::Compendium;
use compendium::testkit::Shelf;
use opus::ops::{RunHandlers, RunStart};
use opus::testkit::Scripted;
use opus::{NotAllowed, Opus, RunEnd, RunState};
use prima::json::{self, Value};
use prima::task::{BoxFuture, Computing, Exit, Tasks, Token, Work};
use prima::{
    AthanorId, Class, GateRejection, Generation, OpName, PersonId, Reason, Refusal, RunId, ScopeId,
    ScopeSet, Seq, ThreadId, ThreadRef, TurnId,
};
use sanctum::testing::{
    AllowGate, Decisions, LineAnswer, NoQuota, Nothing, Parts, Rights, athanor_of, channel, people,
    person, signed_in,
};
use sanctum::{
    Answered, Caller, Dispatch, Event, Execution, ExecutionFences, Handlers, Outcome, Place,
    RawCall, RawSubject, Sanctum, Source, Subscribe, Subscription, TurnClaim,
};
use serde_json::json;
use serde_json::value::to_raw_value;
use tokio::sync::oneshot;

/// What happens once, between a run's start and its answer.
pub(crate) type Meanwhile = Box<dyn FnOnce() -> BoxFuture<'static, ()> + Send>;

/// Whoever owns each name, as a home's roster has them.
#[derive(Default)]
struct Owners {
    /// The files that turns were let write, as they were.
    written: Arc<Mutex<Vec<String>>>,
    of: OnceLock<(Arc<Sanctum>, Arc<Opus>)>,
    /// For the next calls, in order: none for one that is only answered.
    meanwhile: Mutex<VecDeque<Option<Meanwhile>>>,
    /// The same, before Opus has said which run it started.
    within: Mutex<VecDeque<Option<Meanwhile>>>,
    /// The same, before the Gate has the call.
    before: Mutex<VecDeque<Option<Meanwhile>>>,
    /// Whether what the next call was answered is lost.
    loses: AtomicBool,
    /// What the next calls that start no run are answered, in order.
    says: Mutex<VecDeque<Outcome>>,
    /// What each was answered, by its key: one that is made again is answered so
    /// again where nothing else is to be said, as the Gate does it.
    said: Mutex<BTreeMap<String, Outcome>>,
    /// What happens before the next of those calls is answered.
    answering: Mutex<VecDeque<Meanwhile>>,
    /// Whether a file a turn writes is decided by the home's own rows.
    judges: AtomicBool,
    /// How often what is there of those files has changed, which each is asked
    /// about with.
    changes: AtomicUsize,
    /// Whether a picture a turn looks at is one of its person's files.
    looks: AtomicBool,
    /// Those calls, as they came.
    asked: Mutex<Vec<Asked>>,
    /// The Aqua that answers for its own tiles, where a test wants it to.
    aqua: OnceLock<std::sync::Weak<Aqua>>,
}

/// A call that started no run, as it came.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Asked {
    pub(crate) name: String,
    pub(crate) args: serde_json::Value,
    pub(crate) idem: Option<String>,
    pub(crate) first_at: Option<arca::WallTime>,
}

const LOST: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("answer_lost"),
    "This may or may not have been done. Check before you try again.",
);

impl Handlers for Owners {
    fn call(&self, call: Dispatch) -> BoxFuture<'_, Outcome> {
        if call.name.as_str() != "run.start" {
            self.asked.lock().unwrap().push(Asked {
                name: call.name.to_string(),
                args: serde_json::from_str(call.raw.args.get()).unwrap(),
                idem: call.raw.idem.clone(),
                first_at: call.raw.first_at,
            });
            let first = self.answering.lock().unwrap().pop_front();
            let aqua = self.aqua.get().and_then(std::sync::Weak::upgrade);
            if let ("tile.list", Some(aqua)) = (call.name.as_str(), aqua) {
                let (sanctum, _) = self.of.get().expect("a home has its owners").clone();
                return Box::pin(async move { lists(&sanctum, &aqua, call).await });
            }
            if call.name.as_str() == "file.write" && self.judges.load(Ordering::Relaxed) {
                let (sanctum, _) = self.of.get().expect("a home has its owners").clone();
                let is_there = self.changes.load(Ordering::Relaxed);
                let written = self.written.clone();
                return Box::pin(async move {
                    let outcome = writes(sanctum, call, is_there, written).await;
                    if let Some(first) = first {
                        first().await;
                    }
                    outcome
                });
            }
            if call.name.as_str() == "file.offer" {
                let (sanctum, _) = self.of.get().expect("a home has its owners").clone();
                return Box::pin(async move {
                    let outcome = offers(sanctum, call).await;
                    if let Some(first) = first {
                        first().await;
                    }
                    outcome
                });
            }
            if call.name.as_str() == "file.look" && self.looks.load(Ordering::Relaxed) {
                let (sanctum, opus) = self.of.get().expect("a home has its owners").clone();
                return Box::pin(async move {
                    let looked = looks(&sanctum, opus, call).await;
                    if let Some(first) = first {
                        first().await;
                    }
                    looked
                });
            }
            let (key, mut kept) = (call.raw.idem.clone(), self.said.lock().unwrap());
            let before = key.as_ref().and_then(|key| kept.get(key).cloned());
            let said = self.says.lock().unwrap().pop_front().or(before);
            let said = said.unwrap_or_else(|| panic!("nobody answers {}", call.name));
            kept.extend(key.map(|key| (key, said.clone())));
            drop(kept);
            return Box::pin(async {
                if let Some(first) = first {
                    first().await;
                }
                said
            });
        }
        let (sanctum, opus) = self.of.get().expect("a home has its owners").clone();
        let (first, repeat) = (opus.clone(), opus.clone());
        let meanwhile = self.meanwhile.lock().unwrap().pop_front().flatten();
        let loses = self.loses.swap(false, Ordering::Relaxed);
        let within = self.within.lock().unwrap().pop_front().flatten();
        let before = self.before.lock().unwrap().pop_front().flatten();
        // A roster makes a call whether or not whoever asked still waits.
        let made = tokio::spawn(async move {
            if let Some(before) = before {
                before().await;
            }
            let gate = sanctum.gate();
            let outcome = gate.answer::<RunStart>(
                &call.caller,
                call.raw,
                |call| {
                    Box::pin(async move {
                        let started = RunHandlers::start(&*first, call).await;
                        if let Some(within) = within {
                            within().await;
                        }
                        started
                    })
                },
                |call| Box::pin(async move { repeat.start_repeat(call).await }),
            );
            let outcome = outcome.await;
            if let Some(meanwhile) = meanwhile {
                meanwhile().await;
            }
            if loses { Err(LOST.into()) } else { outcome }
        });
        Box::pin(async { made.await.unwrap() })
    }

    fn subscribe(&self, asked: Subscribe) -> BoxFuture<'_, Result<Subscription, Refusal>> {
        Box::pin(async move { Nothing.subscribe(asked).await })
    }
}

/// The tiles a turn lists, as its Aqua answers.
async fn lists(sanctum: &Sanctum, aqua: &Arc<Aqua>, call: Dispatch) -> Outcome {
    use aqua::ops::{TileHandlers, TileList};
    let aqua = aqua.clone();
    let lists = |call| -> BoxFuture<'static, _> {
        Box::pin(async move { TileHandlers::list(&*aqua, call).await })
    };
    let gate = sanctum.gate();
    let listed = gate.answer::<TileList>(&call.caller, call.raw, lists, sanctum::unrepeatable);
    listed.await
}

/// A file a turn offers to somebody, whom the Gate lets it reach or not.
async fn offers(sanctum: Arc<Sanctum>, call: Dispatch) -> Outcome {
    use opus::ops::{FileOffer, FileOfferAnswer};
    let offers = |_| -> BoxFuture<'static, _> {
        Box::pin(async {
            Ok(FileOfferAnswer::Offered {
                offer: prima::OfferId::mint(1, [9; 10]),
                expires_at: 1_000,
            })
        })
    };
    let gate = sanctum.gate();
    let offered = gate.answer::<FileOffer>(&call.caller, call.raw, offers, sanctum::unrepeatable);
    offered.await
}

/// The picture a turn looks at, as whoever keeps its person's files answers.
async fn looks(sanctum: &Sanctum, opus: Arc<Opus>, call: Dispatch) -> Outcome {
    use opus::ops::{FileHandlers, FileLook};
    let looks = |call| -> BoxFuture<'static, _> {
        Box::pin(async move { FileHandlers::look(&*opus, call).await })
    };
    let gate = sanctum.gate();
    let looked = gate.answer::<FileLook>(&call.caller, call.raw, looks, sanctum::unrepeatable);
    looked.await
}

/// A file a turn writes, as far as its person is asked about it: the home
/// decides by its own rows whether it may, as it does for the one that
/// writes it, and nothing is written.
async fn writes(
    sanctum: Arc<Sanctum>,
    call: Dispatch,
    is_there: usize,
    written: Arc<Mutex<Vec<String>>>,
) -> Outcome {
    use opus::ops::FileWrite;
    use opus::ops::file::FileWriteAnswer;
    use sanctum::asking::{About, Doing, Leave};
    use sanctum::writes::{There, Writes};
    let home = sanctum.clone();
    let asks = move |call: sanctum::Admitted<FileWrite>| -> BoxFuture<'static, _> {
        Box::pin(async move {
            let store = home.store().clone();
            let file = call.args().path.clone();
            let asked = store.write(Lane::Normal, move |tx| {
                let path = call.args().path.clone();
                let about = About {
                    digest: prima::digest::Digest::of(format!("{path}\n{is_there}").as_bytes()),
                    what: Doing::Storage {
                        path,
                        action: sanctum::cards::StorageAction::Write,
                        folder: "notes/".to_owned(),
                        writes: Some(Writes::all(b"", There::Nothing, "not text")),
                    },
                    facts: Vec::new(),
                };
                home.cards().turn(tx, &call, about)
            });
            Ok(match asked.await? {
                Leave::Asked(card) => FileWriteAnswer::Asked { card },
                Leave::Given => {
                    written.lock().unwrap().push(file);
                    FileWriteAnswer::Written {
                        revision: 1,
                        size: 4,
                        already: None,
                    }
                }
            })
        })
    };
    let gate = sanctum.gate();
    let written = gate.answer::<FileWrite>(&call.caller, call.raw, asks, sanctum::unrepeatable);
    written.await
}

/// The turns Aqua's rows say are carried on, and the attempts Opus's hold
/// open.
#[derive(Default)]
pub(crate) struct Steps {
    /// How often a transaction asked.
    asked: AtomicUsize,
    /// The one that asks after so many others is held up there.
    holds_up: Mutex<BTreeMap<usize, HeldUp>>,
    /// The one that asks after so many others is told that the home cannot
    /// do this just now.
    refuses: Mutex<Vec<usize>>,
    /// Each that asks is told so.
    is_busy: AtomicBool,
}

/// Where a transaction is held up: it says that it is there, and goes on
/// once it is told to.
type HeldUp = (oneshot::Sender<()>, mpsc::Receiver<()>);

impl Steps {
    pub(crate) fn asked(&self) -> usize {
        self.asked.load(Ordering::Relaxed)
    }

    /// Refuses the transaction that asks after `others`, as a store does
    /// that is busy.
    pub(crate) fn refuses(&self, others: usize) {
        self.refuses.lock().unwrap().push(others);
    }

    /// Whether each transaction that asks from here on is refused so, however
    /// often it is tried again.
    pub(crate) fn is_busy(&self, is_busy: bool) {
        self.is_busy.store(is_busy, Ordering::Relaxed);
    }

    /// Holds up the transaction that asks after `others`.
    pub(crate) fn holds_up(&self, others: usize) -> (oneshot::Receiver<()>, mpsc::Sender<()>) {
        let ((is_there, there), (go_on, goes_on)) = (oneshot::channel(), mpsc::channel());
        self.holds_up
            .lock()
            .unwrap()
            .insert(others, (is_there, goes_on));
        (there, go_on)
    }
}

impl ExecutionFences for Steps {
    fn holds(&self, rows: &AthanorRead<'_, '_>, execution: Execution) -> Result<bool, Refusal> {
        let others = self.asked.fetch_add(1, Ordering::Relaxed);
        let is_busy = self.is_busy.load(Ordering::Relaxed);
        if is_busy || self.refuses.lock().unwrap().contains(&others) {
            return Err(arca::StoreError::Unavailable.into());
        }
        let held_up = self.holds_up.lock().unwrap().remove(&others);
        if let Some((is_there, goes_on)) = held_up {
            is_there.send(()).unwrap();
            goes_on.recv().unwrap();
        }
        match execution {
            Execution::Turn { turn, fence } => aqua::ports::Fences.holds(rows, turn, fence),
            // What a program is opened by is an attempt of Opus's own.
            Execution::Run { run, attempt } => opus::ports::Fences.holds(rows, run, attempt),
        }
    }

    fn asked_by(
        &self,
        rows: &AthanorRead<'_, '_>,
        execution: Execution,
    ) -> Result<Option<Seq>, Refusal> {
        match execution {
            Execution::Turn { turn, fence } => aqua::ports::Fences.asked_by(rows, turn, fence),
            Execution::Run { .. } => Ok(None),
        }
    }

    fn read_scopes(
        &self,
        rows: &AthanorRead<'_, '_>,
        execution: Execution,
    ) -> Result<Option<ScopeSet>, Refusal> {
        match execution {
            Execution::Turn { turn, fence } => aqua::ports::Fences.read_scopes(rows, turn, fence),
            Execution::Run { .. } => Ok(None),
        }
    }

    fn place(
        &self,
        rows: &AthanorRead<'_, '_>,
        execution: Execution,
    ) -> Result<Option<Place>, Refusal> {
        match execution {
            Execution::Turn { turn, fence } => aqua::ports::Fences.place(rows, turn, fence),
            Execution::Run { .. } => Ok(None),
        }
    }
}

/// The turns a home was handed to carry on, each to be started as often as a
/// test likes.
#[derive(Default)]
struct Handed(Mutex<Vec<Work>>, AtomicBool);

impl Tasks for Handed {
    fn effect(&self, name: &'static str, work: BoxFuture<'static, ()>) {
        // Only a home whose programs run somewhere starts any.
        assert!(
            self.1.load(Ordering::Relaxed),
            "{name}: Aqua waits for all it does"
        );
        tokio::spawn(work);
    }

    fn computes(&self, _name: &'static str, work: Computing) {
        work();
    }

    fn run(&self, name: &'static str, work: Work) {
        if name == "aqua.turn" {
            self.0.lock().unwrap().push(work);
        } else {
            assert!(
                self.1.load(Ordering::Relaxed),
                "{name} is nothing of Aqua's"
            );
            tokio::spawn(work(Token::default()));
        }
    }
}

pub(crate) struct Home {
    pub(crate) sanctum: Arc<Sanctum>,
    pub(crate) aqua: Arc<Aqua>,
    pub(crate) opus: Arc<Opus>,
    pub(crate) canvas: Arc<Canvas>,
    pub(crate) runs: Scripted,
    owners: Arc<Owners>,
    pub(crate) steps: Arc<Steps>,
    tasks: Arc<Handed>,
    pub(crate) decisions: Decisions,
    pub(crate) rights: Rights,
}

/// A home whose people may do what they ask, until a test says otherwise.
pub(crate) fn home(runs: Scripted) -> Home {
    home_with(runs, Parts::default(), None)
}

/// The same, of `parts`, whose guarded lines are answered as `lines` says.
pub(crate) fn home_with(runs: Scripted, parts: Parts, lines: Option<Vec<LineAnswer>>) -> Home {
    let (rights, decisions) = (Rights::default(), Decisions::default());
    let gate = AllowGate {
        rights: rights.clone(),
        decisions: decisions.clone(),
        lines,
        ..AllowGate::default()
    };
    let home = home_of(runs, parts, |parts| gate.sanctum(parts));
    has_first(&home);
    Home {
        rights,
        decisions,
        ..home
    }
}

/// A home of `parts` and of what Aqua needs beside them, whose Sanctum is
/// made by `open`.
pub(crate) fn home_of(runs: Scripted, parts: Parts, open: impl FnOnce(Parts) -> Sanctum) -> Home {
    home_seeded(runs, parts, open, None)
}

/// The same, whose athanors are given what is `shipped` of Aqua.
pub(crate) fn home_seeded(
    runs: Scripted,
    parts: Parts,
    open: impl FnOnce(Parts) -> Sanctum,
    shipped: Option<aqua::seed::Shipped>,
) -> Home {
    let scripted = runs.clone();
    let opus = move |sanctum, compendium| scripted.opus(sanctum, compendium);
    home_built(runs, parts, open, shipped, opus)
}

/// A home whose people's programs run at `backends`, and whose Opus speaks
/// to it as to a Locus.
pub(crate) fn home_with_programs(at: String) -> Home {
    use opus::testkit::locus::runtime::Runtime;
    use opus::testkit::locus::worker::{SERVICE, root};
    let endpoint = opus::LocusEndpoint {
        dial: Arc::new(Runtime::nowhere()),
        service: SERVICE.to_owned(),
        root: root(),
        builds: None,
        backends: Some(at),
    };
    let opus = move |sanctum: Arc<Sanctum>, compendium| {
        let home = sanctum.store().home();
        let locus = Arc::new(opus::LocusClient::new(home, Some(endpoint)));
        let outward = Arc::new(sanctum::testing::Outside::default());
        let egress = opus::EgressPolicy::default();
        Opus::new(
            sanctum,
            compendium,
            locus,
            egress,
            outward,
            Arc::new(NoQuota),
            Arc::new(aqua::ports::Readers),
        )
    };
    let parts = Parts {
        tools: Arc::new(opus::ports::ToolTable),
        ..Parts::default()
    };
    let open = |parts| AllowGate::default().sanctum(parts);
    let home = home_built(Scripted::default(), parts, open, None, opus);
    has_first(&home);
    // What a program's service starts beside the turn goes on by itself.
    home.tasks.1.store(true, Ordering::Relaxed);
    let speaks = opus::testkit::speaks(&home.opus);
    home.tasks.run("opus.programs", speaks);
    home
}

/// Each of a test's people has one in their crew, who is their Aqua, as most of
/// whoever talks to theirs do. It is there before the home is.
pub(super) fn has_first(home: &Home) {
    let store = home.sanctum.store().clone();
    let written = std::thread::spawn(move || {
        let runtime = tokio::runtime::Builder::new_current_thread().build();
        let written = store.write(Lane::Normal, |tx| {
            for person in people().seated {
                let grant = arca::testkit::athanor(tx, athanor_of(person));
                aqua::testkit::has_first(&tx.athanor(&grant))?;
            }
            Ok::<_, Refusal>(())
        });
        runtime.unwrap().block_on(written)
    });
    written.join().unwrap().unwrap();
}

fn home_built(
    runs: Scripted,
    parts: Parts,
    open: impl FnOnce(Parts) -> Sanctum,
    shipped: Option<aqua::seed::Shipped>,
    opus: impl FnOnce(Arc<Sanctum>, Arc<Compendium>) -> Opus,
) -> Home {
    let (owners, tasks) = (Arc::new(Owners::default()), Arc::new(Handed::default()));
    let steps = Arc::new(Steps::default());
    let parts = Parts {
        catalog: opus::ops::declare(aqua::ops::declare(parts.catalog)),
        handlers: owners.clone(),
        fences: steps.clone(),
        tasks: tasks.clone(),
        ..parts
    };
    let domains = [
        compendium::DOMAIN,
        opus::DOMAIN,
        canvas::DOMAIN,
        aqua::DOMAIN,
    ];
    let sanctum = Arc::new(open(parts.with_domains(&domains)));
    let compendium = Arc::new(Shelf::default().compendium(sanctum.clone()));
    let opus = Arc::new(opus(sanctum.clone(), compendium));
    let owned = owners.of.set((sanctum.clone(), opus.clone()));
    assert!(owned.is_ok());
    let canvas = aqua::testkit::canvas(&sanctum);
    let aqua = Aqua::new(
        sanctum.clone(),
        opus.clone(),
        canvas.clone(),
        Arc::new(NoQuota),
    );
    let aqua = aqua.shipping(shipped);
    Home {
        sanctum,
        aqua: Arc::new(aqua),
        opus,
        canvas,
        runs,
        owners,
        steps,
        tasks,
        decisions: Decisions::default(),
        rights: Rights::default(),
    }
}

pub(crate) fn me() -> PersonId {
    people().seated[0]
}

pub(crate) fn raw(args: &serde_json::Value, key: &str) -> RawCall {
    RawCall {
        idem: Some(key.to_owned()),
        ..RawCall::new(to_raw_value(args).unwrap().into())
    }
}

impl Home {
    pub(crate) async fn send(
        &self,
        caller: &Caller,
        key: &str,
        args: serde_json::Value,
    ) -> Result<MessageSendAnswer, GateRejection> {
        let (first, repeat) = (self.aqua.clone(), self.aqua.clone());
        let answer = self.sanctum.gate().answer::<MessageSend>(
            caller,
            raw(&args, key),
            |call| Box::pin(async move { first.send(call).await }),
            |call| Box::pin(async move { repeat.send_repeat(call).await }),
        );
        Ok(serde_json::from_str(answer.await?.get()).unwrap())
    }

    /// `me` says `body` in their Daily thread.
    pub(crate) async fn say(&self, key: &str, body: &str) -> ThreadId {
        let me = person(me());
        let sent = self.send(&me, key, json!({ "body": body }));
        let MessageSendAnswer::Sent { thread, .. } = sent.await.unwrap();
        let ThreadRef::Own(thread) = thread else {
            panic!("it is their own")
        };
        thread
    }

    /// What happens in the next calls, between their start and their answer.
    pub(crate) fn meanwhile(&self, next: impl IntoIterator<Item = Option<Meanwhile>>) {
        self.owners.meanwhile.lock().unwrap().extend(next);
    }

    /// What happens as the next calls come, before the Gate has them.
    pub(crate) fn before(&self, next: impl IntoIterator<Item = Option<Meanwhile>>) {
        self.owners.before.lock().unwrap().extend(next);
    }

    /// What happens in the next calls once Opus has started the run, and
    /// before the Gate has written down that the call was answered.
    fn within(&self, next: impl IntoIterator<Item = Option<Meanwhile>>) {
        self.owners.within.lock().unwrap().extend(next);
    }

    /// Whether `caller` is let start a run.
    pub(crate) async fn fetches(&self, caller: &Caller) -> Result<(), Class> {
        static MADE: AtomicUsize = AtomicUsize::new(0);
        let key = format!("fetch-{}", MADE.fetch_add(1, Ordering::Relaxed));
        let args = json!({ "entry": "r:local.http", "function": "api#read", "input": {} });
        let name = OpName::parse("run.start").unwrap();
        let called = self.sanctum.gate().dispatch(caller, name, raw(&args, &key));
        called.await.map(drop).map_err(|why| why.class())
    }

    pub(crate) async fn stop(
        &self,
        who: PersonId,
        thread: ThreadId,
    ) -> Result<ThreadStopAnswer, Refusal> {
        static ASKED: AtomicUsize = AtomicUsize::new(0);
        let key = format!("stop:{}", ASKED.fetch_add(1, Ordering::Relaxed));
        self.stop_under(&key, who, thread).await
    }

    /// The stop that `key` names, the first time or again.
    async fn stop_under(
        &self,
        key: &str,
        who: PersonId,
        thread: ThreadId,
    ) -> Result<ThreadStopAnswer, Refusal> {
        let call = raw(&json!({ "thread": thread }), key);
        let (first, again) = (self.aqua.clone(), self.aqua.clone());
        let who = person(who);
        let stopped = self.sanctum.gate().answer::<ThreadStop>(
            &who,
            call,
            |call| Box::pin(async move { first.stop(call).await }),
            |call| Box::pin(async move { again.stop_repeat(call).await }),
        );
        let stopped = stopped.await.map_err(|why| why.refusal().clone())?;
        Ok(serde_json::from_str(stopped.answer.get()).unwrap())
    }

    /// The next call that starts no run is answered `answer`, having read
    /// `read`.
    pub(crate) fn tool_says(&self, answer: &serde_json::Value, read: ScopeSet) {
        self.owners.says.lock().unwrap().push_back(Ok(Answered {
            place: None,
            is_repeat: false,
            answer: to_raw_value(answer).unwrap(),
            read,
        }));
    }

    /// That call is refused so, which was told from `read`.
    pub(crate) fn tool_refuses(&self, why: Refusal, read: ScopeSet) {
        let why = GateRejection::from(why).told_from(read);
        self.owners.says.lock().unwrap().push_back(Err(why));
    }

    /// What happens once the next call that starts no run was made, before
    /// whoever made it is answered.
    pub(crate) fn before_the_answer(&self, first: Meanwhile) {
        self.owners.answering.lock().unwrap().push_back(first);
    }

    /// From here on a file a turn writes is decided by the home's own rows:
    /// its person is asked on a card of the home's, and answers that.
    pub(crate) fn judges(&self) {
        self.owners.judges.store(true, Ordering::Relaxed);
    }

    /// From here on what is there of those files is as it was after `changes`.
    pub(crate) fn is_there(&self, changes: usize) {
        self.owners.changes.store(changes, Ordering::Relaxed);
    }

    /// From here on a picture a turn looks at is one of its person's files.
    pub(crate) fn looks(&self) {
        self.owners.looks.store(true, Ordering::Relaxed);
    }

    /// Has what a turn lists of its tiles be what is there.
    pub(crate) fn answers_itself(&self) {
        assert!(self.owners.aqua.set(Arc::downgrade(&self.aqua)).is_ok());
    }

    /// The files that turns wrote, by their names.
    pub(crate) fn files_written(&self) -> Vec<String> {
        let mut written = self.owners.written.lock().unwrap().clone();
        written.sort();
        written
    }

    /// The names of the calls that started no run, as they came.
    pub(crate) fn tools_asked(&self) -> Vec<String> {
        self.calls_made().into_iter().map(|it| it.name).collect()
    }

    /// The calls that started no run, as they came.
    pub(crate) fn calls_made(&self) -> Vec<Asked> {
        self.owners.asked.lock().unwrap().clone()
    }

    /// Everything `turn` of `me`'s has drawn on, while it goes on at `fence`.
    pub(crate) async fn drawn(&self, turn: TurnId, fence: u64) -> ScopeSet {
        use arca::Tx as _;
        let read = self.sanctum.store().read(move |tx| {
            let rows = tx.read_athanor(&arca::testkit::athanor(tx, athanor_of(me())));
            aqua::ports::Fences.read_scopes(&rows, turn, Generation::new(fence).unwrap())
        });
        read.await.unwrap().expect("it goes on")
    }

    /// Everything `turn` of `me`'s had drawn on as it ended.
    pub(crate) async fn drew(&self, turn: TurnId) -> ScopeSet {
        let captured = self.sanctum.store().write(Lane::Normal, move |tx| {
            Capture::turn(tx, &arca::testkit::athanor(tx, athanor_of(me())), turn)
        });
        captured.await.unwrap().expect("it has ended").source_scopes
    }

    /// The runs of `function` that were started, by their input.
    pub(crate) fn asked_for(&self, function: &str) -> Vec<serde_json::Value> {
        let started = self.runs.started().into_iter();
        let started = started.filter(|it| it.function == function);
        let inputs = started.map(|it| serde_json::from_str(&json::write(&it.input)).unwrap());
        inputs.collect()
    }

    /// Lets the home do whatever it does by itself.
    pub(crate) async fn settles(&self) {
        let mut nothing: BoxFuture<'_, ()> = Box::pin(std::future::pending());
        assert_eq!(until_it_waits(&mut nothing).await, None);
    }

    /// The turn that was begun last, to be carried on.
    pub(crate) fn begun(&self) -> Option<Work> {
        self.tasks.0.lock().unwrap().pop()
    }

    /// That turn, carried on once.
    pub(crate) fn carried(&self) -> Option<BoxFuture<'static, Exit>> {
        self.begun().map(|work| work(Token::default()))
    }

    /// Carries on every turn there is until it ends.
    pub(crate) async fn carry(&self) {
        while let Some(turn) = self.carried() {
            assert_eq!(turn.await, Exit::Done);
        }
    }

    pub(crate) async fn events(
        &self,
        caller: &Caller,
        thread: impl Into<Named>,
        after: Option<Seq>,
    ) -> Result<Source<Event<ThreadEvent>>, Refusal> {
        let subject = json!({ "thread": thread.into().0 });
        let subject = RawSubject(to_raw_value(&subject).unwrap().into());
        let grant = self.sanctum.gate().open::<ThreadEvents>(caller, subject);
        self.aqua.events(grant.await?, after).await
    }

    /// Everything of `thread` there is to read now, as `who` reads it.
    pub(crate) async fn read(&self, who: PersonId, thread: impl Into<Named>) -> Vec<(u64, String)> {
        let events = self.events(&person(who), thread, None).await;
        waiting(&mut events.unwrap()).await
    }

    /// The fence `turn` of `who`'s is at, while it goes on.
    pub(crate) async fn fence(&self, who: PersonId, turn: TurnId) -> Option<u64> {
        use arca::Tx as _;
        let held = self.sanctum.store().read(move |tx| {
            let rows = tx.read_athanor(&arca::testkit::athanor(tx, athanor_of(who)));
            let fences = (1..10).filter_map(Generation::new);
            let held = fences.filter(|at| aqua::ports::Fences.holds(&rows, turn, *at) == Ok(true));
            Ok::<_, Refusal>(held.map(Generation::get).collect::<Vec<_>>())
        });
        held.await.unwrap().pop()
    }

    /// Where `turn` of `athanor` may act, while `fence` is of whoever carries it.
    pub(crate) async fn place(
        &self,
        athanor: AthanorId,
        turn: TurnId,
        fence: u64,
    ) -> Option<sanctum::Place> {
        use arca::Tx as _;
        let place = self.sanctum.store().read(move |tx| {
            let rows = tx.read_athanor(&arca::testkit::athanor(tx, athanor));
            aqua::ports::Fences.place(&rows, turn, Generation::new(fence).unwrap())
        });
        place.await.unwrap()
    }

    /// The run that was started at `at` completes with `answer`, and whoever
    /// waits for a run is told that one has ended.
    pub(crate) async fn answers(&self, at: usize, answer: &serde_json::Value) {
        self.runs
            .ends(self.run(at), RunEnd::Completed(value(answer)));
        let ended = self.sanctum.store().write(Lane::Normal, |tx| {
            let grant = arca::testkit::athanor(tx, athanor_of(me()));
            use arca::ScopedTx as _;
            tx.athanor(&grant).signal(arca::Head::new("opus.run.ended"));
            Ok::<_, Refusal>(())
        });
        ended.await.unwrap();
    }

    fn run(&self, at: usize) -> RunId {
        self.runs.started()[at].run
    }
}

pub(crate) struct Named(pub(crate) ThreadRef);

impl From<ThreadId> for Named {
    fn from(thread: ThreadId) -> Self {
        Self(ThreadRef::Own(thread))
    }
}

impl From<prima::SharedThreadId> for Named {
    fn from(thread: prima::SharedThreadId) -> Self {
        Self(ThreadRef::Shared(thread))
    }
}

impl From<ThreadRef> for Named {
    fn from(thread: ThreadRef) -> Self {
        Self(thread)
    }
}

/// Whether whatever a future waits for has come since it was last asked.
#[derive(Default)]
struct Woken(AtomicBool);

impl Wake for Woken {
    fn wake(self: Arc<Self>) {
        self.0.store(true, Ordering::Relaxed);
    }
}

/// Goes on with `work` until it ends, or waits for something that has not
/// happened: a home in memory has done all it was asked by then.
pub(crate) async fn until_it_waits<T>(work: &mut BoxFuture<'_, T>) -> Option<T> {
    let woken = Arc::new(Woken::default());
    let waker = Waker::from(woken.clone());
    let mut quiet = 0;
    loop {
        if let Poll::Ready(done) = work.as_mut().poll(&mut Context::from_waker(&waker)) {
            return Some(done);
        }
        // Whatever else the home does, it does each time this lets it.
        quiet = if woken.0.swap(false, Ordering::Relaxed) {
            0
        } else {
            quiet + 1
        };
        if quiet == 32 {
            return None;
        }
        tokio::task::yield_now().await;
    }
}

/// The items that are there, in a word each.
pub(crate) async fn waiting(events: &mut Source<Event<ThreadEvent>>) -> Vec<(u64, String)> {
    let mut read = Vec::new();
    loop {
        let mut next: BoxFuture<'_, _> = Box::pin(events.next());
        match until_it_waits(&mut next).await {
            Some(Some(event)) => read.push(in_a_word(event)),
            Some(None) | None => return read,
        }
    }
}

pub(crate) fn in_a_word(event: Event<ThreadEvent>) -> (u64, String) {
    let said = match event.data {
        ThreadEvent::Message(it) => match it.author {
            Author::Person(_) => format!("person: {}", it.body),
            Author::Aqua(_) => format!("aqua: {}", it.body),
            Author::Home(_) => format!("home: {}", it.body),
        },
        ThreadEvent::Turn(TurnChange { state, .. }) => format!("{state:?}"),
        ThreadEvent::Tile(tile) => format!("tile: {}: {}", tile.tile_kind, tile.title),
    };
    (event.seq.0, said)
}

pub(crate) fn lines<const N: usize>(lines: [(u64, &str); N]) -> Vec<(u64, String)> {
    lines.map(|(seq, line)| (seq, line.to_owned())).to_vec()
}

fn value(json: &serde_json::Value) -> Value {
    json::read(json.to_string().as_bytes()).unwrap()
}

pub(crate) fn ended(answer: &serde_json::Value) -> Result<RunState, Refusal> {
    Ok(RunState::Ended(RunEnd::Completed(value(answer))))
}

/// What the model reagent answers when the model says `content`.
pub(crate) fn model(content: &serde_json::Value) -> serde_json::Value {
    json!({ "ok": {
        "model": "m",
        "content": content,
        "stop-reason": "end-turn",
        "usage": {
            "input-tokens": 1, "output-tokens": 1, "cache-read-tokens": 0, "cache-write-tokens": 0
        },
    }})
}

pub(crate) fn says(text: &str) -> serde_json::Value {
    model(&json!([{ "text": text }]))
}

pub(crate) fn calls(name: &str, arguments: &str) -> serde_json::Value {
    model(&json!([
        { "text": "I will look." },
        { "tool-call": { "id": "c1", "name": name, "arguments": arguments } },
    ]))
}

pub(crate) fn reads_a_page() -> serde_json::Value {
    let input = json!({ "url": "https://example.com" });
    let call = json!({ "entry": "r:local.http:2.0.4", "function": "api#read", "input": input });
    calls("run-start", &call.to_string())
}

#[tokio::test]
async fn a_message_is_answered_with_what_a_tool_found() {
    let page = json!({ "ok": { "title": "Example", "content": "Hello from the web" } });
    let script = Scripted::default()
        .then(ended(&reads_a_page()))
        .then(ended(&page))
        .then(ended(&says("It says hello.")));
    let home = home(script);
    let thread = home.say("k1", "What does example.com say?").await;
    // Whoever watches sees it begin, and then only what is new.
    let mut watched = home.events(&person(me()), thread, None).await.unwrap();
    let asked = "person: What does example.com say?";
    let seen = waiting(&mut watched).await;
    assert_eq!(seen, lines([(1, asked), (2, "Working")]));
    home.carry().await;
    let answer = [(3, "aqua: It says hello."), (4, "Answered")];
    assert_eq!(waiting(&mut watched).await, lines(answer));
    // Whoever comes later is told where the turn is, and not where it was.
    let whole = lines([(1, asked), answer[0], answer[1]]);
    assert_eq!(home.read(me(), thread).await, whole);

    let started = home.runs.started();
    let named: Vec<_> = started
        .iter()
        .map(|run| (run.entry.to_string(), run.function.as_str()))
        .collect();
    let brain = ("r:local.openai".to_owned(), prima::model::CHAT);
    let http = ("r:local.http:2.0.4".to_owned(), "api#read");
    assert_eq!(named, [brain.clone(), http, brain]);
    // The brain is told what it said, what it asked for and what that found.
    let told = json::write(&started[2].input);
    for part in [
        "I will look.",
        r#""tool-call-id":"c1""#,
        "Hello from the web",
    ] {
        assert!(told.contains(part), "{part}: {told}");
    }
    // Every run was a step's, under a key of its own, and was answered.
    let written = home.decisions.written();
    let runs = written.iter().filter(|it| it.named == "run.start");
    let keys: Vec<_> = runs
        .map(|it| {
            assert_eq!(it.ended, Some(Ok(())));
            it.idem.as_deref().unwrap().rsplit_once(':').unwrap().1
        })
        .collect();
    assert_eq!(keys, ["1", "2", "3"]);
}

/// A turn that is told why a call was not made has read what that was told
/// from, as it has of an answer.
#[tokio::test]
async fn a_turn_has_read_what_a_refusal_was_told_from() {
    let script = Scripted::default()
        .then(ended(&calls("note-list", "{}")))
        .then(ended(&says("It is taken.")));
    let home = home(script);
    let studio = ScopeId::Shared(prima::SharedThreadId::mint(1, [9; 10]));
    let taken = Refusal::new(Class::Conflict, Reason::new("taken"), "Someone has it.");
    home.tool_refuses(taken, ScopeSet::from_iter([studio]));
    let thread = home.say("k1", "Read it").await;
    home.carry().await;
    assert_eq!(home.tools_asked(), ["note.list"]);
    let told = json::write(&home.runs.started()[1].input);
    assert!(told.contains("Someone has it."), "{told}");
    let own = ScopeId::Athanor(athanor_of(me()));
    let read = home.drew(turn(&home, thread).await).await;
    assert_eq!(read, ScopeSet::from_iter([own, studio]));
}

/// The turn of what `me` was told last.
pub(crate) async fn turn(home: &Home, thread: ThreadId) -> TurnId {
    let mut events = home.events(&person(me()), thread, None).await.unwrap();
    loop {
        if let ThreadEvent::Turn(turn) = events.next().await.unwrap().data {
            return turn.id;
        }
    }
}

/// Why the last turn of `thread` gave no answer, as `me` is told.
pub(crate) async fn unanswered(home: &Home, thread: ThreadId) -> Option<Unanswered> {
    last_change(home, thread).await.why
}

/// What `me` reads last of the turns of `thread`.
pub(crate) async fn last_change(home: &Home, thread: ThreadId) -> TurnChange {
    let mut events = home.events(&person(me()), thread, None).await.unwrap();
    let mut last = None;
    loop {
        let mut next: BoxFuture<'_, _> = Box::pin(events.next());
        match until_it_waits(&mut next).await {
            Some(Some(event)) => {
                if let ThreadEvent::Turn(turn) = event.data {
                    last = Some(turn);
                }
            }
            Some(None) | None => return last.expect("there was a turn"),
        }
    }
}

/// Every turn of `thread`, in the order `me` reads them.
pub(crate) async fn turns_of(home: &Home, thread: ThreadId) -> Vec<TurnId> {
    let mut events = home.events(&person(me()), thread, None).await.unwrap();
    let mut found = Vec::new();
    loop {
        let mut next: BoxFuture<'_, _> = Box::pin(events.next());
        match until_it_waits(&mut next).await {
            Some(Some(event)) => {
                if let ThreadEvent::Turn(turn) = event.data {
                    found.push(turn.id);
                }
            }
            Some(None) | None => return found,
        }
    }
}

#[tokio::test]
async fn only_whoever_carries_a_turn_calls_as_it() {
    let home = home(Scripted::default().then(Ok(RunState::Running)));
    let thread = home.say("k1", "Hi").await;
    let id = turn(&home, thread).await;
    let calls = async |who, fence: u64| {
        let claim = TurnClaim::new(id, Generation::new(fence).unwrap(), who, None);
        home.fetches(&Caller::Turn(claim)).await
    };
    // One who has not taken it over, and another person.
    for (who, fence) in [(me(), 2), (me(), 3), (people().seated[1], 1)] {
        assert_eq!(calls(who, fence).await, Err(Class::Stale));
    }
    assert_eq!(calls(me(), 1).await, Ok(()));
    home.stop(me(), thread).await.unwrap();
    assert_eq!(calls(me(), 1).await, Err(Class::Stale));
    assert_eq!(calls(me(), 2).await, Err(Class::Stale));
}

#[tokio::test]
async fn a_stop_before_an_answer_lands_leaves_nothing_of_the_answer() {
    let home = home(Scripted::default().then(Ok(RunState::Running)));
    let thread = home.say("k1", "Hi").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    // The brain has answered, and nobody has written that yet.
    let end = RunEnd::Completed(value(&says("Hello.")));
    home.runs.ends(home.run(0), end);
    let ThreadStopAnswer::Stopped { turn: stopped } = home.stop(me(), thread).await.unwrap() else {
        panic!("it was going on")
    };
    assert_eq!(turn(&home, thread).await, stopped);
    let read = lines([(1, "person: Hi"), (3, "Stopped")]);
    assert_eq!(home.read(me(), thread).await, read);
    // Whoever carried it on finds that, and says nothing of it.
    home.answers(0, &says("Hello.")).await;
    assert_eq!(carried.await, Exit::Done);
    assert_eq!(home.read(me(), thread).await, read);
    assert!(home.carried().is_none());
    let again = home.stop(me(), thread).await.unwrap();
    assert_eq!(again, ThreadStopAnswer::Idle {});
}

#[tokio::test]
async fn a_stop_that_comes_again_ends_nothing_that_began_since() {
    let script = Scripted::default()
        .then(Ok(RunState::Running))
        .then(Ok(RunState::Running));
    let home = home(script);
    let thread = home.say("k1", "Hi").await;
    let first = home.stop_under("stop", me(), thread).await.unwrap();
    assert!(matches!(first, ThreadStopAnswer::Stopped { .. }));
    home.say("k2", "And now?").await;
    let again = home.stop_under("stop", me(), thread).await.unwrap();
    assert_eq!(again, ThreadStopAnswer::Idle {});
    let of_its_own = home.stop(me(), thread).await.unwrap();
    assert!(matches!(of_its_own, ThreadStopAnswer::Stopped { .. }));
}

#[tokio::test]
async fn a_stop_while_a_run_is_being_started_ends_that_run() {
    // Whether it goes on by then or has answered already.
    for state in [Ok(RunState::Running), ended(&says("Hello."))] {
        let home = Arc::new(home(Scripted::default().then(state)));
        let thread = home.say("k1", "Hi").await;
        let stops = home.clone();
        let stop: Meanwhile = Box::new(move || {
            Box::pin(async move {
                let stopped = stops.stop(me(), thread).await.unwrap();
                assert!(matches!(stopped, ThreadStopAnswer::Stopped { .. }));
            })
        });
        home.meanwhile([Some(stop)]);
        home.carry().await;
        let read = lines([(1, "person: Hi"), (3, "Stopped")]);
        assert_eq!(home.read(me(), thread).await, read);
        let run = home.runs.view(home.run(0)).unwrap();
        assert!(matches!(run.state, RunState::Ended(_)), "{run:?}");
        assert_eq!(home.runs.started().len(), 1);
    }
}

#[tokio::test]
async fn a_stop_ends_the_run_its_turn_waits_for() {
    let script = Scripted::default()
        .then(ended(&reads_a_page()))
        .then(Ok(RunState::Running));
    let home = home(script);
    let thread = home.say("k1", "Hi").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    let stopped = home.stop(me(), thread).await.unwrap();
    assert!(matches!(stopped, ThreadStopAnswer::Stopped { .. }));
    let page = home.runs.view(home.run(1)).unwrap();
    assert_eq!(page.state, RunState::Ended(RunEnd::Stopped));
    assert_eq!(carried.await, Exit::Done);
    assert_eq!(home.runs.started().len(), 2);
}

/// Whoever looks after what is kept of runs asks which of them a turn has
/// still to read.
#[tokio::test]
async fn a_run_is_waited_for_while_its_turn_goes_on_and_no_longer() {
    let script = Scripted::default()
        .then(ended(&reads_a_page()))
        .then(Ok(RunState::Running));
    let home = home(script);
    let thread = home.say("k1", "Hi").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    let waits = async |at: usize| {
        let run = home.run(at);
        let read = home.sanctum.store().read(move |tx| {
            let grant = arca::testkit::athanor(tx, athanor_of(me()));
            opus::ports::RunReaders::waits(&aqua::ports::Readers, &tx.athanor(&grant), run)
        });
        read.await.unwrap()
    };
    // For its hour, and nobody waits in another thread.
    let until = async |thread: ThreadId| {
        let read = home.sanctum.store().read(move |tx| {
            let grant = arca::testkit::athanor(tx, athanor_of(me()));
            let rows = tx.athanor(&grant);
            opus::ports::RunReaders::waits_until(&aqua::ports::Readers, &rows, thread)
        });
        read.await.unwrap()
    };
    let hour = arca::testkit::EPOCH.0 + 60 * 60 * 1_000;
    assert_eq!(until(thread).await, Some(hour));
    assert_eq!(until(ThreadId::mint(1, [9; 10])).await, None);
    // The brain's own run is over and read, and the page's is not.
    assert_eq!((waits(0).await, waits(1).await), (false, true));
    home.stop(me(), thread).await.unwrap();
    assert_eq!((waits(0).await, waits(1).await), (false, false));
    assert_eq!(until(thread).await, None);
    assert_eq!(carried.await, Exit::Done);
}

#[tokio::test(start_paused = true)]
async fn the_turn_deadline_ends_the_run_it_waits_for() {
    let hour = std::time::Duration::from_secs(60 * 60);
    let home = home(Scripted::default().then(Ok(RunState::Running)));
    let thread = home.say("k1", "Hi").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    let run = home.run(0);

    tokio::time::advance(hour - std::time::Duration::from_secs(1)).await;
    assert_eq!(until_it_waits(&mut carried).await, None);
    tokio::time::advance(std::time::Duration::from_secs(1)).await;
    assert_eq!(until_it_waits(&mut carried).await, Some(Exit::Done));
    assert_eq!(
        home.read(me(), thread).await,
        lines([(1, "person: Hi"), (3, "Failed")])
    );
    assert_eq!(
        home.runs.view(run).unwrap().state,
        RunState::Ended(RunEnd::Stopped)
    );
}

#[tokio::test(start_paused = true)]
async fn the_turn_deadline_refuses_a_late_answer() {
    let clock = arca::testkit::clock();
    let parts = Parts {
        clock: clock.clone(),
        ..Parts::default()
    };
    let runs = Scripted::default().then(Ok(RunState::Running));
    let home = home_with(runs, parts, None);
    let thread = home.say("k1", "Hi").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);

    clock.advance_ms(60 * 60 * 1_000);
    home.answers(0, &says("Too late.")).await;
    assert_eq!(until_it_waits(&mut carried).await, Some(Exit::Done));
    let device = sanctum::testing::by_device(me());
    let mut events = home.events(&device, thread, None).await.unwrap();
    assert_eq!(
        waiting(&mut events).await,
        lines([(1, "person: Hi"), (3, "Failed")])
    );
}

#[tokio::test]
async fn a_stop_after_the_answer_landed_changes_nothing() {
    let home = home(Scripted::default().then(ended(&says("Hello."))));
    let thread = home.say("k1", "Hi").await;
    home.carry().await;
    let read = lines([(1, "person: Hi"), (3, "aqua: Hello."), (4, "Answered")]);
    assert_eq!(home.read(me(), thread).await, read);
    let mut watched = home.events(&person(me()), thread, Some(Seq(4))).await;
    let watched = watched.as_mut().unwrap();
    let stopped = home.stop(me(), thread).await.unwrap();
    assert_eq!(stopped, ThreadStopAnswer::Idle {});
    assert_eq!(home.read(me(), thread).await, read);
    assert_eq!(waiting(watched).await, []);
}

#[tokio::test]
async fn a_message_sent_twice_is_one_and_is_answered_once() {
    let home = home(Scripted::default().then(ended(&says("Hello."))));
    let hi = json!({ "body": "Hi" });
    let first = home.send(&person(me()), "k1", hi.clone()).await.unwrap();
    home.carry().await;
    let again = home.send(&person(me()), "k1", hi.clone()).await.unwrap();
    assert_eq!(again, first);
    assert!(home.carried().is_none());
    let changed = home
        .send(&person(me()), "k1", json!({ "body": "Ho" }))
        .await;
    assert_eq!(changed.unwrap_err().class(), Class::Conflict);
    let MessageSendAnswer::Sent { thread, seq, .. } = first.clone();
    assert_eq!(seq, 1);
    assert_eq!(home.read(me(), thread).await.len(), 3);

    // The same words under the same key are another person's own.
    let other = person(people().seated[1]);
    let theirs = home.send(&other, "k1", hi.clone()).await.unwrap();
    assert_ne!(theirs, first);
    assert_eq!(home.send(&other, "k1", hi.clone()).await.unwrap(), theirs);
    // And nobody is told once they have signed out.
    let (caller, sign_out) = signed_in(me());
    let caller = Caller::from(caller);
    sign_out.cancel();
    let refused = home.send(&caller, "k1", hi).await.unwrap_err();
    assert_eq!(refused.class(), Class::Unauthenticated);
}

#[tokio::test]
async fn what_is_said_while_a_turn_goes_on_is_answered_after_it() {
    let script = Scripted::default()
        .then(ended(&says("One.")))
        .then(ended(&says("Two.")));
    let home = home(script);
    let thread = home.say("k1", "First").await;
    let turn = home.carried().unwrap();
    assert_eq!(home.say("k2", "Second").await, thread);
    // A thread has one turn at a time.
    assert!(home.carried().is_none());
    assert_eq!(turn.await, Exit::Done);
    home.carry().await;
    let read = [
        (1, "person: First"),
        (3, "person: Second"),
        (4, "aqua: One."),
        (5, "Answered"),
        (7, "aqua: Two."),
        (8, "Answered"),
    ];
    assert_eq!(home.read(me(), thread).await, lines(read));
    // The second is asked last, after what was answered to the first.
    let asked = home.runs.started()[1].input.clone();
    let told = asked.get("request").unwrap().get("messages").unwrap();
    let told = json::write(told);
    let order = ["First", "One.", "Second"].map(|said| told.find(said).unwrap());
    assert!(order.is_sorted(), "{told}");
}

#[tokio::test]
async fn pending_messages_over_the_model_limit_are_answered_in_order() {
    let script = Scripted::default()
        .then(Ok(RunState::Running))
        .then(ended(&says("First group.")))
        .then(ended(&says("Next group.")));
    let home = home(script);
    let thread = home.say("first", "Begin.").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    for n in 1..=9 {
        let body = format!("Pending {n}: {}", "a".repeat(29_980));
        assert_eq!(home.say(&format!("pending-{n}"), &body).await, thread);
    }
    home.answers(0, &says("Begun.")).await;
    assert_eq!(carried.await, Exit::Done);
    home.carry().await;

    let started = home.runs.started();
    assert_eq!(started.len(), 3);
    let first = json::write(&started[1].input);
    let rest = json::write(&started[2].input);
    let order = (1..=8).map(|n| first.find(&format!("Pending {n}:")).unwrap());
    assert!(order.is_sorted());
    assert!(!first.contains("Pending 9:"));
    assert!(rest.contains("Pending 9:"));
}

const HISTORY_NOTICE: &str = "aqua: I left out some of your earlier messages to fit this request.";

fn history_answers() -> Scripted {
    (0..8).fold(Scripted::default(), |script, _| {
        script.then(ended(&says("Noted.")))
    })
}

async fn long_history(home: &Home) -> ThreadId {
    let body = "a".repeat(30_000);
    let mut thread = home.say("history-0", &body).await;
    home.carry().await;
    for n in 1..8 {
        thread = home.say(&format!("history-{n}"), &body).await;
        home.carry().await;
    }
    assert!(
        !home
            .read(me(), thread)
            .await
            .iter()
            .any(|(_, body)| body == HISTORY_NOTICE)
    );
    thread
}

#[tokio::test]
async fn no_history_notice_is_said_when_the_key_is_refused() {
    let home = home(history_answers().then(Ok(RunState::Running)));
    let thread = long_history(&home).await;
    assert_eq!(home.say("current", &"b".repeat(30_000)).await, thread);
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    let waiting = home.read(me(), thread).await;
    home.answers(
        8,
        &json!({ "err": { "kind": "secret-denied", "message": "No key." } }),
    )
    .await;
    assert_eq!(carried.await, Exit::Done);

    let read = home.read(me(), thread).await;
    assert!(
        !waiting
            .iter()
            .chain(&read)
            .any(|(_, body)| body == HISTORY_NOTICE)
    );
    assert_eq!(read.last().unwrap().1, "Failed");
    assert_eq!(
        unanswered(&home, thread).await,
        Some(Unanswered::KeyMissing)
    );
}

#[tokio::test]
async fn a_turn_says_once_when_older_person_messages_are_left_out() {
    let script = history_answers()
        .then(ended(&reads_a_page()))
        .then(ended(&json!({ "ok": "A page" })))
        .then(Ok(RunState::Running));
    let home = home(script);
    sanctum::testing::resident(&home.sanctum, me()).await;
    let thread = long_history(&home).await;
    assert_eq!(home.say("current", &"b".repeat(30_000)).await, thread);
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    let waiting = home.read(me(), thread).await;
    assert!(!waiting.iter().any(|(_, body)| body == HISTORY_NOTICE));

    let id = *turns_of(&home, thread).await.last().unwrap();
    assert_eq!(home.fence(me(), id).await, Some(1));
    drop(carried);
    aqua::testkit::recovers(&home.aqua).await;
    assert_eq!(home.fence(me(), id).await, Some(2));
    home.answers(10, &says("Checked.")).await;
    home.carry().await;

    let read = home.read(me(), thread).await;
    assert_eq!(
        read.iter()
            .filter(|(_, body)| body == HISTORY_NOTICE)
            .count(),
        1
    );
    let end: Vec<_> = read
        .iter()
        .rev()
        .take(3)
        .map(|(_, body)| body.as_str())
        .collect();
    assert_eq!(end, ["Answered", "aqua: Checked.", HISTORY_NOTICE]);
    assert_eq!(home.runs.started().len(), 11);
}

#[tokio::test]
async fn a_turn_nobody_carries_on_is_ended_by_the_next_message() {
    let script = Scripted::default()
        .then(Ok(RunState::Running))
        .then(ended(&says("Hello.")));
    let home = home(script);
    let thread = home.say("k1", "Hi").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    // The home is closed on it.
    drop(carried);
    home.say("k2", "Still there?").await;
    let left = home.runs.view(home.run(0)).unwrap();
    assert_eq!(left.state, RunState::Ended(RunEnd::Stopped));
    home.carry().await;
    let read = [
        (1, "person: Hi"),
        (3, "person: Still there?"),
        (4, "Stopped"),
        (6, "aqua: Hello."),
        (7, "Answered"),
    ];
    assert_eq!(home.read(me(), thread).await, lines(read));
}

#[tokio::test]
async fn a_turn_that_starts_over_goes_on_where_it_was() {
    let home = home(Scripted::default().then(Ok(RunState::Running)));
    let thread = home.say("k1", "Hi").await;
    let work = home.begun().unwrap();
    let mut carried = work(Token::default());
    assert_eq!(until_it_waits(&mut carried).await, None);
    // Whoever did it is gone, and is given another start.
    drop(carried);
    let mut carried = work(Token::default());
    assert_eq!(until_it_waits(&mut carried).await, None);
    home.answers(0, &says("Hello.")).await;
    assert_eq!(carried.await, Exit::Done);
    // It asked once.
    assert_eq!(home.runs.started().len(), 1);
    let read = lines([(1, "person: Hi"), (3, "aqua: Hello."), (4, "Answered")]);
    assert_eq!(home.read(me(), thread).await, read);
}

#[tokio::test]
async fn a_step_two_carry_on_lands_once() {
    let script = Scripted::default()
        .then(Ok(RunState::Running))
        .then(ended(&json!({ "ok": "Hello" })))
        .then(ended(&says("Hello.")));
    let home = home(script);
    let thread = home.say("k1", "Hi").await;
    let work = home.begun().unwrap();
    let mut both = [work(Token::default()), work(Token::default())];
    for carried in &mut both {
        assert_eq!(until_it_waits(carried).await, None);
    }
    home.answers(0, &reads_a_page()).await;
    let [one, other] = both;
    assert_eq!(tokio::join!(one, other), (Exit::Done, Exit::Done));
    // One brain, one page, and the brain again.
    assert_eq!(home.runs.started().len(), 3);
    let read = lines([(1, "person: Hi"), (3, "aqua: Hello."), (4, "Answered")]);
    assert_eq!(home.read(me(), thread).await, read);
}

/// Something that happens in a call once the test says so, or has no more to
/// say.
pub(crate) fn held_up() -> (oneshot::Sender<()>, Option<Meanwhile>) {
    let (goes_on, waits) = oneshot::channel();
    let meanwhile: Meanwhile = Box::new(move || Box::pin(async move { drop(waits.await) }));
    (goes_on, Some(meanwhile))
}

#[tokio::test]
async fn whoever_is_late_with_a_step_neither_lands_it_nor_ends_the_turn_for_another() {
    const WHY: Refusal = Refusal::new(Class::Unavailable, Reason::new("test"), "Not now.");
    let script = Scripted::default()
        .then(Ok(RunState::Running))
        .then(Err(WHY))
        .then(Ok(RunState::Running))
        .then(ended(&says("Two.")));
    let home = home(script);
    let thread = home.say("k1", "Hi").await;
    let work = home.begun().unwrap();
    let first = Arc::new(tokio::sync::Mutex::new(work(Token::default())));
    assert_eq!(until_it_waits(&mut *first.lock().await).await, None);

    // Its page is refused, and both hear of it. While the late one hears it
    // the first carries the turn on to the step after.
    let ahead = first.clone();
    let (went, is_ahead) = oneshot::channel();
    let (goes_on, waits) = held_up();
    let goes_ahead: Meanwhile = Box::new(move || {
        Box::pin(async move {
            goes_on.send(()).unwrap();
            assert_eq!(until_it_waits(&mut *ahead.lock().await).await, None);
            went.send(()).unwrap();
        })
    });
    home.meanwhile([waits, Some(goes_ahead)]);
    home.answers(0, &reads_a_page()).await;
    assert_eq!(until_it_waits(&mut *first.lock().await).await, None);
    let mut late = work(Token::default());
    assert_eq!(until_it_waits(&mut late).await, None);
    is_ahead.await.unwrap();
    assert_eq!(until_it_waits(&mut late).await, Some(Exit::Done));
    assert_eq!(home.runs.started().len(), 2);

    // The turn is still the first's: a message waits for its end, and does
    // not end it.
    home.say("k2", "Ho").await;
    assert!(home.begun().is_none());
    let brain = home.runs.view(home.run(1)).unwrap();
    assert_eq!(brain.state, RunState::Running);
    home.answers(1, &says("One.")).await;
    let done = until_it_waits(&mut *first.lock().await).await;
    assert_eq!(done, Some(Exit::Done));
    home.carry().await;
    let read = [
        (1, "person: Hi"),
        (3, "person: Ho"),
        (4, "aqua: One."),
        (5, "Answered"),
        (7, "aqua: Two."),
        (8, "Answered"),
    ];
    assert_eq!(home.read(me(), thread).await, lines(read));
}

/// Where a run's start is held up when its turn ends.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Start {
    /// The Gate does not have the call yet.
    Asked,
    /// It has started, and nobody has heard which run that is.
    Made,
}

impl Home {
    /// Holds the next run's start up there, until what is answered here is
    /// told to go on.
    fn holds_up(&self, start: Start) -> oneshot::Sender<()> {
        let (goes_on, waits) = held_up();
        match start {
            Start::Asked => self.before([waits]),
            Start::Made => self.meanwhile([waits]),
        }
        goes_on
    }

    /// What became of the first run, if one was started.
    fn first(&self) -> Option<RunState> {
        let started = self.runs.started();
        started
            .first()
            .map(|it| self.runs.view(it.run).unwrap().state)
    }
}

const STOPPED: RunState = RunState::Ended(RunEnd::Stopped);

#[tokio::test]
async fn a_stop_ends_what_is_being_started_and_the_turn_opens_nothing_after() {
    for (start, there) in [
        (Start::Asked, true),
        (Start::Made, true),
        (Start::Made, false),
    ] {
        let script = Scripted::default()
            .then(Ok(RunState::Running))
            .then(Ok(RunState::Running));
        let home = home(script);
        let thread = home.say("k1", "Hi").await;
        let id = turn(&home, thread).await;
        let goes_on = home.holds_up(start);
        let mut carried = home.carried().unwrap();
        assert_eq!(until_it_waits(&mut carried).await, None);
        assert_eq!(home.fence(me(), id).await, Some(1));
        // Whether whoever carries it on is still there or not.
        let carried = there.then_some(carried);

        let stopped = home.stop(me(), thread).await.unwrap();
        assert_eq!(stopped, ThreadStopAnswer::Stopped { turn: id });
        // At once, in the stop's own transaction, and not when it is heard
        // of.
        let ended = (start == Start::Made).then_some(STOPPED);
        assert_eq!(home.first(), ended);
        for goes_on in [None, Some(goes_on)] {
            if let Some(goes_on) = goes_on {
                goes_on.send(()).unwrap();
                home.settles().await;
            }
            for fence in 1..=6 {
                let step = TurnClaim::new(id, Generation::new(fence).unwrap(), me(), None);
                assert_eq!(home.fetches(&Caller::Turn(step)).await, Err(Class::Stale));
            }
        }
        if let Some(carried) = carried {
            assert_eq!(carried.await, Exit::Done);
        }
        assert_eq!(home.first(), ended);
        assert_eq!(home.fence(me(), id).await, None);
        let read = lines([(1, "person: Hi"), (3, "Stopped")]);
        assert_eq!(home.read(me(), thread).await, read);
    }
}

#[tokio::test]
async fn a_message_after_whoever_carried_the_turn_is_gone_is_answered_and_ends_its_run() {
    for start in [Start::Asked, Start::Made] {
        let mut script = Scripted::default();
        if start == Start::Made {
            script = script.then(Ok(RunState::Running));
        }
        let home = home(script.then(ended(&says("Hello."))));
        let thread = home.say("k1", "Hi").await;
        let goes_on = home.holds_up(start);
        let mut carried = home.carried().unwrap();
        assert_eq!(until_it_waits(&mut carried).await, None);
        drop(carried);

        home.say("k2", "Still there?").await;
        let ended = (start == Start::Made).then_some(STOPPED);
        assert_eq!(home.first(), ended);
        goes_on.send(()).unwrap();
        home.settles().await;
        assert_eq!(home.first(), ended);
        home.carry().await;
        let read = [
            (1, "person: Hi"),
            (3, "person: Still there?"),
            (4, "Stopped"),
            (6, "aqua: Hello."),
            (7, "Answered"),
        ];
        assert_eq!(home.read(me(), thread).await, lines(read));
    }
}

#[tokio::test]
async fn a_turn_told_to_leave_off_while_a_run_is_being_started_leaves_it_to_its_end() {
    let home = home(Scripted::default().then(Ok(RunState::Running)));
    let thread = home.say("k1", "Hi").await;
    let goes_on = home.holds_up(Start::Made);
    let (canceller, token) = Token::new();
    let mut carried = home.begun().unwrap()(token);
    assert_eq!(until_it_waits(&mut carried).await, None);
    canceller.cancel();
    assert_eq!(carried.await, Exit::Done);
    goes_on.send(()).unwrap();
    home.settles().await;
    assert_eq!(home.first(), Some(RunState::Running));
    home.stop(me(), thread).await.unwrap();
    assert_eq!(home.first(), Some(STOPPED));
}

#[tokio::test]
async fn a_brain_whose_start_nobody_heard_of_goes_on_for_nobody() {
    let home = home(Scripted::default().then(Ok(RunState::Running)));
    let thread = home.say("k1", "Hi").await;
    home.owners.loses.store(true, Ordering::Relaxed);
    home.carry().await;
    assert_eq!(home.first(), Some(STOPPED));
    let read = lines([(1, "person: Hi"), (3, "Failed")]);
    assert_eq!(home.read(me(), thread).await, read);
}

#[tokio::test]
async fn a_call_still_being_made_is_waited_for_by_whoever_starts_over() {
    let home = home(Scripted::default().then(ended(&says("Hello."))));
    let thread = home.say("k1", "Hi").await;
    let work = home.begun().unwrap();
    let (goes_on, waits) = held_up();
    home.within([waits]);
    let mut carried = work(Token::default());
    assert_eq!(until_it_waits(&mut carried).await, None);
    drop(carried);
    // The next asks again and again, and is no fault of the home's.
    let mut carried = work(Token::default());
    assert_eq!(until_it_waits(&mut carried).await, None);
    goes_on.send(()).unwrap();
    home.settles().await;
    assert_eq!(carried.await, Exit::Done);
    assert_eq!(home.runs.started().len(), 1);
    let read = lines([(1, "person: Hi"), (3, "aqua: Hello."), (4, "Answered")]);
    assert_eq!(home.read(me(), thread).await, read);
}

/// A home on `clock` whose turn waits for a run that has come to an answer
/// by now, on a disk that has no room any more.
async fn answered_on_a_full_disk(clock: &arca::testkit::Clock) -> (Home, ThreadId, Work) {
    let parts = Parts {
        clock: clock.clone(),
        ..Parts::default()
    };
    let runs = Scripted::default().then(Ok(RunState::Running));
    let home = home_of(runs, parts, |parts| AllowGate::default().sanctum(parts));
    has_first(&home);
    let thread = home.say("k1", "Hi").await;
    let work = home.begun().unwrap();
    let mut carried = work(Token::default());
    assert_eq!(until_it_waits(&mut carried).await, None);
    home.answers(0, &says("Hello.")).await;
    clock.leave_free(0);
    arca::testkit::look_at_disk(home.sanctum.store());
    drop(carried);
    (home, thread, work)
}

/// What a turn of a home whose disk is full comes to is never the home's end:
/// it is tried again while there may be room soon, and then the turn is over.
#[tokio::test(start_paused = true)]
async fn a_turn_that_cannot_be_written_ends_and_faults_nothing() {
    let clock = arca::testkit::clock();
    let (home, thread, work) = answered_on_a_full_disk(&clock).await;
    let began = tokio::time::Instant::now();
    assert_eq!(work(Token::default()).await, Exit::Done);
    let tried = began.elapsed();
    assert!(tried > std::time::Duration::from_secs(20), "{tried:?}");
    assert!(tried < std::time::Duration::from_secs(60), "{tried:?}");
    // Nobody stopped it, and its person is told what keeps it from answering.
    let read = lines([(1, "person: Hi"), (3, "Failed")]);
    assert_eq!(home.read(me(), thread).await, read);
    assert_eq!(unanswered(&home, thread).await, Some(Unanswered::NoRoom));
    // Once there is room, whatever is said next is answered.
    clock.leave_free(1 << 40);
    arca::testkit::look_at_disk(home.sanctum.store());
    home.say("k2", "Hello?").await;
    assert!(home.begun().is_some());
}

#[tokio::test(start_paused = true)]
async fn a_turn_goes_on_where_there_is_room_again() {
    let clock = arca::testkit::clock();
    let (home, thread, work) = answered_on_a_full_disk(&clock).await;
    let mut carried = work(Token::default());
    let soon = std::time::Duration::from_secs(2);
    let waits = tokio::time::timeout(soon, &mut carried).await;
    assert!(waits.is_err());
    clock.leave_free(1 << 40);
    arca::testkit::look_at_disk(home.sanctum.store());
    assert_eq!(carried.await, Exit::Done);
    let read = lines([(1, "person: Hi"), (3, "aqua: Hello."), (4, "Answered")]);
    assert_eq!(home.read(me(), thread).await, read);
}

/// Told to leave off while it waits to try again, it does so at once. So does
/// one whose home is another's by then, which nobody here may write to.
#[tokio::test(start_paused = true)]
async fn a_turn_that_waits_for_room_leaves_off_when_the_home_closes() {
    let clock = arca::testkit::clock();
    let (home, thread, work) = answered_on_a_full_disk(&clock).await;
    let (canceller, token) = Token::new();
    let mut carried = work(token);
    let soon = std::time::Duration::from_secs(5);
    assert!(tokio::time::timeout(soon, &mut carried).await.is_err());
    let told = tokio::time::Instant::now();
    canceller.cancel();
    assert_eq!(carried.await, Exit::Done);
    assert_eq!(told.elapsed(), std::time::Duration::ZERO);
    let read = lines([(1, "person: Hi"), (2, "Working")]);
    assert_eq!(home.read(me(), thread).await, read);
    // Its lease runs out.
    clock.pass_ms(15_000);
    assert_eq!(work(Token::default()).await, Exit::Done);
    assert_eq!(told.elapsed(), std::time::Duration::ZERO);
}

/// A home that opens on a disk with no room takes over what it can once
/// there is some: it asks again for a while, and leaves nothing for the
/// opening after it that it could take itself.
#[tokio::test(start_paused = true)]
async fn a_home_that_opens_where_there_is_no_room_takes_its_turns_over_once_there_is() {
    let clock = arca::testkit::clock();
    let (home, thread, work) = answered_on_a_full_disk(&clock).await;
    // Nothing of the opening before it is in anybody's hand.
    drop(work);
    let mut opening: BoxFuture<'_, ()> = Box::pin(aqua::testkit::recovers(&home.aqua));
    let soon = std::time::Duration::from_secs(2);
    assert!(tokio::time::timeout(soon, &mut opening).await.is_err());
    assert!(home.begun().is_none());
    clock.leave_free(1 << 40);
    arca::testkit::look_at_disk(home.sanctum.store());
    opening.await;
    home.carry().await;
    let read = lines([(1, "person: Hi"), (3, "aqua: Hello."), (4, "Answered")]);
    assert_eq!(home.read(me(), thread).await, read);
}

#[tokio::test]
async fn a_turn_told_to_leave_off_stays_as_it_is_in_its_rows() {
    let home = home(Scripted::default().then(Ok(RunState::Running)));
    let thread = home.say("k1", "Hi").await;
    let (canceller, token) = Token::new();
    let mut carried = home.begun().unwrap()(token);
    assert_eq!(until_it_waits(&mut carried).await, None);
    canceller.cancel();
    assert_eq!(carried.await, Exit::Done);
    let read = lines([(1, "person: Hi"), (2, "Working")]);
    assert_eq!(home.read(me(), thread).await, read);
    // Its person can still end it.
    let stopped = home.stop(me(), thread).await.unwrap();
    assert!(matches!(stopped, ThreadStopAnswer::Stopped { .. }));
}

#[tokio::test]
async fn a_turn_goes_on_after_the_session_it_was_asked_in_ended() {
    let script = Scripted::default()
        .then(Ok(RunState::Running))
        .then(ended(&json!({ "ok": "Hello" })))
        .then(ended(&says("Hello.")));
    let home = home(script);
    let (phone, sign_out) = signed_in(me());
    let sent = home
        .send(&phone.into(), "k1", json!({ "body": "Hi" }))
        .await;
    let MessageSendAnswer::Sent { thread, .. } = sent.unwrap();
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    sign_out.cancel();
    home.answers(0, &reads_a_page()).await;
    assert_eq!(carried.await, Exit::Done);
    // What came after was called and written too.
    assert_eq!(home.runs.started().len(), 3);
    let read = lines([(1, "person: Hi"), (3, "aqua: Hello."), (4, "Answered")]);
    assert_eq!(home.read(me(), thread).await, read);
}

#[tokio::test]
async fn a_turn_does_nothing_more_once_the_home_let_its_person_go() {
    let script = Scripted::default()
        .then(Ok(RunState::Running))
        .then(ended(&says("Hello.")));
    let home = home(script);
    let thread = home.say("k1", "Hi").await;
    let turn = turn(&home, thread).await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    home.rights.deny(me());
    assert_eq!(until_it_waits(&mut carried).await, Some(Exit::Done));
    home.answers(0, &reads_a_page()).await;
    // Its brain asked for a page, and nobody got it or wrote that down.
    assert_eq!(home.runs.started().len(), 1);
    assert_eq!(home.fence(me(), turn).await, Some(1));
}

#[tokio::test]
async fn a_brain_that_does_not_answer_fails_the_turn_and_says_nothing() {
    let refused = |class, reason| Refusal::new(class, Reason::new(reason), "sk-secret");
    let failed = |class, reason| Ok(RunState::Ended(RunEnd::Failed(refused(class, reason))));
    let declined = |kind: &str| {
        let declined = json!({ "err": { "kind": kind, "message": "sk-secret" } });
        ended(&declined)
    };
    let failures = [
        (declined("secret-denied"), Unanswered::KeyMissing),
        (declined("authentication"), Unanswered::KeyRefused),
        (declined("unknown-model"), Unanswered::ModelUnknown),
        (declined("invalid-request"), Unanswered::NotTaken),
        (declined("rate-limited"), Unanswered::ToldToWait),
        (declined("overloaded"), Unanswered::ProviderSilent),
        (declined("no such kind"), Unanswered::NothingSaid),
        (ended(&says(" ")), Unanswered::NothingSaid),
        (
            Ok(RunState::Ended(RunEnd::Lapsed)),
            Unanswered::NobodyAllowed,
        ),
        (Ok(RunState::Ended(RunEnd::Stopped)), Unanswered::RunStopped),
        // The request may have gone through, and nobody is told to repeat it.
        (
            Ok(RunState::Ended(RunEnd::Uncertain)),
            Unanswered::ModelUnsure,
        ),
        (
            Err(refused(Class::Uncertain, "answer_lost")),
            Unanswered::ModelUnsure,
        ),
        (
            Err(refused(Class::InvalidArgument, "model_key_elsewhere")),
            Unanswered::KeyElsewhere,
        ),
        // Its reagent ran, and broke, or ran out of time.
        (
            failed(Class::Unavailable, "run_failed"),
            Unanswered::NothingSaid,
        ),
        (failed(Class::Timeout, "run_timed_out"), Unanswered::TooLong),
        (failed(Class::Unavailable, "test"), Unanswered::NothingRuns),
        (failed(Class::Internal, "test"), Unanswered::Fault),
        // Whatever took too long may well be there the next time.
        (failed(Class::Timeout, "store_timeout"), Unanswered::Fault),
        (
            Err(refused(Class::NotFound, "entry_not_found")),
            Unanswered::ReagentMissing,
        ),
        (
            Err(refused(Class::NotFound, "entry_not_active")),
            Unanswered::ReagentOff,
        ),
        (
            Err(refused(Class::NotFound, "version_unusable")),
            Unanswered::ReagentUnusable,
        ),
    ];
    for (failure, why) in failures {
        let home = home(Scripted::default().then(failure));
        let thread = home.say("k1", "Hi").await;
        home.carry().await;
        let read = lines([(1, "person: Hi"), (3, "Failed")]);
        assert_eq!(home.read(me(), thread).await, read, "{why:?}");
        assert_eq!(unanswered(&home, thread).await, Some(why));
    }
}

/// Whoever looks after the home is told the home's own name for why a turn came
/// to nothing, where its person is told no more than that nothing runs or that
/// something went wrong: how often it was so, and no word of what was said.
#[tokio::test]
async fn why_a_turn_failed_is_named_where_its_person_is_told_no_more() {
    let failed = |class, reason| {
        let why = Refusal::new(class, Reason::new(reason), "sk-secret");
        Ok(RunState::Ended(RunEnd::Failed(why)))
    };
    let script = Scripted::default()
        .then(failed(Class::Unavailable, "locus_unavailable"))
        .then(failed(Class::Timeout, "run_timed_out"))
        .then(failed(Class::Internal, "No name: sk-secret"))
        .then(failed(Class::Unavailable, "locus_unavailable"));
    let home = home(script);
    let told = home.aqua.unexplained();
    for key in ["k1", "k2", "k3", "k4"] {
        home.say(key, "Hi").await;
        home.carry().await;
    }
    let all = [("locus_unavailable", 2), ("unnamed", 1)];
    let all = all.map(|(why, times)| (why.to_owned(), times));
    assert_eq!(*told.borrow(), BTreeMap::from(all));
}

/// A home that stood still for a moment throws no message back: whichever of a
/// turn's transactions runs past its time, the Gate's own among them, it is done
/// again, its model is asked once, and its person has their answer.
#[tokio::test(start_paused = true)]
async fn a_message_is_answered_whichever_transaction_of_its_turn_runs_over() {
    for others in 0.. {
        let home = home(Scripted::default().then(ended(&says("Hello."))));
        let thread = home.say("k1", "Hi").await;
        let store = home.sanctum.store();
        arca::testkit::runs_over(store, others);
        home.carry().await;
        let is_last = arca::testkit::none_ran_over(store);
        let why = unanswered(&home, thread).await;
        assert_eq!(why, None, "the one after {others}");
        let read = lines([(1, "person: Hi"), (3, "aqua: Hello."), (4, "Answered")]);
        assert_eq!(home.read(me(), thread).await, read, "{others}");
        assert_eq!(home.runs.started().len(), 1, "{others}");
        if is_last {
            assert!(others > 3, "{others}");
            break;
        }
    }
}

/// A model that was not asked, since its person did not allow that, is told apart
/// from a provider that did not answer, whatever its reagent makes of it.
#[tokio::test]
async fn a_model_its_person_did_not_allow_is_not_told_as_its_provider() {
    for (not_allowed, kind, why) in [
        (
            Some(NotAllowed::Denied),
            "provider-error",
            Unanswered::SaidNo,
        ),
        (
            Some(NotAllowed::Unanswered),
            "provider-error",
            Unanswered::NobodyAllowed,
        ),
        (
            Some(NotAllowed::Denied),
            "authentication",
            Unanswered::SaidNo,
        ),
        (None, "provider-error", Unanswered::ProviderSilent),
    ] {
        let home = home(Scripted::default().then(Ok(RunState::Running)));
        let thread = home.say("k1", "Hi").await;
        let mut carried = home.carried().unwrap();
        assert_eq!(until_it_waits(&mut carried).await, None);
        if let Some(why) = not_allowed {
            home.runs.was_not_allowed(why);
        }
        let declined = json!({ "err": { "kind": kind, "message": "No." } });
        home.answers(0, &declined).await;
        assert_eq!(carried.await, Exit::Done);
        assert_eq!(unanswered(&home, thread).await, Some(why));
    }
}

/// One answer takes so many steps and so long, and no more: its person is
/// told which it was. Of a turn that answered no reason is told.
#[tokio::test]
async fn a_turn_that_is_spent_or_takes_too_long_says_so() {
    let mut script = Scripted::default();
    for _ in 0..16 {
        script = script.then(ended(&calls("rm-rf", "{}")));
    }
    let home = home(script.then(ended(&says("Hello."))));
    let thread = home.say("k1", "Hi").await;
    home.carry().await;
    assert_eq!(unanswered(&home, thread).await, Some(Unanswered::Spent));
    home.say("k2", "Go on").await;
    home.carry().await;
    assert_eq!(unanswered(&home, thread).await, None);

    let clock = arca::testkit::clock();
    let parts = Parts {
        clock: clock.clone(),
        ..Parts::default()
    };
    let home = home_with(Scripted::default(), parts, None);
    let thread = home.say("k1", "Hi").await;
    clock.advance_ms(61 * 60 * 1_000);
    home.carry().await;
    // Their session is over by then as well, and they read it in this one.
    clock.set_back_ms(61 * 60 * 1_000);
    assert_eq!(unanswered(&home, thread).await, Some(Unanswered::TooLong));
}

/// What was looked at for one question goes with it, and none of it can be left
/// out: once that is more than a model takes, its person is told to ask for
/// less at once.
#[tokio::test]
async fn a_question_that_cannot_be_made_to_fit_says_so() {
    let mut script = Scripted::default();
    for _ in 0..12 {
        script = script.then(ended(&calls("note-list", "{}")));
    }
    let home = home(script);
    for _ in 0..12 {
        home.tool_says(&json!({ "read": "a".repeat(32_000) }), ScopeSet::new());
    }
    let thread = home.say("k1", "Read it all").await;
    home.carry().await;
    assert_eq!(unanswered(&home, thread).await, Some(Unanswered::TooMuch));
}

#[tokio::test]
async fn a_call_that_cannot_be_made_is_told_to_the_brain() {
    let unknown = model(&json!([
        { "tool-call": { "id": "c1", "name": "rm -rf", "arguments": "{}" } },
    ]));
    let cases = [
        (calls("run-start", "{"), "arguments couldn't be read"),
        (
            calls("run-start", r#"{"entry":1}"#),
            "“entry” isn't in the right form.",
        ),
        (unknown, "no such tool"),
    ];
    for (asks, why) in cases {
        let script = Scripted::default()
            .then(ended(&asks))
            .then(ended(&says("I could not.")));
        let home = home(script);
        let thread = home.say("k1", "Hi").await;
        home.carry().await;
        let [_, second] = &home.runs.started()[..] else {
            panic!("only the brain runs")
        };
        let told = json::write(&second.input);
        assert!(
            told.contains(why) && told.contains(r#""is-error":true"#),
            "{told}"
        );
        assert_eq!(home.read(me(), thread).await.len(), 3);
    }
}

#[tokio::test]
async fn a_thread_is_its_persons_and_nobody_elses() {
    let home = home(Scripted::default().then(ended(&says("Hello."))));
    let thread = home.say("k1", "Between us").await;
    let other = people().seated[1];
    let theirs = json!({ "thread": thread, "body": "Let me in" });
    let sent = home.send(&person(other), "k1", theirs).await;
    assert_eq!(sent.unwrap_err().class(), Class::NotFound);
    let stopped = home.stop(other, thread).await.unwrap_err();
    assert_eq!(stopped.class, Class::NotFound);
    let read = home.events(&person(other), thread, None).await.map(drop);
    assert_eq!(read.unwrap_err().class, Class::NotFound);
    home.carry().await;
    assert_eq!(home.read(me(), thread).await.len(), 3);
}

#[tokio::test]
async fn a_shared_thread_holds_what_people_say_and_no_turn() {
    let home = home(Scripted::default());
    let shared = ThreadRef::Shared(people().thread);
    let [me, other, _] = people().seated;
    for (who, body) in [(me, "Hi"), (other, "Ho")] {
        let say = json!({ "thread": shared, "body": body });
        let first = home.send(&person(who), "k1", say.clone()).await.unwrap();
        let again = home.send(&person(who), "k1", say).await.unwrap();
        assert_eq!(again, first);
    }
    assert!(home.carried().is_none());
    for who in [me, other] {
        let read = lines([(1, "person: Hi"), (2, "person: Ho")]);
        assert_eq!(home.read(who, shared).await, read);
    }
    let outside = person(people().administrator);
    let read = home.events(&outside, shared, None).await.map(drop);
    assert_eq!(read.unwrap_err().class, Class::NotFound);
}

#[tokio::test]
async fn a_stream_waits_for_what_is_new_and_ends_with_its_session() {
    let home = home(Scripted::default());
    let thread = home.say("k1", "Hi").await;
    let (caller, sign_out) = signed_in(me());
    let mut events = home
        .events(&caller.into(), thread, Some(Seq(2)))
        .await
        .unwrap();
    let mut next: BoxFuture<'static, _> = Box::pin(async move {
        let next = events.next().await;
        (next, events)
    });
    assert!(until_it_waits(&mut next).await.is_none());
    home.say("k2", "Ho").await;
    let (event, mut events) = next.await;
    assert_eq!(event.unwrap().seq, Seq(3));
    // What was read before the right ended does not go out after it.
    let (caller, sign_out_elsewhere) = signed_in(me());
    let mut elsewhere = home.events(&caller.into(), thread, None).await.unwrap();
    assert!(elsewhere.next().await.is_some());
    sign_out_elsewhere.cancel();
    assert!(elsewhere.next().await.is_none());
    let mut last: BoxFuture<'static, _> = Box::pin(async move { events.next().await });
    assert!(until_it_waits(&mut last).await.is_none());
    sign_out.cancel();
    assert!(last.await.is_none());
}

#[tokio::test]
async fn a_reader_who_missed_more_than_is_sent_again_is_told_so() {
    let home = home(Scripted::default());
    let shared = ThreadRef::Shared(people().thread);
    for number in 0..502 {
        let say = json!({ "thread": shared, "body": "Hi" });
        let key = format!("k{number}");
        assert!(home.send(&person(me()), &key, say).await.is_ok());
    }
    let read = home.read(me(), shared).await;
    assert_eq!((read.len(), read[0].0, read[499].0), (500, 3, 502));
    let from = async |after| home.events(&person(me()), shared, Some(Seq(after))).await;
    assert!(from(2).await.is_ok());
    assert_eq!(from(1).await.map(drop).unwrap_err().class, Class::Stale);
}

/// A chat reads what was said and done from it alone. However much else its
/// person says in the same thread, it missed nothing by that, and nor did it by
/// much of its own that is there to be read. It did where some of that is further
/// back than whoever comes anew is told, and goes on from where they do.
#[tokio::test]
async fn a_chat_misses_nothing_by_what_is_said_elsewhere() {
    let home = home(Scripted::default());
    let chat = channel(prima::StandingId::mint(1, [1; 10]), me());
    let says = async |who: &Caller, from: usize, many: usize| {
        for number in from..from + many {
            let key = format!("k{number}");
            let sent = home.send(who, &key, json!({ "body": "Hi" })).await;
            assert!(sent.is_ok());
        }
    };
    let thread = home.say("k", "Hello").await;
    says(&chat, 0, 1).await;
    let whole = home.events(&chat, thread, None).await.unwrap();
    let its = waiting(&mut { whole }).await;
    assert!(!its.is_empty());
    let last = Some(Seq(its.last().unwrap().0));
    let after = async |after| home.events(&chat, thread, after).await;
    says(&person(me()), 1, 510).await;
    assert!(waiting(&mut after(last).await.unwrap()).await.is_empty());
    let missed = home.events(&person(me()), thread, last).await.map(drop);
    assert_eq!(missed.unwrap_err().class, Class::Stale);

    says(&chat, 511, 100).await;
    let anew = waiting(&mut after(None).await.unwrap()).await;
    assert!(anew.len() >= 100 && anew[0].0 > 510);
    assert_eq!(waiting(&mut after(last).await.unwrap()).await, anew);

    says(&person(me()), 611, 510).await;
    let missed = after(last).await.map(drop);
    assert_eq!(missed.unwrap_err().class, Class::Stale);
    let mut fresh = after(None).await.unwrap();
    assert!(waiting(&mut fresh).await.is_empty());
    let through = fresh.from().unwrap();
    assert!(through > Seq(anew.last().unwrap().0));
    let mut resumed = after(Some(through)).await.unwrap();
    assert!(waiting(&mut resumed).await.is_empty());
}

#[tokio::test]
async fn what_was_said_and_done_is_captured_with_what_it_was_drawn_from() {
    let elsewhere = ScopeId::Shared(people().thread);
    let script = Scripted::default()
        .then(ended(&reads_a_page()))
        .then(ended(&json!({ "ok": "Hello" })))
        .then(ended(&says("Hello.")));
    let home = home(script);
    let thread = home.say("k1", "Hi").await;
    let turn = turn(&home, thread).await;
    let capture = async |turn: TurnId| {
        let captured = home.sanctum.store().write(Lane::Normal, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor_of(me()));
            Capture::turn(tx, &grant, turn)
        });
        captured.await.unwrap()
    };
    assert!(capture(turn).await.is_none());
    home.carry().await;
    let captured = capture(turn).await.unwrap();
    assert_eq!(captured.text, "Called run.start. Answered.");
    let own = ScopeSet::from_iter([ScopeId::Athanor(athanor_of(me()))]);
    assert_eq!(captured.source_scopes, own);
    assert!(!captured.source_scopes.contains(&elsewhere));

    let mut events = home.events(&person(me()), thread, None).await.unwrap();
    let mut said = Vec::new();
    while let Event {
        data: ThreadEvent::Message(message),
        ..
    } = events.next().await.unwrap()
    {
        said.push(message.id);
    }
    let messages = home.sanctum.store().write(Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor_of(me()));
        let other = arca::testkit::athanor(tx, athanor_of(people().seated[1]));
        let seat = arca::testkit::seated(tx, people().thread, me());
        for id in &said {
            assert!(Capture::message(tx, &other, *id)?.is_none());
            assert!(Capture::shared_message(tx, &seat, *id)?.is_none());
        }
        let read = said.iter().map(|id| Capture::message(tx, &grant, *id));
        read.collect::<Result<Vec<_>, Refusal>>()
    });
    let messages: Vec<_> = messages.await.unwrap().into_iter().flatten().collect();
    let kinds: Vec<_> = messages
        .iter()
        .map(|it| (it.kind, it.text.as_str()))
        .collect();
    assert_eq!(
        kinds,
        [(MessageKind::Person, "Hi"), (MessageKind::Aqua, "Hello.")]
    );
    assert_eq!(messages[0].source_scopes, ScopeSet::new());
    assert_eq!(messages[1].source_scopes, own);
}

/// A tool that is no run is answered at once, and its answer names whose rows
/// it was read from: the turn has read them, and so has what it says after.
#[tokio::test]
async fn what_a_tool_was_read_from_is_read_by_the_turn_that_asked_it() {
    let [lent, shared] = [
        ScopeId::Athanor(athanor_of(people().seated[1])),
        ScopeId::Shared(people().thread),
    ];
    let script = Scripted::default()
        .then(ended(&calls("note-list", "{}")))
        .then(ended(&says("It says hello.")));
    let home = home(script);
    let read = ScopeSet::from_iter([lent, shared]);
    home.tool_says(&json!({ "found": "Hello" }), read);
    let thread = home.say("k1", "Hi").await;
    let turn = turn(&home, thread).await;
    home.carry().await;
    assert!(home.owners.says.lock().unwrap().is_empty());
    let captured = home.sanctum.store().write(Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor_of(me()));
        Capture::turn(tx, &grant, turn)
    });
    let captured = captured.await.unwrap().unwrap();
    assert_eq!(captured.text, "Called note.list. Answered.");
    let own = ScopeId::Athanor(athanor_of(me()));
    let read = ScopeSet::from_iter([own, lent, shared]);
    assert_eq!(captured.source_scopes, read);
    let told = json::write(&home.runs.started()[1].input);
    assert!(told.contains("Hello"), "{told}");
}

#[tokio::test]
async fn a_paired_chat_is_answered_as_its_person_is() {
    let home = home(Scripted::default().then(ended(&says("Hello."))));
    let chat = channel(prima::StandingId::mint(1, [1; 10]), me());
    let sent = home.send(&chat, "k1", json!({ "body": "Hi" })).await;
    let MessageSendAnswer::Sent { thread, .. } = sent.unwrap();
    home.carry().await;
    let read = lines([(1, "person: Hi"), (3, "aqua: Hello."), (4, "Answered")]);
    assert_eq!(home.read(me(), thread).await, read);
}

/// What is said under a key of thirty days ago is another message: it is said,
/// and nobody is told that the last one was.
#[tokio::test]
async fn a_message_under_a_key_that_is_free_again_is_said() {
    let clock = arca::testkit::clock();
    let parts = Parts {
        clock: clock.clone(),
        ..Parts::default()
    };
    let home = home_with(Scripted::default(), parts, None);
    let says = async |body: &str| {
        // By their device: no session lasts as long.
        let me = sanctum::testing::by_device(me());
        let sent = home.send(&me, "k1", json!({ "body": body }));
        let sent = sent.await.map_err(|why| why.class())?;
        Ok::<_, Class>(serde_json::to_value(sent).unwrap())
    };
    let first = says("Hello.").await.unwrap();
    assert_eq!(says("Hello.").await.as_ref(), Ok(&first));
    assert_eq!(says("Good morning.").await, Err(Class::Conflict));
    clock.advance_ms(sanctum::IDEMPOTENCY_RETENTION_MS);
    let second = says("Good morning.").await.unwrap();
    assert_ne!(second, first);
    assert_eq!(says("Good morning.").await, Ok(second));
}
