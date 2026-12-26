// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What one person's runs may have at the teller at once.

use std::sync::Arc;

use opus::testkit::with_places;
use sanctum::testing::{people, person};

use super::attached_fetch::{SENDER, holds_sender, request};
use super::children::guest;
use super::*;

/// A run of `who`'s, attached by the runner `name`.
async fn runs(
    home: &Home,
    worker: &mut Worker,
    who: prima::PersonId,
    name: &str,
) -> (prima::RunId, Started) {
    let who = person(who);
    let run = home.start_as(&who, None, SENDER, "api#go", json!({}));
    let run = run.await.unwrap();
    let started = worker.started.recv().await.unwrap();
    let mut runner = Runner::of(&home.opus, &started, name);
    assert_eq!(runner.attach(&started).await, Reply::Ok(value("{}")));
    (run, started)
}

/// One person asks for more than the home has places for, and none of it comes
/// to an end: half is never answered, and half breaks off behind
/// its head. Another's request leaves the home all the same, and what found
/// no place is refused before it could.
#[tokio::test]
async fn one_person_does_not_have_the_teller_to_themselves() {
    const PLACES: usize = 6;
    const ASKED: usize = 4 * PLACES;
    let stalls = |custody: FakeCustody, n| {
        let begun = (n % 2 == 0).then(|| (head(), vec![b"some".to_vec()]));
        custody.stalls(begun).0
    };
    let custody = (0..PLACES).fold(FakeCustody::default(), stalls);
    let custody = custody.answers(Ok(head()));
    let lines = vec![LineAnswer::Allow; ASKED + 1];
    let (mut home, mut worker) = home(lines, custody).await;
    home.opus = Arc::new(with_places(&home.opus, PLACES, 2 * PLACES));
    let [me, other, _] = people().seated;
    for who in [other, me] {
        home.athanor = sanctum::testing::athanor_of(who);
        holds_sender(&home).await;
    }
    let mine = [
        runs(&home, &mut worker, me, "run_one").await,
        runs(&home, &mut worker, me, "run_two").await,
    ];
    let (_, theirs) = runs(&home, &mut worker, other, "run_other").await;
    let mut theirs = Runner::of(&home.opus, &theirs, "run_other");
    // From here on nothing waits on a socket, and the clock is the test's.
    tokio::time::pause();
    let began = tokio::time::Instant::now();
    let calls = (0..ASKED).map(|n| {
        let mut runner = Runner::of(&home.opus, &mine[n % 2].1, ["run_one", "run_two"][n % 2]);
        let request = request(n as u8 / 2 + 1, "said", "", &[]);
        tokio::spawn(async move {
            let answered = runner.call(Callback::AttachedFetch, &request).await;
            (answered, tokio::time::Instant::now())
        })
    });
    let calls: Vec<_> = calls.collect();
    while home.custody.asked().len() < PLACES {
        tokio::task::yield_now().await;
    }
    let request = request(1, "said", "", &[]);
    let sent = theirs.call(Callback::AttachedFetch, &request).await;
    assert!(matches!(sent, Reply::Frames(_)), "{sent:?}");
    assert_eq!(began.elapsed().as_secs(), 0);

    let (mut busy, mut lost, mut broken) = (0, 0, 0);
    for call in calls {
        let (answered, at) = call.await.unwrap();
        match at.duration_since(began).as_secs() {
            // It waited as long as it may, and was told so in its time.
            20 => {
                assert_eq!(guest(answered), "rate_limited");
                busy += 1;
            }
            // It was sent, and its answer is waited for as long as it may
            // take. Of one that had none nobody knows what came.
            _ => match answered {
                Reply::Frames(frames) => {
                    let end = frames.last().unwrap();
                    assert!(matches!(end, Frame::Error { kind, .. } if kind == "timeout"));
                    broken += 1;
                }
                answered => {
                    assert_eq!(answered.refused().0, "lost");
                    lost += 1;
                }
            },
        }
    }
    let half = PLACES / 2;
    assert_eq!((busy, lost, broken), (ASKED - PLACES, half, half));
    assert_eq!(home.custody.asked().len(), PLACES + 1);
    // What was refused is in no doubt.
    let mut unsure = 0;
    for (run, _) in &mine {
        unsure += home.run(*run).await.unwrap().uncertain_posts.len();
    }
    assert_eq!(unsure, half);
}
