// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The runner's loop: one subtree at a time from its service, over the
//! control channel, each from its `assign` to its `complete`.
//!
//! An `assign` carries the signed assignment, the input its digest binds
//! and the attempt's opened keys. The runner reads the assignment, which
//! must name the service and boot its environment does, and the input,
//! which must be a JSON object; binds its relay to the attempt, opening
//! the relay over the stream it was given with its first assignment; and
//! runs the root's attempt (`crate::attempt`). An assignment that does not read, or a relay that
//! cannot carry it, is not the service's to have sent: the runner ends
//! with 1 and the service reports what it assigned.
//!
//! **A subtree** is its root's attempt and every child a reagent of it
//! starts (`Tree::start_child`), each an attempt of its own run on a task
//! of its own, its own store with it. A child runs only once its `child`
//! frame is written to the service; one whose frame is not written runs
//! nothing and is given back. The subtree holds an attempt only while it
//! runs: an attempt that ends leaves it, and a child's leaves the relay
//! once nothing of it is outstanding there, so a thousand children one
//! after another hold what one holds. At most `crate::control::MAX_OPEN`
//! run at once, as many as one `exit` can name; a child past them is not
//! started, and is given back. An execution the subtree runs already,
//! admitted again, is not started again, and the running child is left as
//! it is. An attempt whose guest asks for a credential's value has the
//! service vouch for the key it drew (`Tree::vouched_for`), and a `vouched`
//! is handed to the attempt it names; one for no attempt here is dropped.
//! A `cancel_child` naming a running child stops it: its
//! reagent's call is dropped and it closes `abandoned`. So does a child
//! whose waiter is gone (its parent's call or store), which is how
//! nothing of a reagent's children outlives it. A cancel naming the root,
//! or nothing running in the subtree, is ignored.
//!
//! **The subtree completes** once every attempt of it has ended with its
//! close recorded, a cancelled child's close excepted, whose cancel fences
//! it: the runner sends `complete`, `clean` only when no attempt was
//! stopped or ended a call lost or uncertain, no child was cancelled, and
//! nothing is outstanding on its relay. An attempt left open, other than a
//! cancelled child's, ends the subtree: the rest are stopped where they
//! stand, and the runner sends `exit` naming every attempt still open and
//! ends with 1. So does the relay's end, which leaves the runner no way to
//! CYFR.
//!
//! **Reuse.** After a clean `complete` the runner takes the service's next
//! `assign`: the service decides reuse. What a subtree held went with its attempts: their stores,
//! fetches, children's trackers and keys. Only the engine's compiles stay,
//! each for its fifteen minutes (`crate::engine`). The runner's own last
//! line is that it runs nothing for anyone it should not, whatever its
//! service sends: an `assign` after an unclean `complete`, or one naming
//! another athanor than its first subtree's, runs nothing, and the runner
//! sends `exit` with nothing open and ends with 1.
//!
//! A frame of another kind, an `assign` while a subtree runs, or a line
//! that is not a frame is ignored; a line past the channel's bound ends
//! the runner with 1. When the channel ends the runner ends with 0 once no
//! subtree runs.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use prima::locus::worker::Assignment;
use tokio::sync::mpsc;
use zeroize::Zeroizing;

use crate::attempt::{self, Ended, Start, Told};
use crate::control::{Environment, Lines, Message, Received, Writer};
use crate::engine::Engine;
use crate::relay::Relay;
use crate::wire::read;

/// How long the service has to vouch for an attempt's key: it signs at once,
/// in the order the channel brings what it is asked.
pub const VOUCHED_WITHIN: std::time::Duration = std::time::Duration::from_secs(10);

/// A signal that stops one attempt: once given it stays given, and every
/// copy of it gives the same one.
#[derive(Clone)]
pub struct Stop(Arc<tokio::sync::watch::Sender<bool>>);

impl Stop {
    pub fn new() -> Stop {
        Stop(Arc::new(tokio::sync::watch::channel(false).0))
    }

    /// Give the signal.
    pub fn stop(&self) {
        self.0.send_replace(true);
    }

    /// Whether the signal is given.
    pub fn is_stopped(&self) -> bool {
        *self.0.borrow()
    }

    /// Wait until the signal is given.
    pub async fn stopped(&self) {
        let mut given = self.0.subscribe();
        let _ = given.wait_for(|given| *given).await;
    }
}

impl Default for Stop {
    fn default() -> Stop {
        Stop::new()
    }
}

/// A `Stop` given when it is dropped, unless disarmed first: what a waiter
/// holds of the child it waits for, so a waiter that goes stops it.
pub struct StopOnDrop(Option<Stop>);

impl StopOnDrop {
    pub fn new(stop: Stop) -> StopOnDrop {
        StopOnDrop(Some(stop))
    }

    /// Drop it without giving the signal: the child has answered.
    pub fn disarm(mut self) {
        self.0 = None;
    }
}

impl Drop for StopOnDrop {
    fn drop(&mut self) {
        if let Some(stop) = &self.0 {
            stop.stop();
        }
    }
}

/// Why a child was not started: nothing of it ran, and its admission is
/// to be given back.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unstarted {
    /// The subtree runs its execution already: the running child is left
    /// as it is.
    Known,
    /// The subtree runs as many attempts as one `exit` can name
    /// (`crate::control::MAX_OPEN`).
    Full,
    /// Its `child` frame was not written: the service would not know of
    /// it.
    Unannounced,
    /// The subtree is ending.
    Ending,
}

/// The attempts of the subtree a runner runs.
pub struct Tree {
    athanor_id: String,
    root: String,
    state: Mutex<State>,
    finished: mpsc::UnboundedSender<Finished>,
    launches: mpsc::UnboundedSender<Launch>,
}

/// A child for the loop to run, on the runner's thread.
struct Launch {
    start: Start,
    runner: attempt::Runner,
    stop: Stop,
    waiter: Option<tokio::sync::oneshot::Sender<Told>>,
}

#[derive(Default)]
struct State {
    /// The subtree's attempts still running, or reserved and not yet
    /// started, by execution: each leaves when it ends.
    entries: BTreeMap<String, Entry>,
    /// A child was cancelled, or an attempt ended what the runner does not
    /// know: the subtree completes not clean.
    unclean: bool,
    /// The subtree is ending: no child starts.
    ending: bool,
}

/// One attempt of the subtree, by its execution.
struct Entry {
    attempt: String,
    /// The Locus's word for the attempt's key, once the service gave it.
    vouched: tokio::sync::watch::Sender<Option<String>>,
    stop: Stop,
    task: Option<tokio::task::AbortHandle>,
    cancelled: bool,
}

impl Entry {
    fn new(attempt: &str, stop: Stop) -> Entry {
        Entry {
            attempt: attempt.to_owned(),
            vouched: tokio::sync::watch::channel(None).0,
            stop,
            task: None,
            cancelled: false,
        }
    }
}

/// An attempt's end, as its task reports it.
struct Finished {
    execution_id: String,
    ended: Ended,
}

impl Tree {
    fn new(
        athanor_id: &str,
        root: &str,
        finished: mpsc::UnboundedSender<Finished>,
        launches: mpsc::UnboundedSender<Launch>,
    ) -> Arc<Tree> {
        Arc::new(Tree {
            athanor_id: athanor_id.to_owned(),
            root: root.to_owned(),
            state: Mutex::new(State::default()),
            finished,
            launches,
        })
    }

    /// A subtree of the root `root` for `athanor_id` that no loop serves,
    /// for a run outside one (the crate's import tests): its attempts' ends
    /// are reported to nobody.
    pub fn unserved(athanor_id: &str, root: &str) -> Arc<Tree> {
        Tree::new(
            athanor_id,
            root,
            mpsc::unbounded_channel().0,
            mpsc::unbounded_channel().0,
        )
    }

    /// The athanor the subtree runs for.
    pub fn athanor_id(&self) -> &str {
        &self.athanor_id
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().expect("the subtree's state")
    }

    /// Start the child `start` on `runner`, once its `child` frame is
    /// written to the service; `waiter` is answered its close, and `stop`
    /// stops it, as its waiter's going and a `cancel_child` do. A child not
    /// started is handed back, with why: nothing of it ran.
    pub async fn start_child(
        self: &Arc<Tree>,
        start: Start,
        runner: attempt::Runner,
        stop: Stop,
        waiter: Option<tokio::sync::oneshot::Sender<Told>>,
    ) -> Result<(), (Unstarted, Box<Start>)> {
        let execution_id = start.assignment.attempt.execution_id.clone();
        let attempt = start.assignment.attempt.attempt.clone();
        {
            let mut state = self.lock();
            if state.ending {
                return Err((Unstarted::Ending, Box::new(start)));
            }
            if execution_id == self.root || state.entries.contains_key(&execution_id) {
                return Err((Unstarted::Known, Box::new(start)));
            }
            if state.entries.len() >= crate::control::MAX_OPEN {
                return Err((Unstarted::Full, Box::new(start)));
            }
            state
                .entries
                .insert(execution_id.clone(), Entry::new(&attempt, stop.clone()));
        }
        // Until it is handed to the loop, a child whose parent's call was
        // dropped while its frame was being written runs nothing: it
        // leaves the subtree and the relay, and the parent's close settles
        // it (`crate::imports::invoke`). A frame already queued is still
        // written, and names a child the service forgets with the subtree.
        let reserved = Reserved {
            tree: self,
            execution_id: Some(execution_id.clone()),
        };
        let child = Message::Child {
            execution_id: execution_id.clone(),
            attempt,
        };
        // The child runs only once its frame is written: a write that
        // failed runs nothing of it.
        if runner.control.send_flushed(&child).await.is_err() {
            reserved.handed();
            self.lock().entries.remove(&execution_id);
            return Err((Unstarted::Unannounced, Box::new(start)));
        }
        let launch = Launch {
            start,
            runner,
            stop,
            waiter,
        };
        if let Err(unsent) = self.launches.send(launch) {
            return Err((Unstarted::Ending, Box::new(unsent.0.start)));
        }
        reserved.handed();
        Ok(())
    }

    // Run `launch` on the runner's thread, as a task of its own; its end
    // is reported to the loop once its waiter has been answered. The loop
    // launches only a child its subtree holds, and a subtree that ends
    // either holds none or ends the loop with it, so no launch meets one
    // ending.
    fn launch(self: &Arc<Tree>, launch: Launch) {
        let Launch {
            start,
            runner,
            stop,
            waiter,
        } = launch;
        let execution_id = start.assignment.attempt.execution_id.clone();
        let tree = self.clone();
        let mut state = self.lock();
        let reported = execution_id.clone();
        let task = tokio::task::spawn_local(async move {
            let (ended, told) = attempt::run(start, runner, stop).await;
            if let Some(waiter) = waiter {
                let _ = waiter.send(told);
            }
            tree.report(&reported, ended);
        });
        if let Some(entry) = state.entries.get_mut(&execution_id) {
            entry.task = Some(task.abort_handle());
        }
    }

    /// The Locus's word that `public_key` is the attempt's of `execution_id`,
    /// which the service gives once it is asked on `control`: the same word
    /// each time, for the attempt has one key. None where the subtree runs no
    /// such attempt, or the service answers nothing within `VOUCHED_WITHIN`.
    pub async fn vouched_for(
        &self,
        control: &Writer,
        execution_id: &str,
        public_key: &str,
    ) -> Option<String> {
        let (attempt, mut vouched) = {
            let state = self.lock();
            let entry = state.entries.get(execution_id)?;
            (entry.attempt.clone(), entry.vouched.subscribe())
        };
        let told = vouched.borrow_and_update().clone();
        if told.is_some() {
            return told;
        }
        let ask = Message::Recipient {
            execution_id: execution_id.to_owned(),
            attempt,
            public_key: public_key.to_owned(),
        };
        let told = async {
            control.send_flushed(&ask).await.ok()?;
            let told = vouched.wait_for(Option::is_some).await.ok()?;
            told.clone()
        };
        tokio::time::timeout(VOUCHED_WITHIN, told).await.ok()?
    }

    /// Hand `signature` to the attempt it is the word for: whether the
    /// subtree runs it.
    pub fn vouch(&self, execution_id: &str, attempt: &str, signature: &str) -> bool {
        let state = self.lock();
        let entry = state.entries.get(execution_id);
        let Some(entry) = entry.filter(|entry| entry.attempt == attempt) else {
            return false;
        };
        entry.vouched.send_replace(Some(signature.to_owned()));
        true
    }

    /// Record a doubt about the subtree that no attempt's end carries (a
    /// child admitted again while it runs): it completes not clean.
    pub fn doubt(&self) {
        self.lock().unclean = true;
    }

    fn report(&self, execution_id: &str, ended: Ended) {
        let _ = self.finished.send(Finished {
            execution_id: execution_id.to_owned(),
            ended,
        });
    }

    /// Stop the child `execution_id` for its service's `cancel_child`: the
    /// subtree completes not clean, however the child then ends (a cancel
    /// racing its close included), and a close CYFR does not record for it
    /// ends nothing: the cancel fences it. Whether it is a running child of
    /// this subtree; one that ended is no longer.
    fn cancel(&self, execution_id: &str) -> bool {
        let mut state = self.lock();
        let Some(entry) = state.entries.get_mut(execution_id) else {
            return false;
        };
        entry.cancelled = true;
        entry.stop.stop();
        state.unclean = true;
        true
    }

    // Record the end of `execution_id`'s attempt, which the subtree holds
    // no more: the attempt, and what the subtree comes to, or none while
    // any attempt of it still runs.
    fn ended(&self, execution_id: &str, ended: Ended) -> (String, Option<Settled>) {
        let mut state = self.lock();
        let entry = state
            .entries
            .remove(execution_id)
            .expect("an attempt the subtree holds");
        if !ended.closed && !entry.cancelled {
            let mut open = self.end(&mut state);
            open.push(entry.attempt.clone());
            return (entry.attempt, Some(Settled::Open(open)));
        }
        state.unclean |= ended.unclean || !ended.closed;
        if state.entries.is_empty() {
            state.ending = true;
            let unclean = state.unclean;
            return (entry.attempt, Some(Settled::Closed { unclean }));
        }
        (entry.attempt, None)
    }

    /// How many attempt records the subtree holds.
    fn held(&self) -> usize {
        self.lock().entries.len()
    }

    /// End the subtree where it stands: no child starts, every attempt
    /// still running is stopped where it stands, and the attempts left
    /// open are answered, a cancelled child's excepted.
    fn end_now(&self) -> Vec<String> {
        let mut state = self.lock();
        self.end(&mut state)
    }

    fn end(&self, state: &mut State) -> Vec<String> {
        state.ending = true;
        let mut open = Vec::new();
        for entry in state.entries.values_mut() {
            if let Some(task) = &entry.task {
                task.abort();
            }
            if !entry.cancelled {
                open.push(entry.attempt.clone());
            }
        }
        open
    }
}

/// A child reserved in its subtree and not yet handed to the loop.
struct Reserved<'a> {
    tree: &'a Tree,
    execution_id: Option<String>,
}

impl Reserved<'_> {
    fn handed(mut self) {
        self.execution_id = None;
    }
}

impl Drop for Reserved<'_> {
    fn drop(&mut self) {
        if let Some(execution_id) = &self.execution_id {
            self.tree.lock().entries.remove(execution_id);
        }
    }
}

/// What a subtree came to.
enum Settled {
    /// Every attempt ended with its close recorded, or was cancelled.
    Closed { unclean: bool },
    /// An attempt was left open: these attempts are.
    Open(Vec<String>),
}

/// The subtree a runner is running.
struct Running {
    execution_id: String,
    tree: Arc<Tree>,
}

/// What the runner has run.
#[derive(Default)]
struct Ran {
    /// The athanor of its first subtree.
    athanor_id: Option<String>,
    /// A subtree of it completed not clean.
    unclean: bool,
}

/// Serve subtrees from `lines` and `control` until the runner ends,
/// answering its exit status.
///
/// The loop and every attempt's watch (its budget, lease, stop and close)
/// run on the thread that awaits this, in a `LocalSet` of its own; each
/// attempt's reagent work is a task on the runtime's workers.
pub async fn serve<R>(
    environment: Environment,
    engine: Arc<Engine>,
    lines: Lines<R>,
    control: Writer,
    relay_at: Option<tokio::net::UnixStream>,
) -> u8
where
    R: tokio::io::AsyncRead + Unpin,
{
    tokio::task::LocalSet::new()
        .run_until(serving(environment, engine, lines, control, relay_at))
        .await
}

async fn serving<R>(
    environment: Environment,
    engine: Arc<Engine>,
    mut lines: Lines<R>,
    control: Writer,
    mut relay_at: Option<tokio::net::UnixStream>,
) -> u8
where
    R: tokio::io::AsyncRead + Unpin,
{
    let mut relay: Option<Relay> = None;
    let mut running: Option<Running> = None;
    let mut ran = Ran::default();
    let mut closed = false;
    let (finished_tx, mut finished) = mpsc::unbounded_channel::<Finished>();
    let (launch_tx, mut launches) = mpsc::unbounded_channel::<Launch>();
    loop {
        tokio::select! {
            received = lines.next(), if !closed => match received {
                Received::Message(Message::Assign { assignment: token, input, keyed }) => {
                    if let Some(running) = &running {
                        crate::log_line!(
                            "cyfr-runner: assigned while running {}; ignored",
                            running.execution_id
                        );
                        continue;
                    }
                    let Ok(assignment) = Assignment::read(&token).map(Zeroizing::new) else {
                        crate::log_line!("cyfr-runner: the assignment cannot be read; ending");
                        return 1;
                    };
                    let attempt = assignment.attempt.clone();
                    if attempt.service != environment.service_id
                        || assignment.boot != environment.boot
                    {
                        crate::log_line!("cyfr-runner: the assignment names another service or boot; ending");
                        return 1;
                    }
                    if ran.unclean {
                        crate::log_line!(
                            "cyfr-runner: assigned {} after a subtree completed not clean; ending",
                            attempt.execution_id
                        );
                        exit(&control, &environment, Vec::new()).await;
                        return 1;
                    }
                    if ran.athanor_id.as_ref().is_some_and(|athanor| *athanor != attempt.athanor_id) {
                        crate::log_line!(
                            "cyfr-runner: assigned {} for another athanor than its first subtree's; ending",
                            attempt.execution_id
                        );
                        exit(&control, &environment, Vec::new()).await;
                        return 1;
                    }
                    // The input is the call document: a JSON object, which
                    // the run reads as its function and arguments.
                    if !read(&input).is_ok_and(|read| read.value().is_object()) {
                        crate::log_line!("cyfr-runner: the assignment's input is no JSON object; ending");
                        return 1;
                    }
                    if relay.is_none() {
                        match open(relay_at.take()) {
                            Some(opened) => relay = Some(opened),
                            None => {
                                crate::log_line!("cyfr-runner: the relay cannot be opened; ending");
                                return 1;
                            }
                        }
                    }
                    let relay = relay.as_ref().expect("the relay is open");
                    if relay.bind(&attempt.attempt).await.is_err() {
                        crate::log_line!("cyfr-runner: the relay cannot carry the assignment; ending");
                        return 1;
                    }
                    ran.athanor_id = Some(attempt.athanor_id.clone());
                    let execution_id = attempt.execution_id;
                    let tree = Tree::new(
                        &attempt.athanor_id,
                        &execution_id,
                        finished_tx.clone(),
                        launch_tx.clone(),
                    );
                    let stop = Stop::new();
                    tree.lock().entries.insert(
                        execution_id.clone(),
                        Entry::new(&attempt.attempt, stop.clone()),
                    );
                    let start = Start {
                        token,
                        assignment,
                        input,
                        keyed,
                        child: false,
                        unconnected: Arc::default(),
                        time: Arc::default(),
                    };
                    let runner = attempt::Runner {
                        engine: engine.clone(),
                        relay: relay.clone(),
                        control: control.clone(),
                        runner_id: environment.runner_id.clone(),
                        boot: environment.boot.clone(),
                        tree: tree.clone(),
                    };
                    tree.launch(Launch { start, runner, stop, waiter: None });
                    running = Some(Running { execution_id, tree });
                }
                Received::Message(Message::CancelChild { execution_id }) => {
                    match &running {
                        Some(running) if running.execution_id == execution_id => {
                            crate::log_line!("cyfr-runner: cancel_child names the subtree's root {execution_id}; ignored");
                        }
                        Some(running) if running.tree.cancel(&execution_id) => {
                            crate::log_line!("cyfr-runner: cancelled the child {execution_id}");
                        }
                        _ => {
                            crate::log_line!("cyfr-runner: cancel_child names no child here ({execution_id}); ignored");
                        }
                    }
                }
                Received::Message(Message::Vouched { execution_id, attempt, signature }) => {
                    let is_here = running
                        .as_ref()
                        .is_some_and(|running| running.tree.vouch(&execution_id, &attempt, &signature));
                    if !is_here {
                        crate::log_line!("cyfr-runner: vouched names no attempt here ({execution_id}); ignored");
                    }
                }
                Received::Message(other) => {
                    // Its type alone: none of its members reaches the log.
                    crate::log_line!(
                        "cyfr-runner: the service sent a {} frame; ignored",
                        other.type_name()
                    );
                }
                Received::Refused(refusal) => {
                    crate::log_line!("cyfr-runner: the service sent a line that is not a frame: {refusal:?}");
                }
                Received::Oversize => {
                    crate::log_line!("cyfr-runner: the service sent a line past the protocol's bound; ending");
                    return 1;
                }
                Received::Closed => {
                    closed = true;
                    if running.is_none() {
                        return 0;
                    }
                }
            },
            Some(launch) = launches.recv() => {
                // A child of a subtree no longer running is no child of
                // this one: its subtree ended with it named open.
                let execution_id = &launch.start.assignment.attempt.execution_id;
                match &running {
                    Some(current) if current.tree.lock().entries.contains_key(execution_id) => {
                        current.tree.launch(launch);
                    }
                    _ => {}
                }
            }
            Some(Finished { execution_id, ended }) = finished.recv() => {
                let Some(current) = &running else { continue };
                // An end reported by a task of an earlier subtree, which
                // ended with it, is no attempt of this one.
                if !current.tree.lock().entries.contains_key(&execution_id) {
                    continue;
                }
                let (attempt, settled) = current.tree.ended(&execution_id, ended);
                // A child that ended leaves the relay once nothing of it is
                // outstanding; the root's attempt stays until the next bind.
                if execution_id != current.execution_id
                    && let Some(relay) = &relay
                {
                    relay.retire(&attempt);
                }
                match settled {
                    None => {}
                    Some(Settled::Open(open)) => {
                        exit(&control, &environment, open).await;
                        return 1;
                    }
                    Some(Settled::Closed { unclean }) => {
                        let Running { execution_id, tree } =
                            running.take().expect("a running subtree");
                        let (idle, carried) = match &relay {
                            Some(relay) => (relay.idle().await, relay.carried().await),
                            None => (true, 0),
                        };
                        crate::log_line!(
                            "cyfr-runner: {execution_id} completed, holding {} attempt records, \
                             its relay carrying {carried} attempts",
                            tree.held()
                        );
                        let clean = !unclean && idle;
                        ran.unclean |= !clean;
                        let complete = Message::Complete { execution_id, clean };
                        if control.send_flushed(&complete).await.is_err() {
                            return 1;
                        }
                        if closed {
                            return 0;
                        }
                    }
                }
            }
            () = async {
                match &relay {
                    Some(relay) => relay.closed().await,
                    None => std::future::pending().await,
                }
            } => {
                crate::log_line!("cyfr-runner: the relay is closed; ending");
                let open = running.take().map(|running| running.tree.end_now()).unwrap_or_default();
                exit(&control, &environment, open).await;
                return 1;
            }
        }
    }
}

fn open(at: Option<tokio::net::UnixStream>) -> Option<Relay> {
    let (reader, writer) = at?.into_split();
    Some(Relay::start(reader, writer))
}

async fn exit(control: &Writer, environment: &Environment, open: Vec<String>) {
    let exit = Message::Exit {
        runner: environment.runner_id.clone(),
        open,
    };
    let _ = control.send_flushed(&exit).await;
}
