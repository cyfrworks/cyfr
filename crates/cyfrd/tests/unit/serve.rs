// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What ends a home that is open, and with which code.

use arca::LeaseLost;
use prima::task::Tasks as _;
use tokio::time::timeout;

use super::*;
use crate::scope::Policy;

/// Longer than anything here is to take, most of it by a clock that is moved.
const LONG: Duration = Duration::from_secs(60);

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
    let stop = timeout(LONG, falls(&root)).await.unwrap();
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
    is_held.recv_timeout(LONG).unwrap();
    let root = Scope::root(work.handle().clone());
    let began = Instant::now();
    let stop = timeout(LONG, stalls(work.handle(), &root)).await.unwrap();
    assert_eq!(stop.code(), 70);
    assert_eq!(began.elapsed(), LOOK_EVERY + STALLED);
    drop(lets_go);
    work.shutdown_background();
}

/// A pipe that somebody hears, and what was said over it so far.
struct Heard(std::io::PipeReader);

impl Heard {
    fn new() -> (Status, Self) {
        use std::os::fd::AsRawFd as _;
        let (read, write) = std::io::pipe().unwrap();
        rustix::io::ioctl_fionbio(&read, true).unwrap();
        let number = write.as_raw_fd().unsigned_abs();
        (Status::open(Some(number)).ok().unwrap(), Self(read))
    }

    fn lines(&mut self) -> Vec<String> {
        use std::io::Read as _;
        let mut said = [0; 4096];
        let read = self.0.read(&mut said).unwrap_or(0);
        let said = String::from_utf8(said[..read].to_vec()).unwrap();
        said.lines().map(str::to_owned).collect()
    }
}

const IDLE: &str = r#"{"t":"idle"}"#;
const BUSY: &str = r#"{"t":"busy"}"#;

#[tokio::test(start_paused = true)]
async fn a_home_says_that_it_rests_once_it_has_and_that_it_works_at_once() {
    let (home, root) = crate::wiring::tests::opened();
    home.settle().await.unwrap();
    home.start(None);
    let (status, mut heard) = Heard::new();
    let (home, open) = (&home, home.open());
    let test = async move {
        let quiet = QUIET_FOR + 2 * LOOK_EVERY;
        let mut waited = Duration::ZERO;
        while heard.lines() != [IDLE] {
            sleep(LOOK_EVERY).await;
            waited += LOOK_EVERY;
            assert!(waited < LONG, "it does not rest");
        }
        assert!(waited > QUIET_FOR);
        // Once, however long it rests.
        sleep(LONG).await;
        assert_eq!(heard.lines(), Vec::<String>::new());

        // Somebody came, and is heard of without a wait.
        let work = |lasts| Box::pin(sleep(lasts));
        let somebody = home.connects();
        sleep(Duration::from_millis(1)).await;
        assert_eq!(heard.lines(), [BUSY]);
        // For less than whoever says nothing is waited for.
        sleep(LONG / 2).await;
        drop(somebody);
        assert_eq!(heard.lines(), Vec::<String>::new());
        sleep(quiet).await;
        assert_eq!(heard.lines(), [IDLE]);

        // Somebody who is gone before anyone looked was here all the same.
        drop(home.connects());
        assert_eq!(*open.borrow(), 0);
        sleep(quiet).await;
        assert_eq!(heard.lines(), [BUSY, IDLE]);

        // Short pieces of work, one soon after another, are one time at work.
        for _ in 0..20 {
            home.begins(work(Duration::from_millis(1_100)));
            sleep(Duration::from_millis(1_900)).await;
        }
        assert_eq!(heard.lines(), [BUSY]);
        sleep(quiet).await;
        assert_eq!(heard.lines(), [IDLE]);
    };
    tokio::select! {
        never = watches(home, &status) => match never {},
        () = test => {}
    }
    root.close(Instant::now() + LONG).await;
}

/// A home that nobody hears does not look whether it rests.
#[tokio::test(start_paused = true)]
async fn a_home_that_nobody_supervises_says_nothing_of_its_rest() {
    let (home, _root) = crate::wiring::tests::opened();
    let status = Status::open(None).ok().unwrap();
    let mut watched = std::pin::pin!(watches(&home, &status));
    assert!(timeout(LONG, &mut watched).await.is_err());
}

/// Whether a lease that `renews` renews is kept for two minutes of the home's
/// time, on a machine whose clock, which Arca goes by, is `tenths` tenths as
/// fast.
async fn is_kept(tenths: u64) -> bool {
    const STEP: Duration = Duration::from_millis(100);
    let clock = arca::testkit::clock();
    let mut lease = arca::testkit::opening(&clock).lease;
    let passes = async {
        for _ in 0..1_200 {
            tokio::time::sleep(STEP).await;
            clock.pass_ms(u64::try_from(STEP.as_millis()).unwrap() * tenths / 10);
        }
    };
    tokio::select! {
        lost = renews(&mut lease) => {
            assert_eq!(lost.code(), 70);
            false
        }
        () = passes => true,
    }
}

/// Every 5 s, of the 14 that Arca believes a lease: a clock that takes them
/// for 12.5 keeps it, and one that takes them for 15 does not. One that is
/// renewed every 6 s is lost at the first, and one that is every 4 kept at
/// the second.
#[tokio::test(start_paused = true)]
async fn a_lease_is_renewed_as_often_as_it_has_to_be_and_no_oftener() {
    assert!(is_kept(10).await);
    assert!(is_kept(25).await);
    assert!(!is_kept(30).await);
}

/// How long a home may do nothing is as long as Arca believes its lease.
#[tokio::test]
async fn a_home_that_stalled_is_ended_when_its_lease_is_believed_no_more() {
    let clock = arca::testkit::clock();
    let mut lease = arca::testkit::opening(&clock).lease;
    let stalled = u64::try_from(STALLED.as_millis()).unwrap();
    clock.pass_ms(stalled - 1);
    assert_eq!(lease.renew().await, Ok(()));
    clock.pass_ms(stalled);
    assert_eq!(
        lease.renew().await,
        Err(LeaseLost::StoodStill { held: STALLED })
    );
}
