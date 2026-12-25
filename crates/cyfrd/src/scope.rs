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

use prima::task::{BoxFuture, Canceller, Exit, Tasks, Token, Work};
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
enum Child {
    /// It lives until its token is cancelled.
    Lives(&'static str, Canceller, Going),
    /// It ends by itself.
    Effect(&'static str, Going),
    Scope(Scope),
}

/// A task, and whether it is still there.
#[derive(Clone)]
struct Going {
    ended: watch::Receiver<bool>,
    aborts: AbortHandle,
}

impl Going {
    /// Whether it ended by `deadline`. One that did not is cut off.
    async fn ends_by(mut self, deadline: Instant) -> bool {
        let ended = timeout_at(deadline, self.ended.wait_for(|ended| *ended));
        // An error is that the task is gone, which is an end.
        let in_time = ended.await.is_ok();
        if !in_time {
            self.aborts.abort();
        }
        in_time
    }
}

#[derive(Default)]
struct Children {
    /// In the order they began.
    all: BTreeMap<u64, Child>,
    begun: u64,
    /// Nothing is begun once the scope has closed.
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
        self.begin(|_| Child::Scope(child.clone()));
        child
    }

    fn children(&self) -> MutexGuard<'_, Children> {
        let children = self.0.children.lock();
        children.unwrap_or_else(PoisonError::into_inner)
    }

    /// Keeps what `begins` begins, under a number of its own.
    fn begin(&self, begins: impl FnOnce(u64) -> Child) {
        let mut children = self.children();
        if children.closed {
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
        self.begin(|number| {
            let scope = self.clone();
            let one = async move {
                if let Err(why) = start(&scope.0.on, work).await
                    && !token.is_cancelled()
                {
                    scope.faults(name, why);
                }
            };
            Child::Lives(name, over, self.task(number, one))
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

    /// Ends everything in it, the last that began first: what lives long is
    /// told to end, and an effect is waited for. Whatever is left at
    /// `deadline` is cut off, and the names of the effects among it are
    /// answered: nobody knows what came of those.
    pub(crate) fn close(&self, deadline: Instant) -> BoxFuture<'_, Vec<String>> {
        Box::pin(async move {
            let mut dropped = Vec::new();
            loop {
                let last = {
                    let mut children = self.children();
                    let Some((_, last)) = children.all.pop_last() else {
                        children.closed = true;
                        return dropped;
                    };
                    last
                };
                match last {
                    Child::Lives(_, over, going) => {
                        over.cancel();
                        going.ends_by(deadline).await;
                    }
                    Child::Effect(name, going) => {
                        if !going.ends_by(deadline).await {
                            dropped.push(format!("{}.{name}", self.0.name));
                        }
                    }
                    Child::Scope(scope) => dropped.extend(scope.close(deadline).await),
                }
            }
        })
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

impl Tasks for Scope {
    fn effect(&self, name: &'static str, work: BoxFuture<'static, ()>) {
        self.begin(|number| Child::Effect(name, self.task(number, work)));
    }

    fn run(&self, name: &'static str, work: Work) {
        let (over, token) = Token::new();
        self.begin(|number| {
            let scope = self.clone();
            let lives = async move {
                let Inner { on, policy, .. } = &*scope.0;
                if let Err(why) = keeps(on, *policy, name, &work, &token).await {
                    scope.faults(name, why);
                }
            };
            Child::Lives(name, over, self.task(number, lives))
        });
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicUsize, Ordering};

    use prima::Reason;
    use tokio::sync::oneshot;

    use super::*;

    const BROKE: Exit = Exit::Fault(Reason::new("broke"));

    fn root() -> Scope {
        Scope::root(Handle::current())
    }

    fn soon() -> Instant {
        Instant::now() + Duration::from_secs(10)
    }

    /// Work that ends as `ends` says at each of its starts, counted from 1.
    fn counted(ends: impl Fn(usize) -> Exit + Send + Sync + 'static) -> (Work, Arc<AtomicUsize>) {
        let starts = Arc::new(AtomicUsize::new(0));
        let counts = starts.clone();
        let work = move |_: Token| -> BoxFuture<'static, Exit> {
            let exit = ends(counts.fetch_add(1, Ordering::Relaxed) + 1);
            Box::pin(async move { exit })
        };
        (Box::new(work), starts)
    }

    /// Whether nothing past the first scope has faulted within a minute.
    async fn stands(root: &Scope) -> bool {
        let minute = Duration::from_secs(60);
        tokio::time::timeout(minute, root.faulted()).await.is_err()
    }

    #[tokio::test(start_paused = true)]
    async fn what_faults_is_begun_again_as_often_as_its_scope_says() {
        let within = Duration::from_secs(60);
        let policy = Policy::OnFault { max: 3, within };
        // Three times it comes back from, and the fourth is the process's.
        for (faults, falls) in [(3, false), (4, true)] {
            let root = root();
            let scope = root.child("domains", policy);
            let (work, starts) = counted(move |n| if n <= faults { BROKE } else { Exit::Done });
            scope.run("one", work);
            if falls {
                let fault = root.faulted().await;
                assert_eq!(fault.of, "home.domains.one");
                assert_eq!(fault.why, "broke");
            } else {
                assert!(stands(&root).await);
            }
            assert_eq!(starts.load(Ordering::Relaxed), 4);
        }
        // As often, and each long after the last: that goes on for ever.
        let root = root();
        let (scope, starts) = (root.child("domains", policy), Arc::new(AtomicUsize::new(0)));
        let counts = starts.clone();
        scope.run(
            "one",
            Box::new(move |token| {
                let counts = counts.clone();
                Box::pin(async move {
                    counts.fetch_add(1, Ordering::Relaxed);
                    tokio::select! {
                        () = token.cancelled() => Exit::Done,
                        () = sleep(Duration::from_secs(40)) => BROKE,
                    }
                })
            }),
        );
        for _ in 0..9 {
            assert!(stands(&root).await);
        }
        assert!(starts.load(Ordering::Relaxed) > 10);
        assert!(root.close(soon()).await.is_empty());
    }

    #[tokio::test(start_paused = true)]
    async fn some_things_are_begun_again_for_ever_and_some_never() {
        let root = root();
        let (work, starts) = counted(|n| if n <= 50 { BROKE } else { Exit::Done });
        root.child("chat", Policy::Always).run("gateway", work);
        for _ in 0..5 {
            assert!(stands(&root).await);
        }
        assert_eq!(starts.load(Ordering::Relaxed), 51);

        let (work, starts) = counted(|_| BROKE);
        root.child("listeners", Policy::Never).run("one", work);
        assert_eq!(root.faulted().await.of, "home.listeners.one");
        assert_eq!(starts.load(Ordering::Relaxed), 1);

        let root = self::root();
        root.once("roster", |_| Box::pin(async { BROKE }));
        assert_eq!(root.faulted().await.of, "home.roster");
    }

    #[tokio::test(start_paused = true)]
    async fn a_panic_ends_its_own_task_and_is_a_fault_of_what_lives_long() {
        std::panic::set_hook(Box::new(|_| {}));
        let root = root();
        let policy = Policy::OnFault {
            max: 1,
            within: Duration::from_secs(60),
        };
        let scope = root.child("domains", policy);
        scope.effect("effect", Box::pin(async { panic!("between us") }));
        assert!(stands(&root).await);
        scope.run(
            "one",
            Box::new(|_| Box::pin(async { panic!("between us") })),
        );
        let fault = root.faulted().await;
        let _ = std::panic::take_hook();
        assert_eq!(fault.why, "panicked");
        assert!(scope.names().is_empty());
    }

    #[tokio::test(start_paused = true)]
    async fn an_effect_goes_on_when_nobody_waits_for_it_and_is_waited_for_at_the_end() {
        let root = root();
        let (goes_on, waits) = oneshot::channel::<()>();
        let (done, is_done) = oneshot::channel();
        root.effect(
            "send",
            Box::pin(async {
                waits.await.unwrap();
                sleep(Duration::from_secs(3)).await;
                done.send(()).unwrap();
            }),
        );
        assert_eq!(root.names(), ["send"]);
        goes_on.send(()).unwrap();
        assert!(root.close(soon()).await.is_empty());
        assert!(is_done.await.is_ok());

        // One that never ends is cut off, and said by its name.
        let root = self::root();
        let scope = root.child("domains", Policy::Never);
        scope.effect("stuck", Box::pin(std::future::pending()));
        let began = Instant::now();
        assert_eq!(root.close(soon()).await, ["domains.stuck"]);
        assert_eq!(began.elapsed(), Duration::from_secs(10));
        // Nothing is begun in a scope that has closed.
        let (work, starts) = counted(|_| Exit::Done);
        scope.run("late", work);
        scope.effect("late", Box::pin(async { panic!("it is not begun") }));
        sleep(Duration::from_secs(1)).await;
        assert_eq!(starts.load(Ordering::Relaxed), 0);
        assert!(root.names().is_empty());
    }

    #[tokio::test(start_paused = true)]
    async fn what_began_last_ends_first() {
        let (root, order) = (root(), Arc::new(Mutex::new(Vec::new())));
        let lives = |name: &'static str| -> Work {
            let order = order.clone();
            Box::new(move |token| {
                let order = order.clone();
                Box::pin(async move {
                    token.cancelled().await;
                    // Whoever waits for it waits for all of it.
                    sleep(Duration::from_millis(10)).await;
                    order.lock().unwrap().push(name);
                    Exit::Done
                })
            })
        };
        let first = root.child("first", Policy::Never);
        let second = root.child("second", Policy::Never);
        second.run("c", lives("c"));
        first.run("a", lives("a"));
        first.run("b", lives("b"));
        second.run("d", lives("d"));
        root.run("e", lives("e"));
        assert_eq!(root.names().len(), 5);
        assert!(root.close(soon()).await.is_empty());
        assert_eq!(*order.lock().unwrap(), ["e", "d", "c", "b", "a"]);
    }
}
