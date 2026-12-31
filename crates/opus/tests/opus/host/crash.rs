// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a run comes to when the home's process ends at any of its writes: as
//! it is asked for, given out, waits at a card, sends a request with its
//! person's credential, and returns.
//!
//! The home is opened again after it. The run is over by then, however it
//! ended, whatever may have left the home says so, and it is asked for no
//! second time.

use std::path::Path;
use std::sync::Mutex;

use arca::Delivery;
use arca::testkit::{Point, read_by_hand};
use prima::RunId;
use prima::dest::Destination;
use prima::placement::Placement;
use prima::teller::CredentialKind;
use sanctum::VaultEntry;
use sanctum::testing::{store, work_ended};

use super::*;
use crate::ending::{Case, ended_everywhere, ends_there, runtime, said, says, started_for};
use crate::support::Folder;

/// The process, by its name among the tests.
const RUNS: &str = "host::crash::the_process_that_runs";
const FUNCTION: &str = "model:chat/chat@1.0.0#models";
/// The key it is asked for under, by the process and by whoever asks again.
const KEY: &str = "once";

fn hosts() -> Hosts {
    Hosts::default().at("api.openai.com", public())
}

/// A home whose person keeps a credential for the model they ask, let go of
/// so that another process can have it.
async fn made(folder: &Path) {
    let (home, _) =
        Home::within(folder, &Runtime::nowhere(), hosts(), FakeCustody::default()).await;
    let key = VaultEntry {
        entry: prima::EntryId::mint(1, [1; 10]),
        revision: 1,
        name: "OpenAI".to_owned(),
        destination: Destination {
            hosts: vec![HostPattern::parse("api.openai.com").unwrap()],
            scheme: Scheme::Https,
            port: 443,
            methods: vec![Method::Get, Method::Post],
            paths: Vec::new(),
        },
        placement: Some(Placement::declared("authorization: Bearer {}")),
        disclosable: false,
        live: true,
        entered: 1,
        expires_at: None,
    };
    store(&home.sanctum, home.me, CredentialKind::ApiKey, key).await;
    home.closes().await;
}

/// The other process. It says how far it came as soon as it is so.
#[tokio::test]
async fn the_process_that_runs() {
    let Some(folder) = started_for() else {
        return;
    };
    let mut worker = Worker::serve();
    let custody = FakeCustody::default().answers_with(Ok(head()), vec![b"{}".to_vec()]);
    let (home, browser) = Home::within(&folder, &worker.runtime, hosts(), custody).await;
    home.opus.start();
    let (ends, hears) = home.tasks.take("opus.card").unwrap();
    let hears = tokio::spawn(hears);
    ends_there();
    let run = home.start_as(&browser, Some(KEY), OPENAI, FUNCTION, json!({}));
    let run = run.await.unwrap();
    says(&folder, "started");
    let started = worker.started.recv().await.unwrap();
    let mut runner = Runner::of(&home.opus, &started, "run_one");
    assert_eq!(runner.attach(&started).await, Reply::Ok(value("{}")));
    let request = models(1, CALL_ONE, "");
    let asked = runner.call(Callback::AttachedFetch, &request);
    assert_eq!(asked.await.refused().0, "asked");
    let RunState::Parked(card) = home.run(run).await.unwrap().state else {
        panic!("it waits at a card")
    };
    answers(&home, &browser, (card, 0), "allow_once").await;
    let wait = r#"{"ask_no":1,"max_wait_ms":20000}"#;
    let waited = runner.call(Callback::QuestionWait, wait).await.ok();
    assert_eq!(waited, value(r#"{"answer":"allowed"}"#));
    // Whether the wait or what hears of the answer came first is a write more
    // or less. That is over with, and the run alone writes from here on.
    ends.cancel();
    hears.await.unwrap();
    ends_there();
    let left = async {
        while home.custody.asked().is_empty() {
            tokio::task::yield_now().await;
        }
        says(&folder, "sent");
        std::future::pending::<()>().await;
    };
    let request = models(1, CALL_TWO, "");
    let answered = tokio::select! {
        answered = runner.call(Callback::AttachedFetch, &request) => answered,
        () = left => unreachable!("it waits for the answer"),
    };
    let Reply::Frames(_) = answered else {
        panic!("{:?}", answered.refused())
    };
    let returned = completed(&runner, 200);
    runner.call(Callback::Complete, &returned).await.ok();
    says(&folder, "returned");
}

/// How far a run had come, as the rows of its home say.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Came {
    /// Nobody asked for it.
    Nowhere,
    Begun,
    /// A request of its may have left the home, and nothing is known of it.
    Sent,
    /// What came of that is known.
    Heard,
    Returned,
}

fn came_to(folder: &Path) -> (Came, Option<RunId>) {
    let runs = read_by_hand(folder, "SELECT run_id, coalesce(ended, '') FROM opus_runs");
    let [row] = runs.as_slice() else {
        assert!(runs.is_empty(), "it was asked for once");
        return (Came::Nowhere, None);
    };
    let posts = read_by_hand(folder, "SELECT state FROM opus_uncertain");
    let came = match posts.first().map(|post| post[0].1.as_str()) {
        _ if row[1].1 == "completed" => Came::Returned,
        None => Came::Begun,
        Some("sent") => Came::Sent,
        Some(known) => {
            assert_eq!(known, "known");
            Came::Heard
        }
    };
    (came, Some(RunId::parse(&row[0].1).unwrap()))
}

/// Goes on with the home as the process left it, and holds it to what it
/// said.
async fn goes_on(folder: &Path, how: &str) -> Came {
    let told = said(folder);
    let (came, run) = came_to(folder);
    let mut worker = Worker::serve();
    let custody = FakeCustody::default();
    let (home, browser) = Home::within(folder, &worker.runtime, hosts(), custody).await;
    home.opus.settle().await.unwrap();
    if let Some(run) = run {
        let view = home.run(run).await.unwrap();
        let RunState::Ended(end) = view.state else {
            panic!("{how}: it is {:?}", view.state)
        };
        let returned = matches!(end, RunEnd::Completed(_));
        assert_eq!(returned, came == Came::Returned, "{how}: {end:?}");
        // What left the home is on the run, and nobody sends it again.
        let unsure: Vec<_> = view.uncertain_posts.into_iter().map(|it| it.key).collect();
        let expected = if came == Came::Sent {
            vec![CALL_TWO.to_owned()]
        } else {
            vec![]
        };
        assert_eq!(unsure, expected, "{how}");
        assert!(told != "sent" || came >= Came::Sent, "{how}: {came:?}");
        if came != Came::Returned {
            // Whatever still runs of it is ended.
            home.opus.start();
            let (_cancel, upkeep) = home.tasks.take("opus.upkeep").unwrap();
            let killed = tokio::select! {
                _ = upkeep => None,
                killed = worker.killed.recv() => killed,
                () = tokio::time::sleep(std::time::Duration::from_secs(20)) => None,
            };
            let killed = killed.unwrap_or_default();
            assert!(killed.ends_with(&run.to_string()), "{how}: {killed}");
        }
    } else {
        assert_eq!(told, "", "{how}: it was answered and is not there");
    }
    // Asked for again under its key it is the one there was, or one that is
    // given out now. Where the call was taken up and never answered, nobody
    // can say what came of it: that is what is said, and nothing runs.
    let again = home.start_as(&browser, Some(KEY), OPENAI, FUNCTION, json!({}));
    let started = match again.await {
        Ok(again) => {
            assert!(run.is_none_or(|run| run == again), "{how}");
            run.is_none().then_some(again)
        }
        Err(why) => {
            assert_eq!((why.class(), &*told), (Class::Uncertain, ""), "{how}");
            None
        }
    };
    let given_out = worker.started.try_recv().is_ok();
    assert_eq!(given_out, started.is_some(), "{how}");
    if let Some(started) = started {
        home.stop(started).await;
    }
    assert!(home.custody.asked().is_empty(), "{how}");
    // Sanctum hears of each end, and ends the cards nobody waits at.
    while work_ended(&home.sanctum).await.unwrap() != Delivery::Idle {}
    home.closes().await;
    for (none, what) in [
        ("SELECT 1 FROM opus_runs LIMIT 1 OFFSET 1", "another run"),
        ("SELECT 1 FROM opus_live WHERE ended IS NULL", "an attempt"),
        ("SELECT 1 FROM opus_holds WHERE held <> 0", "a hold"),
        (
            "SELECT 1 FROM sanctum_cards WHERE state = 'open'",
            "a card nobody waits at",
        ),
    ] {
        assert!(read_by_hand(folder, none).is_empty(), "{how}: {what}");
    }
    came
}

/// The run is asked for, sends and returns in a process that ends right after
/// each of its writes, the first time it comes to it and every later one.
#[test]
fn a_run_is_over_and_known_from_wherever_its_process_ended() {
    let home = Case(Folder::new());
    runtime().block_on(made(&home.0));
    let came = Mutex::new(Vec::<(Came, Point)>::new());
    ended_everywhere(&home.0, RUNS, "", |ended| {
        let how_far = runtime().block_on(goes_on(&ended.case.0, &ended.how()));
        match ended.at {
            Some(at) => came.lock().unwrap().push((how_far, at.point)),
            None => assert_eq!(how_far, Came::Returned),
        }
    });
    let came = came.into_inner().unwrap();
    for at in [
        Came::Nowhere,
        Came::Begun,
        Came::Sent,
        Came::Heard,
        Came::Returned,
    ] {
        let at = (at, Point::Write);
        assert!(came.contains(&at), "{at:?} is not among {came:?}");
    }
}
