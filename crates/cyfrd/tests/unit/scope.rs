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
