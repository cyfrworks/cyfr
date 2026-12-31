// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One execution attempt, from its attach to its close.
//!
//! In order, an attempt:
//!
//! 1. attaches with its assignment's token, which CYFR verifies. An
//!    attach CYFR answers with a failure closed the attempt there; any
//!    other refusal, or no answer, leaves it open, to CYFR;
//! 2. reads the authority the assignment carries
//!    (`prima::locus::authority`), of which it holds the limits of the node it
//!    stands on, and sends `engine.authority_entered`. Neither the assignment
//!    nor the authority grants anything here: CYFR verified the one at the
//!    attach, and decides every call under the other;
//! 3. runs its reagent's function, the one its input (the call document,
//!    `crate::boundary`) names, for as long as the assignment's `timeout_ms`,
//!    which goes on only while no question of its waits for its person, and no
//!    longer than its `deadline` (`crate::time`): the
//!    reagent's bytes are fetched by digest only when no compile of that
//!    digest is kept (`crate::engine`), and are run only if they hash to
//!    it. While it runs, its lease is renewed every minute (`watch`);
//! 4. lets its last batch of events finish (`crate::imports::events`) and
//!    closes the attempt: `complete` with the function's result in its
//!    JSON form, whatever its type says, or `fail` with a sentence
//!    (`crate::words`), marked `abandoned` when the runner stopped the
//!    reagent's call and what it did is not known: for its waiter, its
//!    service or a lost lease, or as its time is over with something in doubt that
//!    it, or a child of its, asked for (`Host::doubts`); or with the
//!    status `refused` and a reason when the JSON boundary rejects the call
//!    before the reagent runs (`End`). A result whose
//!    complete is past the host's bound on a call's body
//!    (`prima::locus::envelope::MAX_BODY_BYTES`) is closed with `fail` instead. Either
//!    names what the attempt cannot know the effect of (`uncertain`): each
//!    call never asked again that ended uncertain or still waits for its
//!    answer, by its operation and the nonce its signed header carried, and
//!    each fetch that was sent and not answered, as `fetch` by its call id or its
//!    pin's id (`crate::relay::Relay::in_doubt`), so CYFR records them with
//!    the close.
//!
//! A reagent's child is an attempt too (`crate::subtree::Tree`), started
//! from what its admission answered: claimed for this runner as CYFR
//! admitted it, it does not attach. A child is stopped as the end of its time stops a call, closing
//! `abandoned` with its own sentence, when its waiter goes or its service
//! cancels it, and answers its waiter what its close recorded (`Answer`).
//! One whose stop is given before it starts runs nothing: its close is all
//! of it that reaches CYFR.
//!
//! Stopping a call drops it: its store goes with it, and nothing of the
//! guest runs on. Once an attempt's stop is given no call of its guest's is
//! posted: one it makes ends its run as the stop does
//! (`crate::host::Outcome::Stopped`). The runner still counts the stop
//! against its reuse (`Ended::unclean`). Whatever an attempt had
//! outstanding on the relay when it was stopped stays there until
//! answered, and is discarded.

use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;

use prima::b64;
use prima::digest::Digest;
use prima::locus::authority::Authority;
use prima::locus::envelope::{MAX_ARGUMENT_VALUES, Retry};
use prima::locus::host_api::{BoundaryRefusal, Callback};
use prima::locus::worker::{Assignment, Token};
use serde::ser::{Serialize, SerializeMap as _, Serializer};
use serde_json::{Map, Value};
use zeroize::Zeroizing;

use crate::control::{Event, Meta, Writer};
use crate::engine::{Engine, Failure};
use crate::host::{self, Caller, Keyed, Outcome, Post, Reading, now_ms};
use crate::imports::{Run, Ticket};
use crate::recipient::Recipient;
use crate::relay::{Relay, Unconnected};
use crate::time::OwnTime;
use crate::wire::{Document, Json, request_body, scan};
use crate::words;

/// How often a running attempt renews its lease.
pub const LEASE_TICK: Duration = Duration::from_secs(60);

/// What an attempt starts with: its assignment's token and what it reads
/// as, the input its digest binds (the call document's bytes, a JSON
/// object), and the attempt's keys as its service opened them.
pub struct Start {
    pub token: Token,
    pub assignment: Zeroizing<Assignment>,
    pub input: Zeroizing<Vec<u8>>,
    pub keyed: Keyed,
    /// Whether the attempt is a child, which CYFR admitted under its
    /// parent and which does not attach; a root attaches.
    pub child: bool,
    /// The fetches of the attempt's run, and of those it calls, that wait for
    /// a connection.
    pub unconnected: Arc<Unconnected>,
    /// The attempt's own time, which has not begun.
    pub time: Arc<OwnTime>,
}

/// What an attempt's runner gives it.
#[derive(Clone)]
pub struct Runner {
    pub engine: Arc<Engine>,
    pub relay: Relay,
    pub control: Writer,
    /// The runner's id, and the boot of the service it presents from.
    pub runner_id: String,
    pub boot: String,
    /// The subtree the attempt is of, which its reagent's children join.
    pub tree: Arc<crate::subtree::Tree>,
}

/// How an attempt ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Ended {
    /// CYFR recorded the attempt's close (or closed it at its attach).
    pub closed: bool,
    /// The runner stopped the reagent's call, or one of the attempt's
    /// calls ended lost or uncertain: the runner is not reused.
    pub unclean: bool,
}

/// What an attempt's waiter is answered, as its close was recorded (a
/// parent reagent's call of a child): the result as its JSON text, the
/// failure, or for one closed abandoned, a failure whose effect is not
/// known. Each is a peer's, held cleared and printed by no `Debug`.
#[derive(PartialEq)]
pub enum Answer {
    Output(Zeroizing<Vec<u8>>),
    Failed(Zeroizing<String>),
    Uncertain(Zeroizing<String>),
}

impl Answer {
    fn failed(sentence: &str) -> Answer {
        Answer::Failed(Zeroizing::new(sentence.to_owned()))
    }
}

/// What an attempt's waiter is told: its answer, and whether something it
/// asked for, or a run it asked for did, may or may not have been done.
#[derive(Debug, PartialEq)]
pub struct Told {
    pub answer: Answer,
    pub in_doubt: bool,
}

impl std::fmt::Debug for Answer {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Answer::Output(_) => f.write_str("Output(..)"),
            Answer::Failed(_) => f.write_str("Failed(..)"),
            Answer::Uncertain(_) => f.write_str("Uncertain(..)"),
        }
    }
}

/// The attempt's side of its host calls, which its imports make too.
pub struct Host {
    caller: Caller,
    relay: Relay,
    control: Writer,
    lost: std::sync::atomic::AtomicBool,
    in_doubt: std::sync::atomic::AtomicBool,
    /// The calls never asked again that were posted and are not answered,
    /// in the order they were posted: each operation and the nonce it was
    /// posted under. A call is named as it is posted and taken off once its
    /// answer is read, so one still waiting when the attempt closes, at its
    /// time's end or a lost lease, is named as one that ended uncertain.
    uncertain: std::sync::Mutex<Vec<(&'static str, String)>>,
    notes: std::sync::Mutex<std::collections::BTreeMap<&'static str, u64>>,
    /// The attempt's fetches whose answers are still to be recorded.
    watchers: std::sync::Mutex<Vec<Arc<crate::imports::http::Watcher>>>,
    /// The answers of the children its guest stopped by dropping their
    /// calls, each sent once that child has closed.
    stopped: std::sync::Mutex<Vec<tokio::sync::oneshot::Receiver<Told>>>,
    /// The attempt's stop: once it is given, no call of its guest's is
    /// posted.
    stop: crate::subtree::Stop,
    unconnected: Arc<Unconnected>,
    time: Arc<OwnTime>,
}

impl Host {
    pub fn new(
        caller: Caller,
        relay: Relay,
        control: Writer,
        stop: crate::subtree::Stop,
        unconnected: Arc<Unconnected>,
        time: Arc<OwnTime>,
    ) -> Host {
        Host {
            unconnected,
            time,
            caller,
            relay,
            control,
            stop,
            lost: std::sync::atomic::AtomicBool::new(false),
            in_doubt: std::sync::atomic::AtomicBool::new(false),
            uncertain: std::sync::Mutex::new(Vec::new()),
            notes: std::sync::Mutex::new(std::collections::BTreeMap::new()),
            watchers: std::sync::Mutex::new(Vec::new()),
            stopped: std::sync::Mutex::new(Vec::new()),
        }
    }

    /// Log a line of `kind` that a guest's call can cause: the first of
    /// each kind of the attempt is written, the rest counted, and
    /// `noted` writes the counts at the attempt's end, so no guest writes
    /// the runner's log at its own pace.
    pub fn note(&self, kind: &'static str, line: impl FnOnce() -> String) {
        let mut notes = self.notes.lock().expect("the attempt's notes");
        let count = notes.entry(kind).or_insert(0);
        *count += 1;
        if *count == 1 {
            crate::log_line!("cyfr-runner: {}", line());
        }
    }

    /// Write how many more lines of each kind `note` held back.
    pub fn noted(&self) {
        let notes = std::mem::take(&mut *self.notes.lock().expect("the attempt's notes"));
        for (kind, count) in notes {
            if count > 1 {
                crate::log_line!(
                    "cyfr-runner: {} logged {kind} {} more times",
                    self.execution_id(),
                    count - 1
                );
            }
        }
    }

    /// Something the attempt asked for, or a child of its did, may or may not
    /// have been done.
    pub fn doubts(&self) {
        self.in_doubt
            .store(true, std::sync::atomic::Ordering::Relaxed);
    }

    /// Whether something is so (`doubts`). It says what is known of the run,
    /// and `lost` whether its runner is good for another.
    fn in_doubt(&self) -> bool {
        self.in_doubt.load(std::sync::atomic::Ordering::Relaxed)
    }

    /// Whether a call of the attempt ended lost or uncertain: what it did
    /// is unknown, and so is what its guest holds, so its runner is not
    /// reused.
    pub fn lost(&self) -> bool {
        self.lost.load(std::sync::atomic::Ordering::Relaxed)
    }

    /// Make the host call `op` with `args`, whose strings (a token, a
    /// guest's output or content) are cleared once the call has ended: one
    /// of the runner's own, which takes none of its run's permits.
    pub async fn call(&self, op: Callback, args: Map<String, Value>) -> Outcome {
        self.record(op, &written(op, args)).await
    }

    /// `call` with its body, which closes the attempt with what its guest
    /// answered.
    async fn record(&self, op: Callback, body: &str) -> Outcome {
        let mut poster = self.relay.poster(self.attempt());
        self.posted(op, body, &mut poster).await
    }

    /// Make the host call `op` with `args` for a guest's import, under the
    /// permit and room it took in its first poll (`ticket`): its first try
    /// is that post, and the relay's entry holds the ticket until its answer
    /// arrives, whoever waits for it. A try asked again is another post,
    /// under another permit of the run's, taken then or the try is not
    /// posted.
    ///
    /// Its answer is opened and read under the run's one opening, taken when
    /// the answer arrives and never while the call waits for it: the
    /// opening is answered beside the outcome, for the import to hold until
    /// it hands its typed value to Wasmtime.
    pub async fn post(
        &self,
        op: Callback,
        args: Map<String, Value>,
        ticket: &Ticket,
    ) -> (Outcome, crate::imports::Opening) {
        self.post_written(op, &written(op, args), ticket).await
    }

    /// `post` for a call whose body was written already.
    pub async fn post_written(
        &self,
        op: Callback,
        body: &str,
        ticket: &Ticket,
    ) -> (Outcome, crate::imports::Opening) {
        self.ticketed(op, body, vec![ticket.clone()]).await
    }

    /// `post` for a call that carries several of the guest's operations (a
    /// batch of events), each with its own ticket.
    pub async fn post_batch(
        &self,
        op: Callback,
        args: Map<String, Value>,
        tickets: Vec<Ticket>,
    ) -> (Outcome, crate::imports::Opening) {
        self.ticketed(op, &written(op, args), tickets).await
    }

    async fn ticketed(
        &self,
        op: Callback,
        body: &str,
        tickets: Vec<Ticket>,
    ) -> (Outcome, crate::imports::Opening) {
        let mut poster = Ticketed {
            poster: self.relay.poster(self.attempt()),
            opening: tickets.first().map(|ticket| ticket.opening.clone()),
            tickets: Some(tickets),
            tried: false,
            turn: None,
            stop: self.stop.clone(),
        };
        let outcome = self.posted(op, body, &mut poster).await;
        (outcome, poster.turn.take())
    }

    async fn posted(&self, op: Callback, body: &str, poster: &mut impl Post) -> Outcome {
        let mut naming = Naming {
            inner: poster,
            uncertain: &self.uncertain,
            nonce: None,
        };
        let outcome = host::call(&mut naming, &self.caller, op, body).await;
        // A call never asked again stays named only when it ended
        // uncertain; any other end was read from CYFR's answer.
        if let (false, Some(nonce)) = (matches!(outcome, Outcome::Uncertain), naming.nonce) {
            self.uncertain
                .lock()
                .expect("the attempt's uncertain calls")
                .retain(|(_, posted)| *posted != nonce);
        }
        // An answer nested past the bound reached the runner unread: what
        // CYFR did is as unknown as for a lost one.
        let ended = match outcome {
            Outcome::Lost | Outcome::Answered(Reading::Refused("lost")) => Some("lost"),
            Outcome::Uncertain => Some("uncertain"),
            Outcome::TooDeep => Some("unread, nested too deep"),
            _ => None,
        };
        if let Some(ended) = ended {
            self.note("a call that ended lost or uncertain", || {
                format!("{}'s {} ended {ended}", self.execution_id(), op.name())
            });
            self.lost.store(true, std::sync::atomic::Ordering::Relaxed);
            // One that may be asked again changes nothing.
            if op.retry() == Retry::Never {
                self.doubts();
            }
        }
        outcome
    }

    /// Send one operator event once the control channel's queue has room,
    /// so a guest whose calls cause events is paced by the service's
    /// reading of them, and within the runner's events' budget, so a guest
    /// that loops on calls the runner answers itself is bounded too. One no
    /// line carries is dropped and noted by its name, one past the budget
    /// dropped and noted, each once an attempt with its count at the end
    /// (`note`); one the channel no longer takes is dropped.
    pub async fn event(&self, event: Event) {
        let name = event.name;
        match self.control.event(event).await {
            Err(crate::control::Unwritten::Invalid(_)) => {
                self.note("an event no line carries", || {
                    format!("the event {name} carries no line, and is not sent")
                });
            }
            Err(crate::control::Unwritten::OverBudget) => {
                self.note("an event past the runner's budget", || {
                    format!(
                        "{}'s events are past the runner's budget of {} at once and {} a second; \
                         the event {name} and the rest past it are not sent",
                        self.execution_id(),
                        crate::control::EVENT_BURST,
                        crate::control::EVENTS_PER_SECOND
                    )
                });
            }
            Ok(()) | Err(crate::control::Unwritten::Closed) => {}
        }
    }

    /// Keep `watcher` among the attempt's fetches to record, forgetting
    /// those already recorded whole.
    pub fn watch(&self, watcher: Arc<crate::imports::http::Watcher>) {
        let mut watchers = self.watchers.lock().expect("the attempt's watchers");
        watchers.retain(|watcher| !watcher.settled());
        watchers.push(watcher);
    }

    /// Record what has arrived of each of the attempt's fetches and is not
    /// yet recorded, before the attempt closes: an answer that arrived
    /// while its guest ran is the attempt's, read or not.
    pub async fn settle_fetches(&self) {
        let watchers = self
            .watchers
            .lock()
            .expect("the attempt's watchers")
            .clone();
        for watcher in watchers {
            watcher.settle(self).await;
        }
    }

    /// Keep the answer to come of a child its guest stopped: the attempt
    /// closes only once that child has.
    pub fn awaiting(&self, answer: tokio::sync::oneshot::Receiver<Told>) {
        self.stopped
            .lock()
            .expect("the attempt's stopped children")
            .push(answer);
    }

    /// Wait until every child the guest stopped has closed.
    async fn settle_children(&self) {
        let stopped =
            std::mem::take(&mut *self.stopped.lock().expect("the attempt's stopped children"));
        for answer in stopped {
            if answer.await.map_or(true, |told| told.in_doubt) {
                self.doubts();
            }
        }
    }

    /// What the attempt cannot know the effect of, as its close names it:
    /// each call never asked again that ended uncertain or still waits for
    /// its answer, by its operation and nonce, then each of its fetches
    /// that was sent and not answered, as `fetch` by its call id or its pin's id,
    /// each `{"key", "op"}`.
    pub async fn uncertain(&self) -> Value {
        let calls = self
            .uncertain
            .lock()
            .expect("the attempt's uncertain calls")
            .clone();
        let fetches = self.relay.in_doubt(self.attempt()).await;
        let post = |op: &str, key: String| {
            Value::Object(args([
                ("key", Value::String(key)),
                ("op", Value::String(op.to_owned())),
            ]))
        };
        Value::Array(
            calls
                .into_iter()
                .map(|(op, nonce)| post(op, nonce))
                .chain(fetches.into_iter().map(|name| post("fetch", name)))
                .collect(),
        )
    }

    /// Who presents the attempt's calls.
    pub fn caller(&self) -> &Caller {
        &self.caller
    }

    /// The relay the attempt's calls and fetches go through.
    pub fn relay(&self) -> &Relay {
        &self.relay
    }

    /// Its run's fetches that wait for a connection, and those of the runs it
    /// called.
    pub fn unconnected(&self) -> &Arc<Unconnected> {
        &self.unconnected
    }

    /// The attempt's own time.
    pub fn time(&self) -> &Arc<OwnTime> {
        &self.time
    }

    pub fn attempt(&self) -> &str {
        &self.caller.keyed.attempt.attempt
    }

    pub fn execution_id(&self) -> &str {
        &self.caller.keyed.attempt.execution_id
    }

    pub fn fence(&self) -> u64 {
        self.caller.keyed.attempt.fence
    }
}

/// A guest's import's poster: its first try's place holds the tickets its
/// import took (`crate::budget`), so the relay's entry holds them until
/// the call's answer. A try asked again is another post: it takes another
/// permit of the run's, now, or is not posted.
struct Ticketed {
    poster: crate::relay::Poster,
    tickets: Option<Vec<Ticket>>,
    /// Whether its first try was placed: a later one is a retry.
    tried: bool,
    /// The run's opening, and this call's turn at it once an answer has
    /// arrived.
    opening: Option<Arc<tokio::sync::Mutex<()>>>,
    turn: crate::imports::Opening,
    /// The attempt's stop, looked at before each try is posted.
    stop: crate::subtree::Stop,
}

impl Post for Ticketed {
    fn place(&mut self, op: Callback) -> impl std::future::Future<Output = Option<host::Place>> {
        let held = match self.tickets.as_ref() {
            None => None,
            Some(tickets) if !tickets.is_empty() => {
                let first = self.tried;
                self.tried = true;
                Some(
                    tickets
                        .iter()
                        .map(|ticket| {
                            let ticket = if first {
                                // A retry: its own permit, its room shared.
                                let permit = ticket.permit.budget().permit(false).ok()?;
                                Ticket {
                                    permit,
                                    room: ticket.room.clone(),
                                    opening: ticket.opening.clone(),
                                }
                            } else {
                                ticket.clone()
                            };
                            Some(ticket)
                        })
                        .collect::<Option<Vec<_>>>(),
                )
            }
            Some(_) => None,
        };
        let place = self.poster.place(op);
        async move {
            let held = match held {
                Some(Some(held)) => held,
                // A retry the run has no permit for is not posted.
                Some(None) => return None,
                None => Vec::new(),
            };
            let mut place = place.await?;
            place.hold(held);
            Some(place)
        }
    }

    fn post(
        &mut self,
        op: Callback,
        header: String,
        body: Vec<u8>,
        place: host::Place,
    ) -> impl std::future::Future<Output = Option<host::Reached>> {
        let posted = self.poster.post(op, header, body, place);
        let opening = self.opening.clone();
        let turn = &mut self.turn;
        // A try asked again holds no turn of the last while it waits.
        *turn = None;
        async move {
            let reached = posted.await?;
            // The answer has arrived: it waits for the run's one opening,
            // holding only its sealed text, which its room counts. A call
            // dropped before this is never opened.
            if let Some(opening) = opening {
                *turn = Some(opening.lock_owned().await);
            }
            Some(reached)
        }
    }

    fn stopped(&self) -> bool {
        self.stop.is_stopped()
    }
}

/// Any poster of the attempt's, naming the call it posts when that call is
/// never asked again: its operation and the nonce its signed header
/// carries go into the attempt's uncertain calls before it is sent, and
/// the caller takes it off once CYFR's answer is read.
struct Naming<'a, P> {
    inner: &'a mut P,
    uncertain: &'a std::sync::Mutex<Vec<(&'static str, String)>>,
    nonce: Option<String>,
}

impl<P: Post> Post for Naming<'_, P> {
    fn place(&mut self, op: Callback) -> impl std::future::Future<Output = Option<host::Place>> {
        self.inner.place(op)
    }

    fn post(
        &mut self,
        op: Callback,
        header: String,
        body: Vec<u8>,
        place: host::Place,
    ) -> impl std::future::Future<Output = Option<host::Reached>> {
        self.nonce = header
            .split(' ')
            .find_map(|token| token.strip_prefix("nonce="))
            .map(str::to_owned);
        if let (Retry::Never, Some(nonce)) = (op.retry(), &self.nonce) {
            self.uncertain
                .lock()
                .expect("the attempt's uncertain calls")
                .push((op.name(), nonce.clone()));
        }
        self.inner.post(op, header, body, place)
    }

    fn stopped(&self) -> bool {
        self.inner.stopped()
    }
}

/// What a run of the reagent came to.
enum Run_ {
    Output(Document),
    Failed(String),
    /// Its call document was refused before anything of it ran.
    CallRefused(BoundaryRefusal),
    Stopped(String),
    /// Its time is over.
    TimedOut(String),
    /// Its stop was given before anything of it ran.
    Unbegun,
}

/// Run the attempt `start` on `runner`, to its end, unless `stop` stops it
/// first: how it ended, and what its waiter is answered.
pub async fn run(start: Start, runner: Runner, stop: crate::subtree::Stop) -> (Ended, Told) {
    let host = Arc::new(Host::new(
        caller(&start, &runner),
        runner.relay.clone(),
        runner.control.clone(),
        stop.clone(),
        start.unconnected.clone(),
        start.time.clone(),
    ));
    let (ended, answer) = attempt(&start, &runner, &host, &stop).await;
    host.noted();
    let in_doubt = host.in_doubt();
    (ended, Told { answer, in_doubt })
}

// Who presents `start`'s calls on `runner`.
fn caller(start: &Start, runner: &Runner) -> Caller {
    Caller {
        keyed: start.keyed.clone(),
        boot: runner.boot.clone(),
        runner: runner.runner_id.clone(),
        member: start.assignment.member.clone(),
        recipient: Recipient::default(),
    }
}

async fn attempt(
    start: &Start,
    runner: &Runner,
    host: &Arc<Host>,
    stop: &crate::subtree::Stop,
) -> (Ended, Answer) {
    let assignment = &start.assignment;
    // A child whose stop was given before it starts (its parent stopped
    // after its admission handed it to the loop, and before the loop
    // launched it) runs nothing and announces nothing: it closes
    // cancelled. A root's stop is never given before it starts.
    if stop.is_stopped() {
        return close(host, Run_::Unbegun).await;
    }
    if !start.child
        && let Err(ended) = attached(start, host).await
    {
        return ended;
    }
    let reference = &assignment.reagent.reference;
    let Ok(authority) = Authority::read(&assignment.authority) else {
        crate::log_line!(
            "cyfr-runner: {} cannot run its assignment",
            assignment.attempt.execution_id
        );
        return close(host, Run_::Failed(words::UNRUNNABLE.to_owned())).await;
    };
    host.event(Event {
        name: "engine.authority_entered",
        measurements: vec![],
        metadata: vec![
            ("execution_id", Meta::text(&assignment.attempt.execution_id)),
            ("reference", Meta::text(reference)),
        ],
    })
    .await;
    let latest = assignment.deadline.saturating_sub(now_ms());
    host.time().begins(
        Duration::from_millis(assignment.timeout_ms),
        Duration::from_millis(latest),
    );
    let imports = Arc::new(Run {
        host: host.clone(),
        entry_ref: reference.clone(),
        limits: authority.limits,
        defaults: crate::imports::defaults(&start.input),
        libraries: usize::try_from(assignment.reagent.libraries).expect("two at most"),
        runner: runner.clone(),
        budget: crate::budget::Budget::new(),
        asks: std::sync::atomic::AtomicU64::new(0),
        sleeping: std::sync::atomic::AtomicBool::new(false),
        hops: std::sync::Mutex::new(std::collections::VecDeque::new()),
        events: crate::imports::events::Queue::new(),
        opening: Arc::new(tokio::sync::Mutex::new(())),
    });
    // The reagent's work runs on a worker thread; its time, lease and
    // stop are watched here, on the runner's thread, and whichever ends
    // first ends it: the work is aborted, its store dropped with it, on
    // every way out of this attempt, its own abort included.
    let work = tokio::spawn(execute(
        runner.engine.clone(),
        host.clone(),
        assignment.reagent.digest,
        imports.clone(),
        // The call document, held cleared: its arguments may carry what
        // the reagent fetches with.
        Zeroizing::new(start.input.to_vec()),
    ));
    let mut work = Work(work);
    let mut poster = runner.relay.poster(host.attempt());
    let renewing = watch(
        &mut poster,
        &host.caller,
        host.attempt(),
        assignment.lease_until,
    );
    let mut finished = false;
    let outcome = tokio::select! {
        // One whose caller's time is over is stopped by that too, and was
        // stopped for its time.
        biased;
        outcome = work.ended() => {
            finished = true;
            outcome
        }
        () = host.time().over() => {
            let worked = host.time().worked().as_millis();
            let worked = u64::try_from(worked).unwrap_or(u64::MAX);
            Run_::TimedOut(if host.unconnected().any() {
                words::timeout_unconnected(worked)
            } else {
                words::timeout(worked)
            })
        }
        () = renewing => Run_::Stopped(words::LEASE_LOST.to_owned()),
        () = stop.stopped() => Run_::Stopped(words::CANCELLED.to_owned()),
    };
    // A stopped call's store is gone before its attempt closes: nothing of
    // the guest runs on past its close. Its events' last batch is answered
    // before the close, which CYFR records after them.
    if !finished {
        work.stop().await;
    }
    imports.events.drained().await;
    close(host, outcome).await
}

/// An attempt's reagent work on a worker thread, aborted when it is
/// dropped.
struct Work(tokio::task::JoinHandle<Run_>);

impl Work {
    async fn ended(&mut self) -> Run_ {
        match (&mut self.0).await {
            Ok(outcome) => outcome,
            // Panics abort the runner: a work that ended unjoined was
            // aborted, which only its attempt does.
            Err(_) => Run_::Stopped(words::CANCELLED.to_owned()),
        }
    }
}

impl Work {
    /// Abort the work and wait until it is dropped, its store with it: at
    /// once when it is not running, else at its guest's next yield (an
    /// epoch tick) or its next host call.
    async fn stop(&mut self) {
        self.0.abort();
        let _ = (&mut self.0).await;
    }
}

impl Drop for Work {
    fn drop(&mut self) {
        self.0.abort();
    }
}

// A root's attach, or how the attempt ended there. Its answer discloses
// nothing: each secret is asked for at its get (`crate::imports::secrets`).
async fn attached(start: &Start, host: &Host) -> Result<(), (Ended, Answer)> {
    let assignment = &start.assignment;
    let attached = host
        .call(
            Callback::Attach,
            args([("assignment", Value::String(start.token.as_str().to_owned()))]),
        )
        .await;
    match attached {
        Outcome::Answered(Reading::Ok(_)) => Ok(()),
        // CYFR closed the attempt as it refused it.
        Outcome::Answered(Reading::Failed(_)) => Err((
            Ended {
                closed: true,
                unclean: host.lost(),
            },
            Answer::failed(words::ENDED),
        )),
        _ => Err(left_open(
            assignment,
            "its attach was refused or not answered",
        )),
    }
}

fn left_open(assignment: &Assignment, why: &str) -> (Ended, Answer) {
    crate::log_line!(
        "cyfr-runner: {} is left open: {why}",
        assignment.attempt.execution_id
    );
    (
        Ended {
            closed: false,
            unclean: false,
        },
        Answer::failed(words::ENDED),
    )
}

async fn execute(
    engine: Arc<Engine>,
    host: Arc<Host>,
    digest: Digest,
    imports: Arc<Run>,
    input: Zeroizing<Vec<u8>>,
) -> Run_ {
    // A node that consents no memory at all runs nothing: its store could
    // hold no memory, and nothing of the reagent is fetched for it.
    if imports.limits.max_memory_bytes == 0 {
        return Run_::Failed(words::NO_MEMORY.to_owned());
    }
    let turn = engine.turn(digest).await;
    let component = match engine.kept(digest) {
        Some(component) => component,
        None => {
            let bytes = match fetch(&host, digest).await {
                Ok(bytes) => bytes,
                Err(sentence) => return Run_::Failed(sentence),
            };
            match engine.compile(digest, bytes).await {
                Ok(component) => component,
                Err(sentence) => return Run_::Failed(sentence),
            }
        }
    };
    drop(turn);
    match engine.run(&component, imports, input).await {
        Ok(output) => match recorded(&output) {
            Ok(output) => Run_::Output(output),
            Err(sentence) => Run_::Failed(sentence),
        },
        Err(Failure::Ended(sentence)) => Run_::Failed(sentence),
        // A call its stop kept from being sent: closed as the stop closes
        // it, whichever of the two the attempt reads first.
        Err(Failure::Stopped) => Run_::Stopped(words::CANCELLED.to_owned()),
        Err(Failure::Refused(sentence)) => Run_::Failed(sentence),
        Err(Failure::Call(reason)) => Run_::CallRefused(reason),
    }
}

/// A reagent's result `output` as its attempt records it, or the sentence
/// that says why CYFR would read none of it. Its text is the boundary's own
/// JSON (`crate::boundary`): nested no deeper than the component model's
/// types, far under the depth a document is read to, and no integer past 20
/// digits.
pub fn recorded(output: &str) -> Result<Document, String> {
    if scan(output.as_bytes()).values > MAX_ARGUMENT_VALUES {
        return Err(words::output_too_many());
    }
    Ok(Document::of(output).expect("the boundary writes JSON a reader reads"))
}

// The reagent's bytes, by its digest, only when they hash to it.
async fn fetch(host: &Host, digest: Digest) -> Result<Vec<u8>, String> {
    let outcome = host
        .call(
            Callback::FetchArtifact,
            args([("digest", Value::String(digest.to_string()))]),
        )
        .await;
    let bytes = match outcome {
        Outcome::Answered(Reading::Ok(encoded)) => {
            encoded.value().as_str().and_then(b64::decode_carried)
        }
        Outcome::TooDeep => return Err(words::answer_too_deep(Callback::FetchArtifact)),
        _ => None,
    };
    let Some(bytes) = bytes else {
        crate::log_line!("cyfr-runner: the artifact {digest} was not fetched");
        return Err(words::NOT_FETCHED.to_owned());
    };
    if Digest::of(&bytes) != digest {
        return Err(words::NOT_DIGEST.to_owned());
    }
    Ok(bytes)
}

async fn close(host: &Host, outcome: Run_) -> (Ended, Answer) {
    // A child ends before its parent: the children the guest stopped have
    // closed before the parent closes.
    host.settle_children().await;
    host.settle_fetches().await;
    let uncertain = host.uncertain().await;
    if uncertain != Value::Array(vec![]) {
        host.doubts();
    }
    let stopped = matches!(
        outcome,
        Run_::Stopped(_) | Run_::TimedOut(_) | Run_::Unbegun
    );
    let end = match outcome {
        Run_::Output(output) => End::Completed(output),
        Run_::Failed(sentence) => End::Failed(sentence),
        Run_::CallRefused(reason) => End::Refused(reason),
        // Nothing it asked for by its time is in doubt, so what it did is
        // known: it failed, as its waiter and CYFR are both told.
        Run_::TimedOut(sentence) if !host.in_doubt() => End::Failed(sentence),
        Run_::Unbegun => End::Failed(words::CANCELLED.to_owned()),
        Run_::TimedOut(sentence) | Run_::Stopped(sentence) => End::Abandoned(sentence),
    };
    let abandoned = matches!(end, End::Abandoned(_));
    if abandoned {
        host.doubts();
    }
    // What the runner itself knows of the run, should CYFR not record it.
    let unrecorded = match &end {
        End::Abandoned(sentence) => Answer::Uncertain(Zeroizing::new(sentence.clone())),
        _ => Answer::failed(words::ENDED),
    };
    let op = end.op();
    let mut answer = record(host, end, &uncertain).await;
    // An output past the room a close carries is measured as its complete
    // is sealed, before anything is posted: the attempt closes failed,
    // saying so, rather than left open unrecorded.
    let op = if op == Callback::Complete && matches!(answer, Outcome::TooLarge) {
        let end = End::Failed(words::output_too_large());
        let op = end.op();
        answer = record(host, end, &uncertain).await;
        op
    } else {
        op
    };
    let ended_elsewhere = matches!(answer, Outcome::Answered(Reading::Refused("ended")));
    // A complete CYFR answers with the output as recorded, or with a
    // failure it recorded instead; a fail with the failure as recorded. An
    // abandoned run is answered as one whose effect is not known.
    let recorded = match (op, answer) {
        (Callback::Complete, Outcome::Answered(Reading::Ok(output))) => {
            Some(Answer::Output(crate::wire::to_bytes(output.value())))
        }
        (Callback::Complete, Outcome::Answered(Reading::Failed(message))) => {
            Some(Answer::Failed(message))
        }
        (Callback::Fail, Outcome::Answered(Reading::Ok(recorded))) => match recorded.value() {
            Value::String(message) if abandoned => {
                Some(Answer::Uncertain(Zeroizing::new(message.clone())))
            }
            Value::String(message) => Some(Answer::Failed(Zeroizing::new(message.clone()))),
            _ => None,
        },
        _ => None,
    };
    // A close CYFR refuses because another's write already ended the row
    // (its cancel, a lapse, its parent's close) is closed by that write:
    // the attempt is fenced, as a cancelled child is, and its subtree goes
    // on, whichever of the refusal and the keeper's cancel arrives first.
    if recorded.is_none() && ended_elsewhere {
        let ended = Ended {
            closed: true,
            unclean: true,
        };
        return (ended, Answer::failed(words::ENDED_ELSEWHERE));
    }
    if recorded.is_none() {
        crate::log_line!(
            "cyfr-runner: {}'s {} was refused or not answered",
            host.execution_id(),
            op.name()
        );
    }
    let ended = Ended {
        closed: recorded.is_some(),
        unclean: stopped || host.lost(),
    };
    (ended, recorded.unwrap_or(unrecorded))
}

/// How an attempt closes, as its outcome says it
/// (`contracts/vectors/host_api.json`, `outcome_cases`).
#[derive(Debug)]
pub enum End {
    /// The reagent's function returned: its result's JSON form.
    Completed(Document),
    /// The run ended in this sentence.
    Failed(String),
    /// The boundary refused the call before anything of the reagent ran.
    Refused(BoundaryRefusal),
    /// The runner stopped the reagent's call, in this sentence.
    Abandoned(String),
}

impl End {
    /// The host call this end is closed with.
    pub fn op(&self) -> Callback {
        match self {
            End::Completed(_) => Callback::Complete,
            End::Failed(_) | End::Refused(_) | End::Abandoned(_) => Callback::Fail,
        }
    }

    /// The outcome that closes the attempt with this end, and with what it
    /// cannot know the effect of (`Host::uncertain`). A refused call ran
    /// nothing and leaves nothing uncertain: one that did ran after all, so
    /// it closes failed, its posts with it.
    pub fn outcome(
        self,
        attempt: &str,
        execution_id: &str,
        fence: u64,
        uncertain: &Value,
    ) -> Closing {
        let end = match self {
            End::Refused(reason) if *uncertain != Value::Array(vec![]) => {
                End::Failed(reason.message().to_owned())
            }
            end => end,
        };
        let text = |text: &str| Value::String(text.to_owned());
        let mut outcome = args([
            ("attempt", text(attempt)),
            ("execution_id", text(execution_id)),
            ("fence", Value::from(fence)),
            ("uncertain", uncertain.clone()),
        ]);
        let mut output = None;
        outcome.extend(args(match end {
            End::Completed(document) => {
                output = Some(document);
                vec![("status", text("completed"))]
            }
            End::Failed(sentence) => vec![
                ("status", text("failed")),
                ("error", Value::String(sentence)),
                ("abandoned", Value::Bool(false)),
            ],
            End::Refused(reason) => {
                vec![("status", text("refused")), ("reason", text(reason.name()))]
            }
            End::Abandoned(sentence) => vec![
                ("status", text("failed")),
                ("error", Value::String(sentence)),
                ("abandoned", Value::Bool(true)),
            ],
        }));
        Closing { outcome, output }
    }
}

/// An attempt's outcome as its close says it, with the output it completed
/// with.
pub struct Closing {
    outcome: Map<String, Value>,
    output: Option<Document>,
}

impl Serialize for Closing {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let output = self.output.iter().map(|output| ("output", output));
        let mut members = serializer.serialize_map(None)?;
        for (name, value) in &self.outcome {
            members.serialize_entry(name, value)?;
        }
        for (name, output) in output {
            members.serialize_entry(name, output)?;
        }
        members.end()
    }
}

/// The body of the call `op` with `args`, whose strings are cleared as they
/// are let go of here: a call that waits holds its body alone.
fn written(op: Callback, args: Map<String, Value>) -> Zeroizing<String> {
    let args = Json::from_value(Value::Object(args));
    request_body(op.name(), args.value())
}

// Close the attempt with `end`, and what it cannot know the effect of.
async fn record(host: &Host, end: End, uncertain: &Value) -> Outcome {
    let op = end.op();
    let outcome = end.outcome(host.attempt(), host.execution_id(), host.fence(), uncertain);
    let body = request_body(op.name(), &BTreeMap::from([("outcome", &outcome)]));
    drop(outcome);
    host.record(op, &body).await
}

/// The JSON object `members` as host call args.
fn args(members: impl IntoIterator<Item = (&'static str, Value)>) -> Map<String, Value> {
    crate::imports::args(members)
}

/// What a renewal leaves of a lease held until `until`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Renewal {
    /// CYFR renewed it to this instant.
    Renewed(u64),
    /// CYFR's store could not answer, and the lease last held still holds.
    Held,
    /// The lease is no longer this attempt's: CYFR said so, gave no
    /// answer, or could not answer once it had run out.
    Lapsed,
}

/// Renew `attempt`'s lease, held until `until`, at `now`.
pub async fn renew(
    post: &mut impl Post,
    caller: &Caller,
    attempt: &str,
    until: u64,
    now: u64,
) -> Renewal {
    let renewal = host::call(
        post,
        caller,
        Callback::Renew,
        &written(
            Callback::Renew,
            args([(
                "attempts",
                Value::Array(vec![Value::String(attempt.to_owned())]),
            )]),
        ),
    )
    .await;
    match renewal {
        Outcome::Answered(Reading::Ok(renewals)) => match renewals
            .value()
            .get(attempt)
            .and_then(|renewal| renewal.get("lease_until"))
            .and_then(Value::as_u64)
        {
            Some(until) => Renewal::Renewed(until),
            None => Renewal::Lapsed,
        },
        Outcome::Answered(Reading::Refused("unavailable")) if now < until => Renewal::Held,
        _ => Renewal::Lapsed,
    }
}

/// Renew `attempt`'s lease, held until `until`, every `LEASE_TICK`; ends
/// when it lapses.
pub async fn watch(post: &mut impl Post, caller: &Caller, attempt: &str, mut until: u64) {
    loop {
        tokio::time::sleep(LEASE_TICK).await;
        match renew(post, caller, attempt, until, now_ms()).await {
            Renewal::Renewed(renewed) => until = renewed,
            Renewal::Held => {}
            Renewal::Lapsed => return,
        }
    }
}
