// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a scope begins again, what it waits for, and in which order it ends.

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

/// What was told to end, and what ended, in order.
type Order = Arc<Mutex<Vec<String>>>;

/// Work that ends as long after it is told to as `takes` says.
fn ends_after(name: &'static str, takes: u64, order: &Order) -> Work {
    let order = order.clone();
    Box::new(move |token| {
        let order = order.clone();
        let says = move |what: &str| order.lock().unwrap().push(format!("{what} {name}"));
        Box::pin(async move {
            token.cancelled().await;
            says("told");
            // Whoever waits for it waits for all of it.
            sleep(Duration::from_millis(takes)).await;
            says("over");
            Exit::Done
        })
    })
}

/// A scope is closed before the next is told anything, and all that lives in
/// one is told at once, the last that began first.
#[tokio::test(start_paused = true)]
async fn what_began_last_ends_first() {
    let (root, order) = (root(), Order::default());
    let lives = |name, takes| ends_after(name, takes, &order);
    let first = root.child("first", Policy::Never);
    let second = root.child("second", Policy::Never);
    second.run("c", lives("c", 20));
    first.run("a", lives("a", 20));
    first.run("b", lives("b", 10));
    second.run("d", lives("d", 10));
    root.run("e", lives("e", 10));
    assert_eq!(root.names().len(), 5);
    assert!(root.close(soon()).await.is_empty());
    let told = [
        "told e", "over e", "told d", "told c", "over d", "over c", "told b", "told a", "over b",
        "over a",
    ];
    assert_eq!(*order.lock().unwrap(), told);
}

/// What starts something by itself is told to end before what it started is
/// waited for, and starts nothing in that time.
#[tokio::test(start_paused = true)]
async fn what_a_scope_that_closes_waits_for_does_not_grow_by_what_lives_in_it() {
    let root = root();
    let scope = root.child("domains", Policy::Never);
    let (starts, begun) = (scope.clone(), Arc::new(AtomicUsize::new(0)));
    let counts = begun.clone();
    scope.run(
        "triggers",
        Box::new(move |token| {
            let (starts, counts) = (starts.clone(), counts.clone());
            Box::pin(async move {
                while !token.is_cancelled() {
                    counts.fetch_add(1, Ordering::Relaxed);
                    let work = sleep(Duration::from_secs(3));
                    starts.effect("fired", Box::pin(work));
                    tokio::select! {
                        () = token.cancelled() => {}
                        () = sleep(Duration::from_secs(1)) => {}
                    }
                }
                Exit::Done
            })
        }),
    );
    sleep(Duration::from_millis(2_500)).await;
    assert_eq!(begun.load(Ordering::Relaxed), 3);
    let began = Instant::now();
    assert!(root.close(soon()).await.is_empty());
    assert_eq!(begun.load(Ordering::Relaxed), 3);
    assert_eq!(began.elapsed(), Duration::from_millis(2_500));
}

/// An effect may need another to be through with what it does. One that goes
/// on so past its time begins no more, and none is left.
#[tokio::test(start_paused = true)]
async fn an_effect_begins_another_while_its_scope_has_time_and_none_after() {
    fn again(scope: Scope, begun: Arc<AtomicUsize>) -> BoxFuture<'static, ()> {
        begun.fetch_add(1, Ordering::Relaxed);
        Box::pin(async move {
            sleep(Duration::from_secs(4)).await;
            scope.effect("again", again(scope.clone(), begun));
        })
    }
    let (root, begun) = (root(), Arc::new(AtomicUsize::new(0)));
    let scope = root.child("domains", Policy::Never);
    scope.effect("again", again(scope.clone(), begun.clone()));
    let deadline = soon();
    assert_eq!(root.close(deadline).await, ["domains.again"]);
    assert_eq!(Instant::now(), deadline);
    assert_eq!(begun.load(Ordering::Relaxed), 3);
    sleep(Duration::from_secs(60)).await;
    assert_eq!(begun.load(Ordering::Relaxed), 3);
    assert!(root.names().is_empty());
    // What is made in it by then is as closed as it is.
    let late = scope.child("late", Policy::Never);
    late.effect("one", Box::pin(async { panic!("it is not begun") }));
    sleep(Duration::from_secs(1)).await;
    assert!(late.names().is_empty());
}

/// Begins another effect as its own is cut off, which is as it is dropped.
struct Again(Scope, Arc<AtomicUsize>);

impl Again {
    fn begin(scope: &Scope, begun: &Arc<AtomicUsize>) {
        let (of, counts) = (scope.clone(), begun.clone());
        let work = async move {
            let nth = counts.fetch_add(1, Ordering::Relaxed);
            // Not for ever, so that a test of what stops it ends.
            let _again = (nth < 50).then(|| Self(of, counts));
            std::future::pending().await
        };
        scope.effect("again", Box::pin(work));
    }
}

impl Drop for Again {
    fn drop(&mut self) {
        Self::begin(&self.0, &self.1);
    }
}

/// Once its time is up nothing is begun, by what is cut off either.
#[tokio::test(start_paused = true)]
async fn what_is_cut_off_begins_nothing_in_a_scope_whose_time_is_up() {
    let (root, begun) = (root(), Arc::new(AtomicUsize::new(0)));
    Again::begin(&root.child("domains", Policy::Never), &begun);
    let dropped = root.close(soon()).await;
    // The first was cut off as the time came, and the second right after.
    assert_eq!(dropped, ["domains.again"; 2]);
    assert_eq!(begun.load(Ordering::Relaxed), 2);
}

/// A call that is answered as the home closes begins no turn.
#[tokio::test(start_paused = true)]
async fn what_would_live_long_is_not_begun_in_a_scope_that_closes() {
    let root = root();
    let scope = root.child("domains", Policy::Never);
    let ((work, starts), begins) = (counted(|_| Exit::Done), scope.clone());
    let call = async move {
        sleep(Duration::from_secs(1)).await;
        begins.run("turn", work);
        begins.effect("told", Box::pin(sleep(Duration::from_secs(1))));
    };
    scope.effect("call", Box::pin(call));
    let began = Instant::now();
    assert!(root.close(soon()).await.is_empty());
    assert_eq!(starts.load(Ordering::Relaxed), 0);
    // What it needs to be through is.
    assert_eq!(began.elapsed(), Duration::from_secs(2));
}

/// Whoever closes a scope may be cut off, and closes it again: nothing that
/// was being waited for is lost sight of.
#[tokio::test(start_paused = true)]
async fn a_scope_whose_close_was_cut_off_is_closed_by_the_next() {
    let root = root();
    let scope = root.child("connections", Policy::Never);
    scope.effect("slow", Box::pin(sleep(Duration::from_secs(5))));
    scope.effect("stuck", Box::pin(std::future::pending()));
    let cut = tokio::time::timeout(Duration::from_secs(1), scope.close(soon()));
    assert!(cut.await.is_err());
    assert_eq!(root.names(), ["connections.slow", "connections.stuck"]);
    let dropped = scope.close(Instant::now() + Duration::from_secs(1)).await;
    assert_eq!(dropped, ["connections.stuck", "connections.slow"]);
    assert!(root.names().is_empty());
    assert!(root.close(soon()).await.is_empty());
}

#[tokio::test(start_paused = true)]
async fn what_was_there_from_the_beginning_is_no_work_and_all_else_is() {
    let root = root();
    let policy = Policy::OnFault {
        max: 3,
        within: Duration::from_secs(60),
    };
    let scope = root.child("domains", policy);
    let order = Order::default();
    scope.run("upkeep", ends_after("upkeep", 0, &order));
    // One that is not through yet, though it was begun before.
    scope.effect("recovers", Box::pin(sleep(Duration::from_secs(1))));
    let begun = scope.begun();
    assert!(scope.is_at_work(begun));
    sleep(Duration::from_secs(2)).await;
    assert!(!scope.is_at_work(begun));
    // A turn lives as long as it has to, and is begun again where it faults.
    let (work, _) = counted(|n| if n < 3 { BROKE } else { Exit::Done });
    scope.run("turn", work);
    assert!(scope.is_at_work(begun));
    sleep(Duration::from_secs(5)).await;
    assert!(!scope.is_at_work(begun));
    scope.effect("call", Box::pin(sleep(Duration::from_secs(1))));
    assert!(scope.is_at_work(begun) && root.is_at_work(0));
}

/// Has `scope` compute until it is told to go on, and answers once it does.
async fn computes(scope: &Scope, name: &'static str) -> std::sync::mpsc::Sender<()> {
    let ((begun, has_begun), (go_on, goes_on)) = (oneshot::channel(), std::sync::mpsc::channel());
    let computes = move || {
        begun.send(()).unwrap();
        goes_on.recv().unwrap();
    };
    scope.computes(name, Box::new(computes));
    has_begun.await.unwrap();
    go_on
}

/// What takes a processor for long is on a thread of its own: the one there is
/// here goes on with everything else, and the scope still waits for it.
#[tokio::test]
async fn what_computes_holds_up_nobody_and_is_waited_for_at_the_end() {
    let scope = root();
    let go_on = computes(&scope, "sums").await;
    assert_eq!(scope.names(), ["sums"]);
    assert!(scope.is_at_work(0));
    let mut closes = scope.close(soon());
    let early = tokio::time::timeout(Duration::from_millis(20), &mut closes);
    assert!(early.await.is_err(), "it was not waited for");
    go_on.send(()).unwrap();
    assert_eq!(closes.await, Vec::<String>::new());

    // One that takes too long is said to be left, and none begins after it.
    let scope = root();
    let go_on = computes(&scope, "stuck").await;
    let left = scope
        .close(Instant::now() + Duration::from_millis(20))
        .await;
    assert_eq!(left, ["home.stuck"]);
    scope.computes("late", Box::new(|| unreachable!("the scope has closed")));
    assert_eq!(scope.names(), Vec::<String>::new());
    go_on.send(()).unwrap();
}
