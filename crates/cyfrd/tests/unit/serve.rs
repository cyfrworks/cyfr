// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What ends a home that is open, and with which code.

use prima::task::Tasks as _;

use super::*;
use crate::scope::Policy;

#[tokio::test(start_paused = true)]
async fn a_panic_past_every_scope_ends_the_process_as_a_fault() {
    std::panic::set_hook(Box::new(|_| {}));
    let root = Scope::root(Handle::current());
    let policy = Policy::OnFault {
        max: 3,
        within: Duration::from_secs(60),
    };
    let scope = root.child("domains", policy);
    scope.run(
        "one",
        Box::new(|_| Box::pin(async { panic!("between us") })),
    );
    let stop = falls(&root).await;
    let _ = std::panic::take_hook();
    // It says which it was, and not what the panic said.
    assert_eq!(stop.to_string(), "home.domains.one faulted: panicked");
    assert_eq!(stop.code(), 70);
}

/// The clock that watches is a test's, and stands still while anything is
/// done here. The home's own thread is held by somebody who does not let go.
#[tokio::test(start_paused = true)]
async fn a_home_that_does_nothing_for_as_long_as_its_lease_is_believed_ends() {
    let work = Builder::new_multi_thread()
        .worker_threads(1)
        .build()
        .unwrap();
    let (lets_go, held) = std::sync::mpsc::channel::<()>();
    let (holds, is_held) = std::sync::mpsc::channel();
    work.spawn(async move {
        holds.send(()).unwrap();
        let _ = held.recv();
    });
    is_held.recv().unwrap();
    let root = Scope::root(work.handle().clone());
    let began = Instant::now();
    let stop = stalls(work.handle(), &root).await;
    assert_eq!(stop.code(), 70);
    assert_eq!(began.elapsed(), LOOK_EVERY + STALLED);
    drop(lets_go);
    work.shutdown_background();
}

#[test]
fn the_lease_is_renewed_as_often_as_it_is_said_to_be() {
    // Arca holds a home for 15 s, and believes it does for one less.
    let believed = Duration::from_secs(14);
    assert_eq!(RENEW_EVERY, Duration::from_secs(5));
    assert!(RENEW_EVERY * 2 < believed);
    assert_eq!(STALLED, believed);
}
