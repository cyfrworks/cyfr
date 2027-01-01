// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home on its Locus, off it, and on it again.

use std::time::Duration;

use opus::ports::NoLocus;
use prima::locus::stream::Unwelcome;
use tokio::time::{Instant, sleep, timeout};

use super::children::{PARENT, child, family};
use super::*;

/// How `run` ended, if it did.
async fn ended(home: &Home, run: prima::RunId) -> Option<RunEnd> {
    match home.run(run).await.unwrap().state {
        RunState::Ended(end) => Some(end),
        _ => None,
    }
}

/// Ready once `run` ended because its runner is gone.
async fn is_gone(home: &Home, run: prima::RunId) {
    let gone = async {
        loop {
            if let Some(end) = ended(home, run).await {
                return end;
            }
            sleep(Duration::from_millis(1)).await;
        }
    };
    let end = timeout(Duration::from_secs(10), gone).await;
    let end = end.expect("the run ends");
    assert!(matches!(&end, RunEnd::Failed(why) if why.reason.as_str() == "runner_exited"));
}

/// What its Locus has when the home comes back to it goes on, with all that
/// is with the same runner, and what it has no more is over.
#[tokio::test]
async fn a_home_that_comes_back_ends_what_its_locus_has_no_more() {
    let (home, mut worker) = family(vec![]).await;
    let (stays, _, mut one) = attached(&home, &mut worker, PARENT, "api#go").await;
    let (below, _, mut its) = child(&mut one, "ck_1", "r:local.child:1.0.0").await;
    let goes = home.start(HTTP, "api#fetch", json!({})).await;
    let started = worker.started.recv().await.unwrap();
    let mut other = Runner::of(&home.opus, &started, "run_two");
    assert_eq!(other.attach(&started).await, Reply::Ok(value("{}")));

    let has = [one.attempt.attempt.clone()];
    worker.runtime.comes_up("boot_again", &has);
    worker.runtime.hangs_up();
    is_gone(&home, goes).await;
    let rate = r#"{"bucket":"http"}"#;
    for runner in [&mut one, &mut its] {
        let answered = runner.call(Callback::TakeRate, rate).await;
        assert_eq!(answered.ok(), value("true"));
    }

    worker.runtime.comes_up("boot_once_more", &[]);
    worker.runtime.hangs_up();
    is_gone(&home, stays).await;
    assert!(ended(&home, below).await.is_some());
    // What is started now is addressed to the start that is there.
    home.start(HTTP, "api#fetch", json!({})).await;
    let started = worker.started.recv().await.unwrap();
    assert_eq!(started.assignment.boot, "boot_once_more");
}

/// A run that no runner has claimed yet is not ended for that: it is given
/// out, or about to be, and lapses by itself.
#[tokio::test]
async fn a_run_nobody_claimed_yet_is_not_taken_for_gone() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    let run = home.start(HTTP, "api#fetch", json!({})).await;
    let started = worker.started.recv().await.unwrap();
    worker.runtime.hangs_up();
    worker.runtime.has_welcomed(2).await;
    let mut runner = Runner::of(&home.opus, &started, "run_one");
    assert_eq!(runner.attach(&started).await, Reply::Ok(value("{}")));
    assert_eq!(ended(&home, run).await, None);
}

/// A run that is asked for while the home is on no Locus waits for that, whether
/// a dial is under way or the last one came to nothing: it is given out once the
/// Locus is there.
#[tokio::test]
async fn a_run_waits_for_a_locus_that_comes_a_little_later() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    worker.runtime.has_welcomed(1).await;
    worker.runtime.holds_dials();
    worker.runtime.hangs_up();
    worker.runtime.is_dialed().await;
    let mut starts = Box::pin(home.start(HTTP, "api#fetch", json!({})));
    let waits = timeout(Duration::from_millis(50), &mut starts).await;
    assert!(waits.is_err() && worker.started.try_recv().is_err());
    worker.runtime.lets_dials_go();
    let run = starts.await;
    worker.started.recv().await.unwrap();
    assert_eq!(ended(&home, run).await, None);

    is_down(&worker).await;
    let mut starts = Box::pin(home.start(HTTP, "api#fetch", json!({})));
    let waits = timeout(Duration::from_millis(500), &mut starts).await;
    assert!(waits.is_err() && worker.started.try_recv().is_err());
    worker.runtime.comes_up("boot_again", &[]);
    let run = starts.await;
    let started = worker.started.recv().await.unwrap();
    assert_eq!(started.assignment.boot, "boot_again");
    assert_eq!(ended(&home, run).await, None);
}

/// A run that is stopped while it waits for the Locus has nobody wait any
/// longer, and is given out to none that comes after.
#[tokio::test]
async fn a_stop_ends_the_wait_of_a_run_for_its_locus() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    worker.runtime.has_welcomed(1).await;
    is_down(&worker).await;
    let mut begun = home.sanctum.store().signal(opus::RUN_STARTED);
    let mut starts = Box::pin(home.start_keyed(Some("k1"), HTTP, "api#fetch", json!({})));
    tokio::select! {
        biased;
        _ = &mut starts => panic!("it did not wait"),
        begun = begun.changed() => begun.unwrap(),
    }
    let stopped = Instant::now();
    let (opus, athanor, me) = (home.opus.clone(), home.athanor, home.me);
    let ends = home.sanctum.store().write(arca::Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor);
        opus.runs().end_by_key(&tx.athanor(&grant), me, "k1")
    });
    let (ends, run) = tokio::join!(ends, &mut starts);
    ends.unwrap();
    assert!(stopped.elapsed() < Duration::from_secs(5), "{stopped:?}");
    let end = ended(&home, run.unwrap()).await;
    assert_eq!(end, Some(RunEnd::Stopped));
    worker.runtime.comes_up("boot_again", &[]);
    worker.runtime.has_welcomed(2).await;
    assert!(worker.started.try_recv().is_err());
}

/// Ready once the Locus is gone and a dial came to nothing.
async fn is_down(worker: &Worker) {
    worker.runtime.goes_down();
    let told = async {
        while !worker.runtime.came_to().iter().any(Result::is_err) {
            sleep(Duration::from_millis(1)).await;
        }
    };
    timeout(Duration::from_secs(10), told).await.unwrap();
}

/// A run waits no longer than ten seconds for a Locus that does not come, and is
/// over then.
#[tokio::test(start_paused = true)]
async fn a_run_waits_for_no_locus_that_stays_away() {
    let (home, worker) = home(vec![], FakeCustody::default()).await;
    is_down(&worker).await;
    let began = Instant::now();
    let run = home.start(HTTP, "api#fetch", json!({})).await;
    let took = began.elapsed();
    // Time that nobody waits in passes at once, whoever else it is for.
    let (ten, minute) = (Duration::from_secs(10), Duration::from_secs(60));
    assert!((ten..minute).contains(&took), "{took:?}");
    let end = ended(&home, run).await.expect("it is over");
    assert!(matches!(&end, RunEnd::Failed(why) if why.reason.as_str() == "locus_unavailable"));
}

/// The home dials for as long as it is open, less often the longer nobody
/// takes it, and says each time what came of it.
#[tokio::test(start_paused = true)]
async fn a_home_its_locus_does_not_take_asks_again_and_not_without_end_at_once() {
    let (_home, worker) = home(vec![], FakeCustody::default()).await;
    worker.runtime.has_welcomed(1).await;
    assert_eq!(worker.runtime.came_to(), [Ok(())]);
    worker.runtime.refuses(Unwelcome::UnknownHome);
    sleep(Duration::from_secs(60)).await;
    let told = worker.runtime.came_to();
    assert!((12..60).contains(&told.len()), "{}", told.len());
    let refused = Err(NoLocus::Refused(Unwelcome::UnknownHome));
    assert!(told.iter().all(|it| *it == refused), "{told:?}");
    // It is taken at last, and no later than the longest wait is.
    worker.runtime.comes_up(BOOT, &[]);
    let taken = timeout(Duration::from_secs(6), worker.runtime.has_welcomed(2));
    taken.await.expect("it asks again");
}

/// A Locus ends what it runs for a home that it hears nothing of, and the
/// home knows by when: nobody waits for the end of an attempt's own lease.
#[tokio::test(start_paused = true)]
async fn what_runs_on_a_locus_that_stays_away_is_over_in_time() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    let (run, _, _) = attached(&home, &mut worker, HTTP, "api#fetch").await;
    worker.runtime.goes_down();
    sleep(Duration::from_secs(14)).await;
    assert_eq!(ended(&home, run).await, None);
    sleep(Duration::from_secs(8)).await;
    is_gone(&home, run).await;
}
