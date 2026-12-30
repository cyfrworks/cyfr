// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Everything `cyfrd` does in the background, each part under a name and a
//! policy, ended in the reverse of the order it began.
//!
//! This is the one place that starts a task. What lives long is begun again
//! when it faults, as its scope's policy says, and past that the fault is the
//! scope's own, and at last the process's. An effect belongs to its scope and
//! not to whoever asked for it: it goes on when they stop waiting.

use std::collections::{BTreeMap, VecDeque};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use prima::task::{BoxFuture, Canceller, Computing, Exit, Tasks, Token, Work};
use tokio::runtime::Handle;
use tokio::sync::watch;
use tokio::task::{AbortHandle, JoinHandle};
use tokio::time::{Instant, sleep, timeout_at};

/// What a scope does when something that lives long in it faults.
#[derive(Debug, Clone, Copy)]
pub(crate) enum Policy {
    /// The fault is the scope's at once.
    Never,
    /// It is begun again, `max` times within `within` at most.
    OnFault { max: usize, within: Duration },
    /// It is begun again, however often.
    Always,
}

/// How long it waits before it is begun again: twice as long each time.
const FIRST_RETRY: Duration = Duration::from_millis(100);
const LAST_RETRY: Duration = Duration::from_secs(5);

/// What could not go on, and past which nothing is begun again.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Fault {
    /// The names of its scopes and its own.
    pub(crate) of: String,
    /// Its own word for why, or that it panicked.
    pub(crate) why: String,
}

/// One thing a scope began.
#[derive(Clone)]
enum Child {
    /// It lives until its token is cancelled.
    Lives(&'static str, Arc<Canceller>, Going),
    /// It ends by itself.
    Effect(&'static str, Going),
    Scope(Scope),
}

/// How long one that was cut off has to be gone. It is, wherever it next
/// waits for anything.
const GONE_WITHIN: Duration = Duration::from_secs(1);

/// A task, and whether it is still there.
#[derive(Clone)]
struct Going {
    ended: watch::Receiver<bool>,
    aborts: AbortHandle,
}

impl Going {
    /// Whether it ended by `deadline`. One that did not is cut off, and
    /// nothing of it goes on after this.
    async fn ends_by(mut self, deadline: Instant) -> bool {
        // An error is that the task is gone, which is an end.
        let ended = timeout_at(deadline, self.ended.wait_for(|ended| *ended));
        let in_time = ended.await.is_ok();
        if !in_time {
            self.aborts.abort();
            let gone = Instant::now() + GONE_WITHIN;
            let _ = timeout_at(gone, self.ended.wait_for(|ended| *ended)).await;
        }
        in_time
    }
}

#[derive(Default)]
struct Children {
    /// In the order they began.
    all: BTreeMap<u64, Child>,
    begun: u64,
    /// Nothing that would live long is begun once the scope closes,
    closing: bool,
    /// and nothing at all once it has closed, or its time is up.
    closed: bool,
}

struct Inner {
    name: &'static str,
    policy: Policy,
    on: Handle,
    children: Mutex<Children>,
    /// The first fault that nothing was left to take, for the process.
    fault: watch::Sender<Option<Fault>>,
    /// The scope this is in, and none for the first.
    within: Option<Scope>,
}

/// Clones are the same scope.
#[derive(Clone)]
pub(crate) struct Scope(Arc<Inner>);

/// Cuts its task off when it is dropped: one start of a thing that lives
/// long ends with whoever began it.
struct OneStart(JoinHandle<Exit>);

impl Drop for OneStart {
    fn drop(&mut self) {
        self.0.abort();
    }
}

impl Scope {
    /// The scope every other is inside, on the runtime of `on`.
    pub(crate) fn root(on: Handle) -> Self {
        Self::new("home", Policy::Never, on, None)
    }

    fn new(name: &'static str, policy: Policy, on: Handle, within: Option<Self>) -> Self {
        Self(Arc::new(Inner {
            name,
            policy,
            on,
            children: Mutex::default(),
            fault: watch::Sender::new(None),
            within,
        }))
    }

    /// A scope inside this one, that ends with it.
    pub(crate) fn child(&self, name: &'static str, policy: Policy) -> Self {
        let child = Self::new(name, policy, self.0.on.clone(), Some(self.clone()));
        child.children().closed = self.children().closed;
        self.begin(false, |_| Child::Scope(child.clone()));
        child
    }

    fn children(&self) -> MutexGuard<'_, Children> {
        let children = self.0.children.lock();
        children.unwrap_or_else(PoisonError::into_inner)
    }

    /// Keeps what `begins` begins, under a number of its own. `lives` is
    /// whether that would live long.
    fn begin(&self, lives: bool, begins: impl FnOnce(u64) -> Child) {
        let mut children = self.children();
        if children.closed || lives && children.closing {
            return;
        }
        let number = children.begun;
        children.begun += 1;
        // Whatever it begins forgets itself under the same lock, and so not
        // before it is kept.
        let child = begins(number);
        children.all.insert(number, child);
    }

    /// Starts `work`, which this scope forgets once it has ended.
    fn task(&self, number: u64, work: impl Future<Output = ()> + Send + 'static) -> Going {
        let ((ends, ended), scope) = (watch::channel(false), self.clone());
        let one = self.0.on.spawn(async move {
            // Said however it ends, in a panic too.
            struct Ends(watch::Sender<bool>, Scope, u64);
            impl Drop for Ends {
                fn drop(&mut self) {
                    self.0.send_replace(true);
                    self.1.children().all.remove(&self.2);
                }
            }
            let _ends = Ends(ends, scope, number);
            work.await;
        });
        let aborts = one.abort_handle();
        Going { ended, aborts }
    }

    /// Begins `work` once and never again: a fault in it is the scope's.
    pub(crate) fn once(
        &self,
        name: &'static str,
        work: impl FnOnce(Token) -> BoxFuture<'static, Exit>,
    ) {
        let (over, token) = Token::new();
        let work = work(token.clone());
        self.begin(true, |number| {
            let scope = self.clone();
            let one = async move {
                if let Err(why) = start(&scope.0.on, work).await
                    && !token.is_cancelled()
                {
                    scope.faults(name, why);
                }
            };
            Child::Lives(name, over.into(), self.task(number, one))
        });
    }

    /// Takes a fault of `name`'s that nothing is begun again after.
    fn faults(&self, name: &str, why: String) {
        let of = format!("{}.{name}", self.0.name);
        match &self.0.within {
            Some(within) => within.faults(&of, why),
            None => {
                let first = Fault { of, why };
                self.0.fault.send_if_modified(|fault| {
                    let is_first = fault.is_none();
                    fault.get_or_insert(first);
                    is_first
                });
            }
        }
    }

    /// Ready once something could not go on, past the first scope.
    pub(crate) async fn faulted(&self) -> Fault {
        let mut fault = self.0.fault.subscribe();
        let found = fault.wait_for(Option::is_some).await;
        match found.ok().and_then(|fault| fault.clone()) {
            Some(fault) => fault,
            None => std::future::pending().await,
        }
    }

    /// How much was begun in it so far, by which `is_at_work` knows what was
    /// begun since.
    pub(crate) fn begun(&self) -> u64 {
        self.children().begun
    }

    /// Whether anything goes on in it but what has lived there since it had
    /// `begun` so much: any effect, and whatever was to live long after that.
    pub(crate) fn is_at_work(&self, begun: u64) -> bool {
        self.children()
            .all
            .iter()
            .any(|(number, child)| match child {
                Child::Lives(..) => *number >= begun,
                Child::Effect(..) => true,
                Child::Scope(scope) => scope.is_at_work(0),
            })
    }

    /// The names of everything that goes on in it, as deep as it goes.
    pub(crate) fn names(&self) -> Vec<String> {
        let children = self.children();
        let mut names = Vec::new();
        for child in children.all.values() {
            match child {
                Child::Lives(name, ..) | Child::Effect(name, _) => names.push((*name).to_owned()),
                Child::Scope(scope) => names.extend(
                    scope
                        .names()
                        .into_iter()
                        .map(|name| format!("{}.{name}", scope.0.name)),
                ),
            }
        }
        names
    }

    /// Ends everything in it, the last that began first. What lives long is
    /// told to end before any of it is waited for, so that it begins nothing
    /// more, and an effect is waited for. Whatever is left at `deadline` is
    /// cut off, and the names of the effects among it are answered: nobody
    /// knows what came of those.
    ///
    /// Whoever stops waiting for this may ask again: what has not ended is
    /// still here.
    pub(crate) fn close(&self, deadline: Instant) -> BoxFuture<'_, Vec<String>> {
        Box::pin(async move {
            {
                let mut children = self.children();
                children.closing = true;
                for child in children.all.values().rev() {
                    if let Child::Lives(_, over, _) = child {
                        over.cancel();
                    }
                }
            }
            let mut dropped = Vec::new();
            while let Some((number, last)) = self.last(deadline) {
                match last {
                    Child::Lives(_, _, going) => {
                        going.ends_by(deadline).await;
                    }
                    Child::Effect(name, going) => {
                        if !going.ends_by(deadline).await {
                            dropped.push(format!("{}.{name}", self.0.name));
                        }
                    }
                    Child::Scope(scope) => dropped.extend(scope.close(deadline).await),
                }
                self.children().all.remove(&number);
            }
            dropped
        })
    }

    /// What began last of all that is there, or none once the scope has
    /// closed. Past `deadline` nothing is begun any more, by what is cut off
    /// either.
    fn last(&self, deadline: Instant) -> Option<(u64, Child)> {
        let mut children = self.children();
        let last = children.all.last_key_value();
        let last = last.map(|(number, last)| (*number, last.clone()));
        children.closed |= last.is_none() || Instant::now() >= deadline;
        last
    }
}

/// One start of `work`, and why it faulted if it did. A panic is a fault of
/// its own task and of nothing else.
async fn start(on: &Handle, work: BoxFuture<'static, Exit>) -> Result<(), String> {
    let mut one = OneStart(on.spawn(work));
    match (&mut one.0).await {
        Ok(Exit::Done) => Ok(()),
        Ok(Exit::Fault(reason)) => Err(reason.as_str().to_owned()),
        Err(_) => Err("panicked".to_owned()),
    }
}

/// Begins `work` again and again, as `policy` says, until it is done or
/// `token` is cancelled. An error is the fault it was not begun again after.
async fn keeps(
    on: &Handle,
    policy: Policy,
    name: &str,
    work: &Work,
    token: &Token,
) -> Result<(), String> {
    let (mut faults, mut wait) = (VecDeque::new(), FIRST_RETRY);
    loop {
        let Err(why) = start(on, work(token.clone())).await else {
            return Ok(());
        };
        if token.is_cancelled() {
            eprintln!("cyfrd: {name} did not end well: {why}");
            return Ok(());
        }
        let now = Instant::now();
        match policy {
            Policy::Never => return Err(why),
            Policy::OnFault { max, within } => {
                faults.retain(|at| now.duration_since(*at) < within);
                if faults.is_empty() {
                    wait = FIRST_RETRY;
                }
                if faults.len() >= max {
                    return Err(why);
                }
                faults.push_back(now);
            }
            Policy::Always => {}
        }
        eprintln!("cyfrd: {name} is begun again: {why}");
        tokio::select! {
            () = token.cancelled() => return Ok(()),
            () = sleep(wait) => {}
        }
        wait = (wait * 2).min(LAST_RETRY);
    }
}

/// Work that `does` of what it is `of`, each time it is begun.
pub(crate) fn work<S, F>(of: S, does: impl Fn(S, Token) -> F + Send + Sync + 'static) -> Work
where
    S: Clone + Send + Sync + 'static,
    F: Future<Output = Exit> + Send + 'static,
{
    Box::new(move |token| Box::pin(does(of.clone(), token)))
}

impl Tasks for Scope {
    fn effect(&self, name: &'static str, work: BoxFuture<'static, ()>) {
        self.begin(false, |number| Child::Effect(name, self.task(number, work)));
    }

    /// It cannot be cut off where it is: a scope that waited for it in vain
    /// says so, and leaves it to end by itself.
    fn computes(&self, name: &'static str, work: Computing) {
        self.begin(false, |number| {
            let computed = self.0.on.spawn_blocking(work);
            let ends = async move { drop(computed.await) };
            Child::Effect(name, self.task(number, ends))
        });
    }

    fn run(&self, name: &'static str, work: Work) {
        let (over, token) = Token::new();
        self.begin(true, |number| {
            let scope = self.clone();
            let lives = async move {
                let Inner { on, policy, .. } = &*scope.0;
                if let Err(why) = keeps(on, *policy, name, &work, &token).await {
                    scope.faults(name, why);
                }
            };
            Child::Lives(name, over.into(), self.task(number, lives))
        });
    }
}

#[cfg(test)]
#[path = "../tests/unit/scope.rs"]
mod tests;
