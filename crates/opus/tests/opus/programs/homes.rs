// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Two homes whose people's programs run at one service: what each has there
//! is its own, and what becomes of one is nothing to the other.

use std::time::Duration;

use opus::testkit::locus::homes::Homes;
use prima::HomeId;

use super::*;

/// What each of the two shares with its Locus.
const SECRETS: [[u8; 32]; 2] = [[3; 32], [4; 32]];

/// The homes one service has, and what it has of each of the two.
async fn two() -> (Homes, [FakeBackends; 2]) {
    let ids = [1, 2].map(|n| HomeId::mint([n; 10]));
    let known = Homes::of(ids.into_iter().zip(SECRETS));
    let service = FakeBackends::serving(known.clone()).await;
    service.plays("the-shell", || echoes);
    (known, ids.map(|id| service.of(id)))
}

/// A home has its Locus let go of what no row of its own keeps. What another
/// home has there it never hears of, though that one's athanor and program
/// have the names of its own.
#[tokio::test]
async fn a_home_clears_nothing_of_anothers() {
    let (_known, [one, other]) = two().await;
    let (one, other) = (Home::on(one), Home::on(other));
    assert_eq!(one.athanor(), other.athanor());
    for home in [&one, &other] {
        home.creates(&shell()).await.unwrap();
        home.opens("shell").await.unwrap();
        assert_eq!(home.folders().await.len(), 1);
    }
    let kept = other.folders().await;
    let _speaks = [one.speaks(), other.speaks()];
    one.deletes("shell").await.unwrap();
    one.until_folders(&[]).await;
    one.backends.until_running(0).await;
    assert_eq!(other.folders().await, kept);
    assert_eq!(other.backends.running().len(), 1);
    assert_eq!(other.stands().await.0, "open");
}

/// The same of all that an athanor had, once that is erased.
#[tokio::test]
async fn a_home_that_erases_an_athanor_takes_nothing_from_another() {
    let (_known, [one, other]) = two().await;
    let (one, other) = (Home::live_on(one).await, Home::live_on(other).await);
    for home in [&one, &other] {
        home.signs_for(&shell(), false).await;
        home.opens("shell").await.unwrap();
    }
    let kept = other.folders().await;
    let _speaks = [one.speaks(), other.speaks()];
    let _hears = one.runs("opus.purge");
    sanctum::testing::purging(&one.sanctum, one.me).await;
    one.until_folders(&[]).await;
    one.backends.until_running(0).await;
    assert_eq!(other.folders().await, kept);
    assert_eq!(other.backends.running().len(), 1);
    assert_eq!(other.stands().await.0, "open");
}

/// To a home that the service does not know, or not by what it signs with,
/// programs cannot be run just now. It asks again by itself, and is heard as
/// soon as it is known. The other goes on.
#[tokio::test(start_paused = true)]
async fn a_home_that_is_not_known_waits_and_another_goes_on() {
    let (known, [one, other]) = two().await;
    let (one, other) = (Home::on(one), Home::on(other));
    one.creates(&shell()).await.unwrap();
    other.creates(&shell()).await.unwrap();
    let theirs = other.opens("shell").await.unwrap();
    let _speaks = [one.speaks(), other.speaks()];
    let id = one.backends.home();
    let unavailable = (Class::Unavailable, "programs_unavailable");
    let change: [&dyn Fn(); 3] = [&|| known.forgets(id), &|| known.has(id, [9; 32]), &|| {
        known.says_nothing_of(id)
    }];
    for changes in change {
        let open = one.opens("shell").await.unwrap();
        changes();
        let no = one.types("shell", open, "typed").await.unwrap_err();
        assert_eq!(refused(&no), unavailable);
        let no = one.opens("shell").await.unwrap_err();
        assert_eq!(refused(&no), unavailable);
        // Far longer than any lease lasts.
        tokio::time::sleep(Duration::from_secs(120)).await;
        let no = one.opens("shell").await.unwrap_err();
        assert_eq!(refused(&no), unavailable);
        other.types("shell", theirs, "typed").await.unwrap();
        assert_eq!(other.stands().await.0, "open");
        known.has(id, SECRETS[0]);
        tokio::time::sleep(Duration::from_secs(120)).await;
        let open = one.opens("shell").await.unwrap();
        one.backends.until_running(1).await;
        one.closes("shell", open).await.unwrap();
    }
}
