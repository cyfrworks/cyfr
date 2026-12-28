// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home as Emissary finds one: a Sanctum that decides by its own rows, the
//! shipped entries, runs that go as a test says, and a thread with somebody
//! else's Aqua in it. And whatever is outside, over connections in memory.

use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock, Weak};
use std::time::Duration;

use arca::testkit::Clock;
use std::net::IpAddr;

use arca::{Head, Lane, ScopedTx};
use compendium::ops::{
    BuildToolchains, EntrySearch, FrameHandlers, FrameOpen, FramePage, FramePrefs, FramePut,
    FrameState, LayoutChanges, LayoutPut, RegistrySet, SourceWrite,
};
use compendium::testkit::{EveryThread, FakeBuilds};
use compendium::{Compendium, Shipped};
use emissary::testkit::{Folder, prism};
use emissary::{AsyncConn, Dials, Emissary, Release, ShellBundle, Site};
use opus::ops::{
    FeedList, FeedValues, FileList, FileWrite, ProgramCreate, ProgramList, ProgramOutput,
    RunEvents, RunHandlers, RunList, RunStart, RunsChanges, RunsHandlers, ScheduleList,
    ScheduleRunsChanges, ScheduleRunsHandlers, ScheduleSet, SchedulesChanges, SchedulesHandlers,
    ToolserverList, UsageRead, WebhookList,
};
use opus::testkit::Scripted;
use opus::{EgressPolicy, Opus, RUN_ENDED, RunEnd};
use prima::chat::ChatBridge;
use prima::digest::Digest;
use prima::link::{LinkSecret, PeerKey};
use prima::op::{
    Bounded, CallerClass, Door, Effect, OutOfBounds, Reduces, Replay, ScopeClass, StreamKind,
};
use prima::task::{BoxFuture, Canceller, Computing, Tasks, Token, Work};
use prima::{
    AcceptedIngress, Actor, CardId, Catalog, Class, EntryRef, Generation, Ingress, OpDecl, OpName,
    Operation, PersonId, Plane, Reason, Refusal, RunId, Seq, StandingId, Stream, StreamDecl,
    StreamName, ThreadRef, TurnId,
};
use sanctum::cards::{Checked, Fact, Line, LineKind};
use sanctum::ops::{
    AthanorGet, ChannelCreate, ChannelHandlers, ChannelList, ChannelPair, ChannelRevoke,
    ChannelUpdate, DecisionList, DoorList, InvitationCreate, InvitationHandlers, PairingHandlers,
    PairingSettle, PairingWaiting, SessionEnd, SessionHandlers, SessionList, SessionLock,
    SessionUnlock, SettingsGet, ShareList, SharedThreadCreate, SystemAnswers, SystemCards,
    SystemHandlers, SystemSettle, VaultHandlers, VaultIntake, VaultList, VaultPut,
};
use sanctum::testing::{
    Account, Directory, FakeCustody, LiveGate, NoQuota, Parts, alice, bob, carol,
};
use sanctum::{
    Addresses, Admitted, BegunBy, Caller, Dispatch, Event, Gate, Grant, Handlers, Items, Outcome,
    RawCall, Repeat, Sanctum, Source, Subscribe, Subscription, unrepeatable,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream, duplex};
use tokio::sync::{mpsc, watch};
use tokio::time::timeout;

/// Where the test's home is reached, as its browser says it.
pub const HOST: &str = "localhost:4000";
pub const ORIGIN: &str = "http://localhost:4000";
pub const ACCOUNTS: &str = "https://accounts.example";
/// The one thread there is, with the one turn in it and what its person
/// says there, by the ids `contracts/vectors/sync_wire.json` has for them.
pub const THREAD: &str = "thr_01a09fee-045b-770b-b745-a62792bb8798";
pub const TURN: &str = "turn_01a09fee-045b-770b-b745-a62792bb8798";
pub const MESSAGE: &str = "msg_01a09fee-045b-770b-b745-a62792bb8798";
pub const WEATHER: &str = "t:local.weather-lookup:0.5.0";
/// The home's private name through the link, and the secret the link
/// service opens its control channel with.
pub const LINKED: &str = "h-xeypbemm44chehc5.localhost:4000";
pub const LINK_SECRET: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

/// The installation whose tunnel key is `byte` all over.
pub fn peer(byte: u8) -> PeerKey {
    PeerKey::parse(&format!("{byte:02x}").repeat(32)).unwrap()
}

/// Bob, with a device his account's log lists.
pub fn bob_and_device() -> Account {
    bob().with_its_device("bob-recovery")
}

/// Starts work on the test's own runtime, and counts what of it is not
/// done yet.
#[derive(Clone, Default)]
pub struct Spawned(Arc<AtomicUsize>);

impl Tasks for Spawned {
    fn effect(&self, _name: &'static str, work: BoxFuture<'static, ()>) {
        let going = self.0.clone();
        going.fetch_add(1, Ordering::Relaxed);
        tokio::spawn(async move {
            work.await;
            going.fetch_sub(1, Ordering::Relaxed);
        });
    }

    fn computes(&self, _name: &'static str, work: Computing) {
        work();
    }

    fn run(&self, _name: &'static str, work: Work) {
        tokio::spawn(work(Token::default()));
    }
}

/// `message.send`, `thread.stop` and `thread.events`, by the names Aqua
/// declares them under. No type of Aqua's is here to be named.
pub struct Send;
pub struct Stop;
pub struct Events;
/// What HTTP's door alone takes, as `canvas.asset` is declared.
pub struct Piece;

/// What the program these homes are opened by is built of.
pub const BUILT: Release = Release {
    catalog: "sha256:fb23884bfdafee4e38d2ff6cfe7f7d4b53d0aaa2329115c43da5ffa2724241a5",
    version: "2.0.0",
};

#[derive(Deserialize, Serialize)]
#[serde(remote = "Self", deny_unknown_fields)]
pub struct SendArgs {
    /// The thread it is said in, which a caller may leave to its home.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thread: Option<ThreadRef>,
    pub body: String,
    /// What is attached to it, which nobody here looks into.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub attachments: Option<Vec<Value>>,
}

#[derive(Deserialize, Serialize)]
#[serde(remote = "Self", deny_unknown_fields)]
pub struct OfThread {
    pub thread: ThreadRef,
}

// Arguments are an object, as every operation's are.
prima::object_only!(SendArgs);
prima::object_only!(OfThread);

macro_rules! unbounded {
    ($($args:ty),+) => {$(
        impl Bounded for $args {
            fn check(&self) -> Result<(), OutOfBounds> {
                Ok(())
            }
        }
    )+};
}
unbounded!(SendArgs, OfThread);

const fn declared(name: OpName, scope: ScopeClass, replay: Replay) -> OpDecl {
    OpDecl {
        name,
        owner: "test",
        effect: Effect::Write,
        planes: &[Plane::External],
        turn_approval: None,
        caller: CallerClass::Any,
        scope,
        kernel_only: false,
        door: Door::Sync,
        requestable: false,
        fresh: None,
        replay,
        reduces_authority: Reduces::No,
        recorded: true,
        resource: None,
        labels: &[],
        summary: "",
        args_schema: None,
        title: "Act",
        sentence: None,
    }
}

impl Operation for Send {
    const NAME: OpName = OpName::declared("message.send");
    const DECL: &'static OpDecl = &declared(Self::NAME, ScopeClass::Thread, Replay::Keyed);
    type Args = SendArgs;
    type Answer = Value;

    fn thread(_args: &SendArgs) -> Option<ThreadRef> {
        None
    }
}

impl Operation for Stop {
    const NAME: OpName = OpName::declared("thread.stop");
    const DECL: &'static OpDecl = &declared(Self::NAME, ScopeClass::Athanor, Replay::Safe);
    type Args = OfThread;
    type Answer = Value;

    fn thread(_args: &OfThread) -> Option<ThreadRef> {
        None
    }
}

impl Operation for Piece {
    const NAME: OpName = OpName::declared("thread.piece");
    const DECL: &'static OpDecl = &{
        let mut decl = declared(Self::NAME, ScopeClass::Athanor, Replay::Safe);
        decl.door = Door::Http;
        decl
    };
    type Args = OfThread;
    type Answer = Value;

    fn thread(_args: &OfThread) -> Option<ThreadRef> {
        None
    }
}

impl Stream for Events {
    const NAME: StreamName = StreamName::declared("thread.events");
    const DECL: &'static StreamDecl = &StreamDecl {
        name: Self::NAME,
        owner: "test",
        lane: prima::op::Lane::Interactive,
        kind: StreamKind::Journal,
        replay_items: 500,
        planes: &[Plane::External],
        caller: CallerClass::Any,
        scope: ScopeClass::Thread,
        kernel_only: false,
    };
    type Subject = OfThread;
    type Item = Value;

    fn thread(subject: &OfThread) -> Option<ThreadRef> {
        Some(subject.thread)
    }
}

/// What a page does with cards of its thread, and the link it opens of one,
/// each as whoever owns them is asked.
pub struct ActsOnCards;
pub struct OpensLink;
pub struct ReadsCards;

/// What is asked of the cards of a thread, whatever that is.
#[derive(Deserialize, Serialize)]
#[serde(remote = "Self")]
pub struct OnCards {
    pub thread: ThreadRef,
    #[serde(flatten)]
    pub rest: serde_json::Map<String, Value>,
}
prima::object_only!(OnCards);
unbounded!(OnCards);

impl Operation for ActsOnCards {
    const NAME: OpName = OpName::declared("card.act");
    const DECL: &'static OpDecl = &OpDecl {
        name: Self::NAME,
        caller: CallerClass::Person,
        replay: Replay::Safe,
        ..*Send::DECL
    };
    type Args = OnCards;
    type Answer = Value;

    fn thread(args: &OnCards) -> Option<ThreadRef> {
        Some(args.thread)
    }
}

impl Operation for OpensLink {
    const NAME: OpName = OpName::declared("card.open_link");
    const DECL: &'static OpDecl = &OpDecl {
        name: Self::NAME,
        caller: CallerClass::Person,
        replay: Replay::Safe,
        ..*Send::DECL
    };
    type Args = OnCards;
    type Answer = Value;

    fn thread(args: &OnCards) -> Option<ThreadRef> {
        Some(args.thread)
    }
}

impl Stream for ReadsCards {
    const NAME: StreamName = StreamName::declared("cards.changes");
    const DECL: &'static StreamDecl = &StreamDecl {
        name: Self::NAME,
        kind: StreamKind::Projection,
        replay_items: 0,
        ..*Events::DECL
    };
    type Subject = OfThread;
    type Item = Value;

    fn thread(subject: &OfThread) -> Option<ThreadRef> {
        Some(subject.thread)
    }
}

/// The cards of every thread: what was asked of them, and what is answered.
#[derive(Default)]
pub struct Cards {
    /// Each call and each reading, by its name and with all it said.
    asked: Mutex<Vec<(String, Value)>>,
    /// What the next calls are answered, in order.
    answers: Mutex<std::collections::VecDeque<Value>>,
    /// What every reader is told, in order.
    told: watch::Sender<Vec<Value>>,
}

impl Cards {
    /// What was asked since this was last looked at.
    pub fn asked(&self) -> Vec<(String, Value)> {
        std::mem::take(&mut self.asked.lock().unwrap())
    }

    pub fn answers(&self, next: Value) {
        self.answers.lock().unwrap().push_back(next);
    }

    pub fn tells(&self, items: impl IntoIterator<Item = Value>) {
        self.told.send_modify(|told| told.extend(items));
    }

    fn meets(&self, name: &str, args: &OnCards) -> Value {
        let mut said = args.rest.clone();
        said.insert("thread".to_owned(), json!(args.thread));
        self.asked
            .lock()
            .unwrap()
            .push((name.to_owned(), Value::Object(said)));
        let next = self.answers.lock().unwrap().pop_front();
        next.unwrap_or_else(|| panic!("nobody answers {name}"))
    }
}

/// What was said in the thread and by whom, each at its place from 1.
pub struct Thread {
    said: watch::Sender<Vec<Value>>,
    /// How many of the first of those are sent again no more.
    gone: AtomicU64,
    /// Cancelled once a test takes away the right the thread is read by.
    revoked: (Canceller, Token),
    /// How many calls said something, a repeat apart.
    pub sent: Mutex<Vec<String>>,
}

/// Said to whoever asks for what is sent again no more.
const FORGOTTEN: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("cursor_gone"),
    "That is further back than this is kept.",
);

impl Thread {
    pub fn say(&self, item: Value) -> u64 {
        self.said.send_modify(|said| said.push(item));
        self.said.borrow().len() as u64
    }

    /// Its person's Aqua says `body`.
    pub fn aqua_says(&self, body: &str) -> u64 {
        self.say(json!({ "message": {
            "at": 1, "author": { "aqua": "usr_1" }, "body": body, "id": "msg_2",
        } }))
    }

    pub fn turn(&self, state: &str) -> u64 {
        self.say(json!({ "turn": { "id": TURN, "state": state } }))
    }

    /// Sends the first `gone` of what was said no more.
    pub fn forgets(&self, gone: u64) {
        self.gone.store(gone, Ordering::Relaxed);
        self.said.send_modify(|_| ());
    }

    /// Takes away the right every reader of the thread reads it by.
    pub fn revokes(&self) {
        self.revoked.0.cancel();
    }
}

/// What `Cards::tells` told, to one reader.
struct Drawing {
    told: watch::Receiver<Vec<Value>>,
    after: usize,
    _grant: Grant<ReadsCards>,
}

impl Items<Event<Value>> for Drawing {
    fn next(&mut self) -> BoxFuture<'_, Option<Event<Value>>> {
        Box::pin(async move {
            loop {
                let next = self.told.borrow_and_update().get(self.after).cloned();
                if let Some(data) = next {
                    self.after += 1;
                    let seq = Seq(self.after as u64);
                    return Some(Event { seq, data });
                }
                self.told.changed().await.ok()?;
            }
        })
    }
}

struct Reading {
    thread: Arc<Thread>,
    said: watch::Receiver<Vec<Value>>,
    grant: Grant<Events>,
    after: usize,
}

impl Items<Event<Value>> for Reading {
    fn next(&mut self) -> BoxFuture<'_, Option<Event<Value>>> {
        Box::pin(async move {
            loop {
                if self.grant.revoked().is_cancelled() {
                    return None;
                }
                // Whoever fell behind what is sent again is told no more.
                if (self.after as u64) < self.thread.gone.load(Ordering::Relaxed) {
                    return None;
                }
                let next = self.said.borrow_and_update().get(self.after).cloned();
                if let Some(data) = next {
                    self.after += 1;
                    let seq = Seq(self.after as u64);
                    return Some(Event { seq, data });
                }
                self.said.changed().await.ok()?;
            }
        })
    }
}

/// Has each owner answer for its names, as `cyfrd`'s roster does.
#[derive(Default)]
struct Roster(OnceLock<Weak<Parted>>);

/// The parts of the home that answer calls.
struct Parted {
    sanctum: Arc<Sanctum>,
    compendium: Arc<Compendium>,
    opus: Arc<Opus>,
    thread: Arc<Thread>,
    cards: Arc<Cards>,
    /// Whether what the Gate lets through to nobody's handler is refused
    /// there, where it otherwise fails the test.
    reached: AtomicBool,
}

/// What a call nobody answers is refused with once the Gate let it through.
const REACHED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("nobody_answers"),
    "No test answers this.",
);

type Answered<T> = BoxFuture<'static, Result<T, Refusal>>;

/// Has each of these be decided on by the Gate, and answered by nobody: a
/// test asks for them that is to be let to none.
macro_rules! unanswered {
    ($($op_name:literal $op:ty,)+; $($stream_name:literal $stream:ty,)+) => {
        /// What a chat is to be refused, of every family there is but the two
        /// it calls into.
        pub const OPERATIONS: &[&str] = &[$($op_name),+];
        /// The same of streams.
        pub const STREAMS: &[&str] = &[$($stream_name),+];

        async fn refuses(gate: &Gate, call: Dispatch, reached: bool) -> Outcome {
            let Dispatch { caller, name, raw } = call;
            match name.as_str() {
                $($op_name => {
                    let first = move |_: Admitted<$op>| -> Answered<_> {
                        assert!(reached, "{} is let in", $op_name);
                        Box::pin(async { Err(REACHED) })
                    };
                    gate.answer::<$op>(&caller, raw, first, unrepeatable).await
                })+
                other => panic!("no test calls {other}"),
            }
        }

        async fn opens_none(gate: &Gate, asked: Subscribe) -> Refusal {
            match asked.name.as_str() {
                $($stream_name => {
                    let opened = gate.open::<$stream>(&asked.caller, asked.subject).await;
                    opened.map(drop).expect_err($stream_name)
                })+
                other => panic!("no test reads {other}"),
            }
        }
    };
}

unanswered! {
    "athanor.get" AthanorGet,
    "build.toolchains" BuildToolchains,
    "channel.list" ChannelList,
    "decision.list" DecisionList,
    "door.list" DoorList,
    "entry.search" EntrySearch,
    "feed.list" FeedList,
    "file.list" FileList,
    "file.write" FileWrite,
    "layout.put" LayoutPut,
    "pairing.waiting" PairingWaiting,
    "program.create" ProgramCreate,
    "program.list" ProgramList,
    "registry.set" RegistrySet,
    "run.list" RunList,
    "schedule.list" ScheduleList,
    "schedule.set" ScheduleSet,
    "session.list" SessionList,
    "settings.get" SettingsGet,
    "share.list" ShareList,
    "shared_thread.create" SharedThreadCreate,
    "source.write" SourceWrite,
    "system.answers" SystemAnswers,
    "toolserver.list" ToolserverList,
    "usage.read" UsageRead,
    "vault.list" VaultList,
    "webhook.list" WebhookList,
    ;
    "feed.values" FeedValues,
    "frame.state" FrameState,
    "layout.changes" LayoutChanges,
    "program.output" ProgramOutput,
    "run.events" RunEvents,
}

impl Handlers for Roster {
    fn call(&self, call: Dispatch) -> BoxFuture<'_, Outcome> {
        let of = self.0.get().and_then(Weak::upgrade).unwrap();
        Box::pin(async move {
            let gate = of.sanctum.gate();
            if OPERATIONS.contains(&call.name.as_str()) {
                let reached = of.reached.load(Ordering::Relaxed);
                return refuses(gate, call, reached).await;
            }
            let Dispatch { caller, name, raw } = call;
            macro_rules! answers {
                ($op:ty, $owner:expr, $by:path) => {{
                    let owner = $owner.clone();
                    let first = move |call: Admitted<$op>| -> Answered<_> {
                        Box::pin(async move { $by(&*owner, call).await })
                    };
                    gate.answer::<$op>(&caller, raw, first, unrepeatable).await
                }};
            }
            match name.as_str() {
                "system.settle" => {
                    let (owner, again) = (of.sanctum.clone(), of.sanctum.clone());
                    let first = move |call: Admitted<SystemSettle>| -> Answered<_> {
                        Box::pin(async move { SystemHandlers::settle(&*owner, call).await })
                    };
                    let again = move |call: Repeat<SystemSettle>| -> Answered<_> {
                        Box::pin(async move { SystemHandlers::settle_repeat(&*again, call).await })
                    };
                    gate.answer::<SystemSettle>(&caller, raw, first, again)
                        .await
                }
                "vault.intake" => answers!(VaultIntake, of.sanctum, VaultHandlers::intake),
                "vault.put" => answers!(VaultPut, of.sanctum, VaultHandlers::put),
                "channel.pair" => answers!(ChannelPair, of.sanctum, ChannelHandlers::pair),
                "channel.create" => answers!(ChannelCreate, of.sanctum, ChannelHandlers::create),
                "channel.update" => answers!(ChannelUpdate, of.sanctum, ChannelHandlers::update),
                "channel.revoke" => answers!(ChannelRevoke, of.sanctum, ChannelHandlers::revoke),
                "frame.open" => answers!(FrameOpen, of.compendium, FrameHandlers::open),
                "frame.prefs" => answers!(FramePrefs, of.compendium, FrameHandlers::prefs),
                "frame.put" => answers!(FramePut, of.compendium, FrameHandlers::put),
                "frame.page" => answers!(FramePage, of.compendium, FrameHandlers::page),
                "card.act" => {
                    let cards = of.cards.clone();
                    let first = move |call: Admitted<ActsOnCards>| -> Answered<Value> {
                        Box::pin(async move { Ok(cards.meets("card.act", call.args())) })
                    };
                    gate.answer::<ActsOnCards>(&caller, raw, first, unrepeatable)
                        .await
                }
                "card.open_link" => {
                    let cards = of.cards.clone();
                    let first = move |call: Admitted<OpensLink>| -> Answered<Value> {
                        Box::pin(async move { Ok(cards.meets("card.open_link", call.args())) })
                    };
                    gate.answer::<OpensLink>(&caller, raw, first, unrepeatable)
                        .await
                }
                "invitation.create" => {
                    answers!(InvitationCreate, of.sanctum, InvitationHandlers::create)
                }
                "pairing.settle" => {
                    let (owner, again) = (of.sanctum.clone(), of.sanctum.clone());
                    let first = move |call: Admitted<PairingSettle>| -> Answered<_> {
                        Box::pin(async move { PairingHandlers::settle(&*owner, call).await })
                    };
                    let again = move |call: Repeat<PairingSettle>| -> Answered<_> {
                        Box::pin(async move { PairingHandlers::settle_repeat(&*again, call).await })
                    };
                    gate.answer::<PairingSettle>(&caller, raw, first, again)
                        .await
                }
                "session.end" => answers!(SessionEnd, of.sanctum, SessionHandlers::end),
                "session.lock" => answers!(SessionLock, of.sanctum, SessionHandlers::lock),
                "session.unlock" => answers!(SessionUnlock, of.sanctum, SessionHandlers::unlock),
                "run.start" => answers!(RunStart, of.opus, RunHandlers::start),
                "message.send" => {
                    let (store, thread) = (of.sanctum.store().clone(), of.thread.clone());
                    let first = move |call: Admitted<Send>| -> Answered<Value> {
                        Box::pin(async move {
                            let body = call.args().body.clone();
                            let entered =
                                store.write(Lane::Normal, move |tx| call.enter(tx).map(drop));
                            entered.await?;
                            thread.sent.lock().unwrap().push(body.clone());
                            let seq = thread.say(json!({ "message": {
                                "at": 1, "author": { "person": "usr_1" }, "body": body,
                                "id": MESSAGE,
                            } }));
                            Ok(json!({ "sent": {
                                "message": MESSAGE, "seq": seq, "thread": THREAD,
                            } }))
                        })
                    };
                    let again = |_: Repeat<Send>| -> Answered<Value> {
                        Box::pin(async {
                            Ok(json!({ "sent": {
                                "message": MESSAGE, "seq": 1, "thread": THREAD,
                            } }))
                        })
                    };
                    gate.answer::<Send>(&caller, raw, first, again).await
                }
                "thread.stop" => {
                    let thread = of.thread.clone();
                    let first = move |_: Admitted<Stop>| -> Answered<Value> {
                        Box::pin(async move {
                            let last = thread.said.borrow().last().cloned();
                            let works = last.is_some_and(|it| it["turn"]["state"] == "working");
                            Ok(if works {
                                thread.turn("stopped");
                                json!({ "stopped": { "turn": TURN } })
                            } else {
                                json!({ "idle": {} })
                            })
                        })
                    };
                    gate.answer::<Stop>(&caller, raw, first, unrepeatable).await
                }
                "thread.piece" => {
                    let first = |_: Admitted<Piece>| -> Answered<Value> {
                        Box::pin(async { Ok(json!({ "piece": { "base64": "AAAA" } })) })
                    };
                    gate.answer::<Piece>(&caller, raw, first, unrepeatable)
                        .await
                }
                other => panic!("no test calls {other}"),
            }
        })
    }

    fn subscribe(&self, asked: Subscribe) -> BoxFuture<'_, Result<Subscription, Refusal>> {
        let of = self.0.get().and_then(Weak::upgrade).unwrap();
        Box::pin(async move {
            let gate = of.sanctum.gate();
            macro_rules! draws {
                ($stream:ty, $by:path) => {{
                    let grant = gate.open::<$stream>(&asked.caller, asked.subject).await?;
                    let ends = grant.ends().clone();
                    let items = $by(&*of.opus, grant, asked.after).await?;
                    Ok(Subscription::new(<$stream>::DECL, items.into_json(), ends))
                }};
            }
            match asked.name.as_str() {
                "runs.changes" => draws!(RunsChanges, RunsHandlers::changes),
                "schedules.changes" => draws!(SchedulesChanges, SchedulesHandlers::changes),
                "schedule_runs.changes" => {
                    draws!(ScheduleRunsChanges, ScheduleRunsHandlers::changes)
                }
                "cards.changes" => {
                    let grant = gate
                        .open::<ReadsCards>(&asked.caller, asked.subject)
                        .await?;
                    let read = json!({ "thread": grant.subject().thread });
                    let mut met = of.cards.asked.lock().unwrap();
                    met.push(("cards.changes".to_owned(), read));
                    let ends = grant.ends().clone();
                    let items = Drawing {
                        told: of.cards.told.subscribe(),
                        after: 0,
                        _grant: grant,
                    };
                    let items = Source::new(items).into_json();
                    Ok(Subscription::new(ReadsCards::DECL, items, ends))
                }
                "system.cards" => {
                    let grant = gate
                        .open::<SystemCards>(&asked.caller, asked.subject)
                        .await?;
                    let ends = grant.ends().clone();
                    let items = SystemHandlers::cards(&*of.sanctum, grant, asked.after).await?;
                    Ok(Subscription::new(
                        SystemCards::DECL,
                        items.into_json(),
                        ends,
                    ))
                }
                "thread.events" => {
                    let grant = gate.open::<Events>(&asked.caller, asked.subject).await?;
                    let mut ends = grant.ends().clone();
                    ends.revoked = ends.revoked.or(&of.thread.revoked.1);
                    let gone = of.thread.gone.load(Ordering::Relaxed);
                    let after = match asked.after {
                        Some(after) if after.0 < gone => return Err(FORGOTTEN),
                        Some(after) => after.0,
                        // From the first that is kept.
                        None => gone,
                    };
                    let reading = Reading {
                        thread: of.thread.clone(),
                        said: of.thread.said.subscribe(),
                        grant,
                        after: after as usize,
                    };
                    let items = Source::new(reading).into_json();
                    Ok(Subscription::new(Events::DECL, items, ends))
                }
                _ => Err(opens_none(gate, asked).await),
            }
        })
    }
}

/// Whatever attempt or step a test's line names is at work, and was begun by
/// what the test says: by nobody knows what, until it does.
#[derive(Clone, Default)]
struct AtWork(Arc<Mutex<Option<BegunBy>>>);

impl sanctum::ExecutionFences for AtWork {
    fn begun_by(
        &self,
        _rows: &arca::AthanorRead<'_, '_>,
        _execution: sanctum::Execution,
    ) -> Result<Option<BegunBy>, Refusal> {
        Ok(*self.0.lock().unwrap())
    }

    fn holds(
        &self,
        _rows: &arca::AthanorRead<'_, '_>,
        _execution: sanctum::Execution,
    ) -> Result<bool, Refusal> {
        Ok(true)
    }
}

/// Finds every host at one address, and one that is an address already where
/// a request may go, and keeps what was asked.
#[derive(Clone, Default)]
pub struct Pinned(Arc<Mutex<Vec<String>>>);

const NOT_REACHED: Refusal = Refusal::new(
    prima::Class::Forbidden,
    prima::Reason::new("not_reached"),
    "Nothing is sent there.",
);

impl Pinned {
    pub fn asked(&self) -> Vec<String> {
        self.0.lock().unwrap().clone()
    }
}

impl Addresses for Pinned {
    fn pin<'a>(
        &'a self,
        host: &'a str,
        port: u16,
    ) -> BoxFuture<'a, Result<std::net::SocketAddr, Refusal>> {
        self.0.lock().unwrap().push(host.to_owned());
        let found = match host.parse::<IpAddr>() {
            Ok(literal) => EgressPolicy::default().pick(host, [literal]),
            Err(_) => Some([192, 0, 2, 7].into()),
        };
        let found = found.map(|address| (address, port).into());
        Box::pin(async move { found.ok_or(NOT_REACHED) })
    }
}

/// Whoever a home dials is at the other end of a connection in memory.
#[derive(Clone)]
pub struct Dialed(Arc<DialedAt>);

struct DialedAt {
    dials: mpsc::UnboundedSender<Dial>,
    dialed: tokio::sync::Mutex<mpsc::UnboundedReceiver<Dial>>,
}

/// Whom it was, at which address, and what they have of it.
pub type Dial = (String, std::net::SocketAddr, DuplexStream);

impl Default for Dialed {
    fn default() -> Self {
        let (dials, dialed) = mpsc::unbounded_channel();
        let dialed = tokio::sync::Mutex::new(dialed);
        Self(Arc::new(DialedAt { dials, dialed }))
    }
}

impl Dialed {
    /// The next connection that is made.
    pub async fn next(&self) -> Dial {
        let next = async { self.0.dialed.lock().await.recv().await };
        timeout(WITHIN, next).await.expect("it is dialed").unwrap()
    }

    /// Whether nobody was dialed that no test asked for.
    pub async fn is_quiet(&self) -> bool {
        self.0.dialed.lock().await.try_recv().is_err()
    }
}

impl Dials for Dialed {
    fn dial<'a>(
        &'a self,
        host: &'a str,
        address: std::net::SocketAddr,
    ) -> BoxFuture<'a, Result<Box<dyn AsyncConn>, Refusal>> {
        let (ours, theirs) = duplex(64 * 1024);
        self.0
            .dials
            .send((host.to_owned(), address, theirs))
            .unwrap();
        Box::pin(async { Ok(Box::new(ours) as Box<dyn AsyncConn>) })
    }
}

/// What a home is told that nobody reaches, and that has only its chats.
pub fn unreached() -> Site {
    Site {
        hosts: Vec::new(),
        link_secret: None,
        directory: String::new(),
        shell: None,
        addresses: Arc::new(Pinned::default()),
        dials: Arc::new(Dialed::default()),
    }
}

pub struct House {
    pub sanctum: Arc<Sanctum>,
    pub compendium: Arc<Compendium>,
    pub opus: Arc<Opus>,
    pub runs: Scripted,
    pub thread: Arc<Thread>,
    pub cards: Arc<Cards>,
    pub custody: FakeCustody,
    pub directory: Arc<Directory>,
    pub clock: Clock,
    pub emissary: Arc<Emissary>,
    pub pinned: Pinned,
    pub dialed: Dialed,
    /// What Emissary started to finish by itself.
    effects: Spawned,
    at_work: AtWork,
    _parted: Arc<Parted>,
    _prism: Folder,
}

impl House {
    pub fn new() -> Self {
        Self::with(Scripted::default(), FakeCustody::default(), Vec::new())
    }

    /// One whose runs go as `runs` says, whose teller answers as `custody`
    /// does, and that carries chats by `bridges`.
    pub fn with(runs: Scripted, custody: FakeCustody, bridges: Vec<Box<dyn ChatBridge>>) -> Self {
        let (clock, roster) = (arca::testkit::clock(), Arc::new(Roster::default()));
        let (effects, at_work) = (Spawned::default(), AtWork::default());
        let known = [&alice(), &bob_and_device(), &carol()];
        let directory = Arc::new(Directory::holding(&known));
        let catalog = sanctum::ops::declare(Catalog::default());
        let catalog = opus::ops::declare(compendium::ops::declare(catalog));
        let parts = Parts {
            clock: clock.clone(),
            catalog: catalog
                .with::<Send>()
                .with::<Stop>()
                .with::<Piece>()
                .with::<ActsOnCards>()
                .with::<OpensLink>()
                .with_stream::<ReadsCards>()
                .with_stream::<Events>(),
            handlers: roster.clone(),
            entries: Arc::new(compendium::ports::Facts),
            directory: directory.clone(),
            // The home's own rows say whose secret signs what.
            custody: custody.unkept(),
            fences: Arc::new(at_work.clone()),
            tasks: Arc::new(Spawned::default()),
            ..Parts::default()
        };
        let domains = [compendium::DOMAIN, opus::DOMAIN, emissary::DOMAIN];
        let sanctum = Arc::new(LiveGate.sanctum(parts.with_domains(&domains)));
        let seed = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../seed");
        let compendium = Compendium::new(
            sanctum.clone(),
            Arc::new(FakeBuilds::default()),
            Arc::new(NoQuota),
            Shipped::all(&seed).unwrap(),
        );
        // Everyone has whichever thread of their own they name.
        let threads = EveryThread {
            but: None,
            crews: None,
        };
        let compendium = Arc::new(compendium.drawing(Arc::new(threads)));
        compendium.start();
        let opus = Arc::new(runs.opus(sanctum.clone(), compendium.clone()));
        let thread = Arc::new(Thread {
            said: watch::Sender::new(Vec::new()),
            gone: AtomicU64::new(0),
            revoked: Token::new(),
            sent: Mutex::default(),
        });
        let cards = Arc::new(Cards::default());
        let parted = Arc::new(Parted {
            sanctum: sanctum.clone(),
            compendium: compendium.clone(),
            opus: opus.clone(),
            thread: thread.clone(),
            cards: cards.clone(),
            reached: AtomicBool::new(false),
        });
        roster.0.set(Arc::downgrade(&parted)).unwrap();
        let (prism, pinned, dialed) = (prism(), Pinned::default(), Dialed::default());
        let site = Site {
            hosts: vec![
                (Ingress::Loopback, vec!["localhost".to_owned()]),
                (Ingress::HomeSocket, vec!["home.example".to_owned()]),
                (
                    Ingress::Proxy,
                    ["proxied.example", "home.localhost", "127.0.0.1"]
                        .map(str::to_owned)
                        .into(),
                ),
                (
                    Ingress::Tunnel,
                    vec![LINKED.split(':').next().unwrap().to_owned()],
                ),
            ],
            directory: ACCOUNTS.to_owned(),
            shell: Some(ShellBundle::read(prism.path()).unwrap()),
            link_secret: LinkSecret::parse(LINK_SECRET),
            addresses: Arc::new(pinned.clone()),
            dials: Arc::new(dialed.clone()),
        };
        let emissary = Emissary::new(
            sanctum.clone(),
            compendium.clone(),
            opus.clone(),
            bridges,
            Arc::new(effects.clone()),
            site,
            BUILT,
        );
        Self {
            sanctum,
            compendium,
            opus,
            runs,
            thread,
            cards,
            custody,
            directory,
            clock,
            emissary: Arc::new(emissary),
            pinned,
            dialed,
            effects,
            at_work,
            _parted: parted,
            _prism: prism,
        }
    }

    /// Whatever asks from here on was begun by `by`.
    pub fn begins_by(&self, by: BegunBy) {
        *self.at_work.0.lock().unwrap() = Some(by);
    }

    /// How much of what Emissary started to finish by itself goes on.
    pub fn working(&self) -> usize {
        self.effects.0.load(Ordering::Relaxed)
    }

    /// A new connection to the home, by `ingress`.
    pub fn connects(&self, ingress: Ingress) -> DuplexStream {
        let (ours, theirs) = duplex(64 * 1024);
        let emissary = self.emissary.clone();
        tokio::spawn(async move {
            let peer = prima::Peer::Process { uid: 0 };
            let accepted = AcceptedIngress::seal(ingress, peer, theirs);
            emissary.serve(accepted).await;
        });
        ours
    }

    /// Asks `request` on a connection of its own.
    pub async fn asks(&self, ingress: Ingress, request: Ask) -> Reply {
        let mut connection = self.connects(ingress);
        // A home that has refused it by its head reads no more of it.
        let _ = connection.write_all(&request.close()).await;
        let mut answer = Vec::new();
        let read = connection.read_to_end(&mut answer);
        timeout(WITHIN, read).await.expect("it answers").unwrap();
        Reply::read(&answer)
    }

    /// The same from a page of the home's own, on this machine.
    pub async fn page(&self, request: Ask) -> Reply {
        self.asks(Ingress::Loopback, request.header("origin", ORIGIN))
            .await
    }

    /// The same as the link service passes it on for the installation
    /// `peer`.
    pub async fn linked(&self, peer: PeerKey, request: Ask) -> Reply {
        self.asks(Ingress::Tunnel, request.through(peer)).await
    }

    /// Whoever `cookie` is of, as the Gate finds them.
    pub async fn caller(&self, cookie: &str) -> Caller {
        let token = prima::Secret::new(cookie.split_once('=').unwrap().1.to_owned());
        let people = self.sanctum.people();
        let caller = people.session(&token, ORIGIN, Ingress::Loopback).await;
        caller.unwrap().into()
    }

    /// An invitation of whoever `cookie` is of: its code.
    pub async fn invites(&self, cookie: &str) -> String {
        let caller = self.caller(cookie).await;
        self.invites_by(&caller).await
    }

    /// The same of whoever is signed in by `cookie` at the home's private
    /// address through the link.
    pub async fn invites_as(&self, cookie: &str) -> String {
        let token = prima::Secret::new(cookie.split_once('=').unwrap().1.to_owned());
        let at = format!("http://{LINKED}");
        let people = self.sanctum.people();
        let caller = people.session(&token, &at, Ingress::Tunnel).await;
        self.invites_by(&caller.unwrap().into()).await
    }

    async fn invites_by(&self, caller: &Caller) -> String {
        let args = serde_json::value::to_raw_value(&json!({ "label": "Bob" })).unwrap();
        let gate = self.sanctum.gate();
        let call = RawCall::new(args.into());
        let name = InvitationCreate::NAME;
        let invited = gate.dispatch(caller, name, call).await.unwrap();
        let invited: Value = serde_json::from_str(invited.answer.get()).unwrap();
        invited["invited"]["code"].as_str().unwrap().to_owned()
    }

    /// Signs `account` in as a browser does, by a setup token where nobody
    /// began here yet, and answers the cookie it keeps.
    pub async fn signs_in(&self, account: &Account) -> String {
        let is_set_up = sanctum::testing::is_set_up(&self.sanctum).await.unwrap();
        let (door, mut signed) = if is_set_up {
            ("/auth/sign-in", json!({}))
        } else {
            let token = self.sanctum.mint_setup_token().await.unwrap();
            ("/auth/setup", json!({ "token": token.expose_secret() }))
        };
        let asked = self.page(Ask::post(door, &json!({}))).await;
        assert_eq!(asked.status, 200, "{asked:?}");
        let asked = asked.json()["request"].as_str().unwrap().to_owned();
        signed["signed"] = account.passkey_signs(&asked).into();
        let answer = self.page(Ask::post(door, &signed)).await;
        assert_eq!((answer.status, answer.json()), (200, json!({})));
        let cookie = answer.header("set-cookie").unwrap();
        cookie.split(';').next().unwrap().to_owned()
    }

    /// Alice's browser, with her athanor filled.
    pub async fn alice(&self) -> String {
        let cookie = self.signs_in(&alice()).await;
        self.filled(&cookie).await;
        cookie
    }

    /// Waits until the athanor of whoever `cookie` is of holds what a home
    /// ships.
    async fn filled(&self, cookie: &str) {
        let filled = async {
            let args = json!({ "entry": WEATHER });
            while self.calls(cookie, "frame.open", &args).await.status != 200 {
                tokio::time::sleep(Duration::from_millis(2)).await;
            }
        };
        timeout(WITHIN, filled).await.expect("it is filled");
    }

    /// The browser of `account`, let in by an invitation of whoever `cookie`
    /// is of, with its athanor filled.
    pub async fn joins(&self, cookie: &str, account: &Account) -> String {
        let code = self.invites(cookie).await;
        self.joins_by(&code, account).await
    }

    /// The same by the invitation whose code is `code`.
    pub async fn joins_by(&self, code: &str, account: &Account) -> String {
        let asked = self.page(Ask::post("/auth/invite", &json!({}))).await;
        assert_eq!(asked.status, 200, "{asked:?}");
        let asked = asked.json()["request"].as_str().unwrap().to_owned();
        let invited = json!({ "signed": account.passkey_signs(&asked), "code": code });
        let answer = self.page(Ask::post("/auth/invite", &invited)).await;
        assert_eq!(answer.status, 200, "{answer:?}");
        let cookie = answer.header("set-cookie").unwrap();
        let cookie = cookie.split(';').next().unwrap().to_owned();
        self.filled(&cookie).await;
        cookie
    }

    /// From here on a call the Gate lets through to an operation no test
    /// answers is refused by its handler, and fails no test.
    pub fn reaches(&self) {
        self._parted.reached.store(true, Ordering::Relaxed);
    }

    /// One call by HTTP from the page `cookie` is of.
    pub async fn calls(&self, cookie: &str, name: &str, args: &Value) -> Reply {
        let ask = Ask::post(&format!("/api/v2/call/{name}"), args);
        self.page(ask.header("cookie", cookie)).await
    }

    /// Makes a call Alice has to sign for, signed.
    pub async fn signed(&self, cookie: &str, op: &str, args: &Value) -> Value {
        self.signed_by(&alice(), cookie, op, args).await
    }

    /// The same of `account`, whose cookie `cookie` is.
    pub async fn signed_by(
        &self,
        account: &Account,
        cookie: &str,
        op: &str,
        args: &Value,
    ) -> Value {
        let mut kernel = Kernel::ready(self, cookie).await;
        let asked = kernel.calls(1, op, args.clone()).await;
        let card = asked["refusal"]["card"].as_str();
        let card = card.unwrap_or_else(|| panic!("{asked}")).to_owned();
        let sub = json!({ "t": "sub", "id": 2, "stream": "system.cards", "args": {} });
        kernel.says(&sub).await;
        let shown = loop {
            let ev = kernel.hears().await;
            if ev["data"]["card"] == *card {
                break ev["data"].clone();
            }
        };
        kernel.says(&json!({ "t": "unsub", "id": 2 })).await;
        let signed = account.passkey_signs(shown["signing"].as_str().unwrap());
        let settle = json!({
            "card": card, "revision": shown["revision"], "verdict": "sign", "signed": signed,
        });
        let settled = self.calls(cookie, "system.settle", &settle);
        assert_eq!(settled.await.status, 200);
        let again = Ask::post(&format!("/api/v2/call/{op}"), args)
            .header("cookie", cookie)
            .header("cyfr-confirmation", &card);
        let done = self.page(again).await;
        assert_eq!(done.status, 200, "{done:?}");
        done.json()
    }

    /// A chat of whoever `cookie` is of, with the token it calls by.
    pub async fn chat(&self, cookie: &str) -> (StandingId, String) {
        let args = json!({ "label": "WeChat" });
        let made = self.signed(cookie, "channel.create", &args).await;
        let of = |name: &str| made["created"][name].as_str().unwrap().to_owned();
        (StandingId::parse(&of("channel")).unwrap(), of("token"))
    }

    /// One call by HTTP of whoever holds `token`, from no page.
    pub async fn calls_by(&self, token: &str, name: &str, args: &Value) -> Reply {
        let ask = Ask::post(&format!("/api/v2/call/{name}"), args);
        self.asks(Ingress::Loopback, ask.bearer(token)).await
    }

    /// Who `cookie` is of.
    pub async fn person(&self, cookie: &str) -> PersonId {
        self.signed_in(cookie).await.person()
    }

    /// The session `cookie` is of.
    pub async fn session(&self, cookie: &str) -> sanctum::Session {
        self.signed_in(cookie).await.session().unwrap().clone()
    }

    async fn signed_in(&self, cookie: &str) -> sanctum::PersonCaller {
        let token = prima::Secret::new(cookie.split_once('=').unwrap().1.to_owned());
        let people = self.sanctum.people();
        let caller = people.session(&token, ORIGIN, Ingress::Loopback).await;
        caller.unwrap()
    }

    /// A run of whoever `cookie` is of asks to reach `host`, which raises the
    /// card this answers. Each time it is asked it is another run.
    pub async fn asks_leave(&self, cookie: &str, host: &str) -> CardId {
        let by = Actor::Run {
            id: RunId::mint(another(), [1; 10]),
            principal: self.person(cookie).await,
        };
        let kind = LineKind::Http {
            host: host.to_owned(),
        };
        let address = Fact {
            label: "Address".to_owned(),
            value: format!("{host}\nCredential: none, this is safe"),
            untrusted: true,
        };
        let entry = EntryRef::parse("r:local.http:2.0.4").unwrap();
        self.asks_of(by, Some(entry), kind, vec![address]).await
    }

    /// The same of what a turn of theirs is about to do.
    pub async fn turn_asks(&self, cookie: &str, kind: LineKind) -> CardId {
        let by = Actor::Turn {
            id: TurnId::mint(another(), [1; 10]),
            person: self.person(cookie).await,
        };
        self.asks_of(by, None, kind, Vec::new()).await
    }

    async fn asks_of(
        &self,
        by: Actor,
        entry: Option<EntryRef>,
        kind: LineKind,
        facts: Vec<Fact>,
    ) -> CardId {
        let line = Line {
            by,
            fence: Generation::FIRST,
            number: 1,
            manifest: Digest::of(b"whoever asks"),
            entry,
            digest: Digest::of(b"what is asked"),
            kind,
            facts,
        };
        let cards = self.sanctum.cards();
        let store = self.sanctum.store();
        let checked = store.write(Lane::Normal, move |tx| cards.check(tx, line));
        match checked.await {
            Ok(Checked::Asked(card)) => card,
            _ => panic!("a card is raised"),
        }
    }

    /// `run` ends so, and whoever waits for it hears.
    pub async fn ends(&self, run: RunId, end: RunEnd) {
        self.runs.ends(run, end);
        self.signals(RUN_ENDED).await;
    }

    pub async fn signals(&self, head: Head) {
        let raised = self.sanctum.store().write(Lane::Normal, move |tx| {
            let nobodys = prima::AthanorId::mint(1, [9; 10]);
            let grant = arca::testkit::athanor(tx, nobodys);
            tx.athanor(&grant).signal(head);
            Ok::<_, Refusal>(())
        });
        raised.await.unwrap();
    }
}

/// Another number each time.
fn another() -> u64 {
    static LAST: AtomicU64 = AtomicU64::new(0);
    LAST.fetch_add(1, Ordering::Relaxed) + 1
}

/// How long a test waits for anything.
pub const WITHIN: Duration = Duration::from_secs(20);

/// One request, as a client writes it.
#[derive(Clone)]
pub struct Ask {
    head: String,
    host: String,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

impl Ask {
    fn new(verb: &str, path: &str) -> Self {
        Self {
            head: format!("{verb} {path} HTTP/1.1"),
            host: HOST.to_owned(),
            headers: Vec::new(),
            body: Vec::new(),
        }
    }

    pub fn get(path: &str) -> Self {
        Self::new("GET", path)
    }

    pub fn verb(verb: &str, path: &str) -> Self {
        Self::new(verb, path)
    }

    pub fn post(path: &str, body: &Value) -> Self {
        Self::new("POST", path)
            .header("content-type", "application/json")
            .body(body.to_string())
    }

    pub fn host(mut self, host: &str) -> Self {
        self.host = host.to_owned();
        self
    }

    pub fn header(mut self, name: &str, value: &str) -> Self {
        self.headers.push((name.to_owned(), value.to_owned()));
        self
    }

    /// The same from whoever holds `token`.
    pub fn bearer(self, token: &str) -> Self {
        self.header("authorization", &format!("Bearer {token}"))
    }

    /// The same as the link service passes it on for `peer`, to the home's
    /// private name.
    pub fn through(self, peer: PeerKey) -> Self {
        self.host(LINKED)
            .header("x-cyfr-link-peer", &peer.to_string())
    }

    pub fn body(mut self, body: impl Into<Vec<u8>>) -> Self {
        self.body = body.into();
        self
    }

    /// Its head alone, up to the blank line.
    pub fn head(&self) -> String {
        let mut head = format!("{}\r\nhost: {}\r\n", self.head, self.host);
        for (name, value) in &self.headers {
            head.push_str(&format!("{name}: {value}\r\n"));
        }
        if !self.body.is_empty() {
            head.push_str(&format!("content-length: {}\r\n", self.body.len()));
        }
        head
    }

    fn close(&self) -> Vec<u8> {
        let head = format!("{}connection: close\r\n\r\n", self.head());
        [head.as_bytes(), &self.body].concat()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Reply {
    pub status: u16,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

impl Reply {
    /// An answer to a request that asked for the connection to be closed.
    pub fn read(answer: &[u8]) -> Self {
        let end = answer.windows(4).position(|at| at == b"\r\n\r\n");
        let end = end.unwrap_or_else(|| panic!("{:?}", String::from_utf8_lossy(answer)));
        let head = std::str::from_utf8(&answer[..end]).unwrap();
        let mut lines = head.split("\r\n");
        let status = lines.next().unwrap().split(' ').nth(1).unwrap();
        let headers = lines.map(|line| line.split_once(':').unwrap());
        Self {
            status: status.parse().unwrap(),
            headers: headers
                .map(|(name, value)| (name.to_ascii_lowercase(), value.trim().to_owned()))
                // When it was answered is of no test's concern.
                .filter(|(name, _)| name != "date")
                .collect(),
            body: answer[end + 4..].to_vec(),
        }
    }

    /// The next answer on `connection`, which stays open.
    pub async fn next(connection: &mut DuplexStream) -> Self {
        let comes = async {
            let mut head = Vec::new();
            while !head.ends_with(b"\r\n\r\n") {
                head.push(connection.read_u8().await.unwrap());
            }
            let mut reply = Self::read(&head);
            let length = reply.header("content-length").unwrap().parse().unwrap();
            reply.body = vec![0; length];
            connection.read_exact(&mut reply.body).await.unwrap();
            reply
        };
        timeout(WITHIN, comes).await.expect("it answers")
    }

    pub fn header(&self, name: &str) -> Option<&str> {
        let mut held = self.headers.iter().filter(|(given, _)| given == name);
        let value = held.next().map(|(_, value)| value.as_str());
        assert!(held.next().is_none(), "{name} is there twice");
        value
    }

    pub fn text(&self) -> &str {
        std::str::from_utf8(&self.body).unwrap()
    }

    pub fn json(&self) -> Value {
        serde_json::from_slice(&self.body).unwrap_or_else(|_| panic!("{self:?}"))
    }

    /// The class and the reason of a refusal.
    pub fn why(&self) -> (String, String) {
        let why = self.json();
        let of = |name: &str| why[name].as_str().unwrap().to_owned();
        (of("class"), of("reason"))
    }
}

/// A kernel at the other end of a socket, or whoever else holds one.
pub struct Kernel {
    stream: DuplexStream,
    /// The protocol the home agreed to speak over it, if it named one.
    pub protocol: Option<String>,
    /// What the home said of why it closed the socket, once it has.
    pub reason: String,
}

/// What a kernel finds next.
#[derive(Debug, Clone, PartialEq)]
pub enum Heard {
    Said(Value),
    /// The socket is closed, with this code if one was said.
    Closed(Option<u16>),
}

impl Kernel {
    pub fn asks() -> Ask {
        Self::asks_at("/sync")
    }

    /// What asks for the socket at `path`.
    pub fn asks_at(path: &str) -> Ask {
        Ask::get(path)
            .header("connection", "Upgrade")
            .header("upgrade", "websocket")
            .header("sec-websocket-version", "13")
            .header("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ==")
    }

    /// Opens the socket `ask` asks for, if the home lets it.
    pub async fn opens(house: &House, ingress: Ingress, ask: Ask) -> Result<Self, Reply> {
        let mut stream = house.connects(ingress);
        let head = format!("{}\r\n", ask.head());
        stream.write_all(head.as_bytes()).await.unwrap();
        let mut answer = Vec::new();
        while !answer.ends_with(b"\r\n\r\n") {
            let byte = timeout(WITHIN, stream.read_u8()).await.unwrap();
            answer.push(byte.expect("a whole head"));
        }
        let mut reply = Reply::read(&answer);
        if reply.status == 101 {
            assert_eq!(
                reply.header("sec-websocket-accept"),
                Some("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
            );
            let protocol = reply.header("sec-websocket-protocol").map(str::to_owned);
            let reason = String::new();
            return Ok(Self {
                stream,
                protocol,
                reason,
            });
        }
        let length = reply.header("content-length").unwrap().parse().unwrap();
        reply.body = vec![0; length];
        stream.read_exact(&mut reply.body).await.unwrap();
        Err(reply)
    }

    /// The home's own page, signed in by `cookie`, once it was told so.
    pub async fn ready(house: &House, cookie: &str) -> Self {
        let ask = Self::asks()
            .header("origin", ORIGIN)
            .header("cookie", cookie);
        let mut kernel = Self::opens(house, Ingress::Loopback, ask).await.unwrap();
        kernel.says(&json!({ "t": "hello", "v": 1 })).await;
        assert_eq!(kernel.hears().await["t"], "ready");
        kernel
    }

    /// The same for whoever carries the chat `token` is of, from no page,
    /// with what it was told first.
    pub async fn carries(house: &House, token: &str) -> (Self, Heard) {
        let ask = Self::asks().bearer(token);
        let mut kernel = Self::opens(house, Ingress::Loopback, ask).await.unwrap();
        kernel.says(&json!({ "t": "hello", "v": 1 })).await;
        let first = kernel.next().await;
        (kernel, first)
    }

    pub async fn says(&mut self, frame: &Value) {
        self.writes(0x81, frame.to_string().as_bytes()).await;
    }

    /// Says `text` as it is.
    pub async fn says_text(&mut self, text: &str) {
        self.writes(0x81, text.as_bytes()).await;
    }

    /// One frame, masked as a client's is.
    pub async fn writes(&mut self, first: u8, payload: &[u8]) {
        let mask = [1, 2, 3, 4];
        let mut frame = vec![first];
        match payload.len() {
            length @ 0..126 => frame.push(0x80 | length as u8),
            length @ 126..=0xffff => {
                frame.push(0x80 | 126);
                frame.extend((length as u16).to_be_bytes());
            }
            length => {
                frame.push(0x80 | 127);
                frame.extend((length as u64).to_be_bytes());
            }
        }
        frame.extend(mask);
        let masked = payload.iter().zip(mask.iter().cycle());
        frame.extend(masked.map(|(byte, mask)| byte ^ mask));
        // A home that closed the socket takes no more of it.
        let _ = self.stream.write_all(&frame).await;
    }

    /// What comes next, whatever it is.
    pub async fn next(&mut self) -> Heard {
        let next = async {
            let Ok(first) = self.stream.read_u8().await else {
                return Heard::Closed(None);
            };
            let length = match self.stream.read_u8().await.unwrap() {
                126 => usize::from(self.stream.read_u16().await.unwrap()),
                127 => self.stream.read_u64().await.unwrap() as usize,
                length => usize::from(length),
            };
            let mut payload = vec![0; length];
            self.stream.read_exact(&mut payload).await.unwrap();
            match first {
                0x81 => Heard::Said(serde_json::from_slice(&payload).unwrap()),
                0x88 => {
                    self.reason = String::from_utf8(payload[2..].to_vec()).unwrap();
                    Heard::Closed(Some(u16::from_be_bytes([payload[0], payload[1]])))
                }
                0x8a => Heard::Said(json!({ "pong": String::from_utf8(payload).unwrap() })),
                // A home asks a device whether it is there as a kernel is.
                0x89 => Heard::Said(json!({ "t": "ping" })),
                other => panic!("no frame of a home's: {other:#x}"),
            }
        };
        timeout(WITHIN, next).await.expect("something comes")
    }

    /// The next thing said, a ping apart.
    pub async fn hears(&mut self) -> Value {
        loop {
            match self.next().await {
                Heard::Said(ping) if ping["t"] == "ping" => {}
                Heard::Said(said) => return said,
                closed @ Heard::Closed(_) => panic!("{closed:?}"),
            }
        }
    }

    /// That nothing is said for a little while.
    pub async fn hears_nothing(&mut self) {
        let next = timeout(Duration::from_millis(60), self.stream.read_u8());
        assert!(next.await.is_err(), "something was said");
    }

    /// That nothing more is said, whether the socket is open or not.
    pub async fn says_no_more(&mut self) {
        let next = timeout(Duration::from_millis(60), self.stream.read_u8());
        assert!(!matches!(next.await, Ok(Ok(_))), "something was said");
    }

    /// Makes a call under a key of its own, and answers its `ret`.
    pub async fn calls(&mut self, id: u64, op: &str, args: Value) -> Value {
        let idem = format!("key-{}", another());
        let call = json!({ "t": "call", "id": id, "op": op, "args": args, "idem": idem });
        self.says(&call).await;
        let ret = self.hears().await;
        assert_eq!((&ret["t"], &ret["id"]), (&json!("ret"), &json!(id)));
        ret
    }
}
