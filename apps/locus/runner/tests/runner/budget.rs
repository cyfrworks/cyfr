// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The run's host budget (`cyfr_runner::budget`): its permits, its
//! rooms and its waiting line, and the figures it derives.

use std::time::Duration;

use cyfr_runner::budget::{self, Budget, Refused};

#[test]
fn the_figures_derive_from_the_relays_bounds() {
    // One crossing: a body at its bound and a head at twice its fuel.
    assert_eq!(budget::BODY_BYTES, 5 * 1024 * 1024);
    assert_eq!(budget::HEAD_BYTES, 128 * (48 + 256 + 8192) + 8192 + 256);
    assert_eq!(budget::FUEL_BYTES, budget::BODY_BYTES + budget::HEAD_BYTES);
    assert_eq!(
        budget::CROSSING_BYTES,
        budget::BODY_BYTES + 2 * budget::HEAD_BYTES
    );
    assert_eq!(budget::HOST_BUDGET_BYTES, 24 * 1024 * 1024);
    // One opening in progress: the opened text of an answer at the
    // largest ceiling, inside the budget, beside one crossing.
    assert_eq!(budget::OPENING_BYTES, 3 * 1024 * 1024 + 768 * 1024);
    assert_eq!(
        budget::RESERVE_BYTES + budget::CROSSING_BYTES + budget::OPENING_BYTES,
        budget::HOST_BUDGET_BYTES
    );
    assert_eq!(budget::RESERVE_BYTES, 13_798_912);
    // At most 16 posts in flight per run, 4 of them fetches.
    assert_eq!((budget::POSTS, budget::FETCHES), (16, 4));
}

#[test]
fn the_seventeenth_post_and_the_fifth_fetch_are_refused_until_one_retires() {
    let run = Budget::new();
    let mut held: Vec<_> = (0..budget::FETCHES)
        .map(|_| run.permit(true).expect("a fetch's permit"))
        .collect();
    assert_eq!(run.permit(true).err(), Some(Refused::Fetches));
    held.extend((budget::FETCHES..budget::POSTS).map(|_| run.permit(false).expect("a permit")));
    assert_eq!(run.permit(false).err(), Some(Refused::Posts));
    assert_eq!(run.in_flight().0, budget::POSTS);
    // A permit shared with a relay entry is given back when both let it go.
    let shared = held.pop().expect("a permit");
    let entry = shared.clone();
    drop(shared);
    assert_eq!(run.permit(false).err(), Some(Refused::Posts));
    drop(entry);
    let again = run.permit(false).expect("the retired permit's place");
    drop(again);
    drop(held);
    assert_eq!(run.in_flight(), (0, 0, 0));
}

#[test]
fn an_argument_that_does_not_fit_is_refused_at_once_and_one_that_fits_exactly_is_held() {
    let run = Budget::with_limit(1000);
    let first = run.room(600).expect("a room");
    assert_eq!(run.room(401).err(), Some(Refused::Argument));
    let second = run.room(400).expect("the rest");
    assert_eq!(run.in_flight().2, 1000);
    drop((first, second));
    assert_eq!(run.in_flight().2, 0);
}

#[tokio::test]
async fn a_room_that_fits_is_admitted_at_once_and_holds_its_answer_until_it_drops() {
    let run = Budget::with_limit(1000);
    let room = run.room(100).expect("a room");
    room.admit(900).await.expect("admitted");
    assert_eq!(room.bytes(), 1000);
    assert_eq!(run.in_flight().2, 1000);
    room.shrink_to(300);
    assert_eq!(run.in_flight().2, 300);
    drop(room);
    assert_eq!(run.in_flight().2, 0);
}

#[tokio::test]
async fn a_waiter_proceeds_in_arrival_order_when_the_rooms_ahead_retire() {
    let run = Budget::with_limit(1000);
    let ahead = run.room(0).expect("a room");
    ahead.admit(800).await.expect("admitted");
    let first = run.room(0).expect("a room");
    let second = run.room(0).expect("a room");
    let (first_done, second_done) = (first.clone(), second.clone());
    let first_waits = tokio::spawn(async move { first_done.admit(500).await });
    let second_waits = tokio::spawn(async move { second_done.admit(100).await });
    tokio::time::sleep(Duration::from_millis(20)).await; // sleep-ok: lets both waiters join the line
    // The second would fit, but waits behind the head in arrival order.
    assert!(!first_waits.is_finished());
    assert!(!second_waits.is_finished());
    drop(ahead);
    assert_eq!(first_waits.await.expect("joined"), Ok(()));
    assert_eq!(second_waits.await.expect("joined"), Ok(()));
    assert_eq!(run.in_flight().2, 600);
}

#[tokio::test]
async fn a_waiter_whose_room_never_comes_is_refused_and_its_argument_given_back() {
    let run = Budget::with_limit(1000);
    // Nothing admitted is left to retire: arguments alone fill the budget.
    let holding = run.room(700).expect("a room");
    let waiter = run.room(200).expect("a room");
    assert_eq!(waiter.admit(200).await, Err(Refused::Answer));
    assert_eq!(waiter.bytes(), 0);
    assert_eq!(run.in_flight().2, 700);
    // A room past what the run may reserve at all is refused at once.
    let alone = run.room(100).expect("a room");
    assert_eq!(alone.admit(1000).await, Err(Refused::Answer));
    drop((holding, waiter, alone));
    assert_eq!(run.in_flight().2, 0);
}

#[tokio::test]
async fn a_dropped_waiter_leaves_the_line_freeing_its_argument_and_the_next_proceeds() {
    let run = Budget::with_limit(1000);
    let ahead = run.room(0).expect("a room");
    ahead.admit(600).await.expect("admitted");
    let dropped = run.room(100).expect("a room");
    let behind = run.room(0).expect("a room");
    let waiting = {
        let dropped = dropped.clone();
        tokio::spawn(async move { dropped.admit(500).await })
    };
    let behind_waits = {
        let behind = behind.clone();
        tokio::spawn(async move { behind.admit(250).await })
    };
    tokio::time::sleep(Duration::from_millis(20)).await; // sleep-ok: lets both waiters join the line
    assert!(!behind_waits.is_finished());
    // The guest drops the head's call: it leaves the line and its argument
    // goes back, and the room behind it fits.
    waiting.abort();
    let _ = waiting.await;
    drop(dropped);
    assert_eq!(behind_waits.await.expect("joined"), Ok(()));
    assert_eq!(run.in_flight().2, 850);
    drop((ahead, behind));
    assert_eq!(run.in_flight().2, 0);
}

/// How many rooms of `each` the posts' share holds at once.
fn at_once(each: u64) -> u64 {
    budget::RESERVE_BYTES / each
}

#[test]
fn the_share_holds_twelve_children_two_reads_and_the_examples_that_fit() {
    // Rooms as the imports take them for small arguments: a child's and a
    // tool's call text of a few hundred bytes, a read's path.
    let child = budget::call_room(256, 512) + budget::CHILD_ANSWER_BYTES;
    let tool = budget::call_room(256, 512) + budget::LARGE_ANSWER_BYTES;
    let read = budget::call_room(64, 128) + budget::LARGE_ANSWER_BYTES;
    // A fetch's answer: its head beside the wire's credit of 1 MiB
    // (`runner_relay.json`, which the switch's wires bring).
    let fetch = budget::fetch_room(1024) + budget::HEAD_BYTES + 1024 * 1024;
    assert_eq!(at_once(child), 12);
    // What admits a small child has its output's room, and one whose input is
    // larger as its admission carries it has what that takes.
    assert_eq!(budget::child_room(512), budget::CHILD_ANSWER_BYTES);
    assert!(budget::child_room(2 * 1024 * 1024) > 2 * 1024 * 1024 * 4 / 3);
    assert_eq!(at_once(read), 2);
    assert_eq!(at_once(tool), 2);
    // Examples that fit together, and one that does not: a
    // fetch holds its head beside its credit until its guest takes it.
    assert!(read + 3 * fetch + child <= budget::RESERVE_BYTES);
    assert!(read + 7 * child <= budget::RESERVE_BYTES);
    assert!(2 * read + fetch <= budget::RESERVE_BYTES);
    assert!(read + 4 * fetch + 6 * child > budget::RESERVE_BYTES);
}
