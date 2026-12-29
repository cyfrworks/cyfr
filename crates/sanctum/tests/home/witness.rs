// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home tells its rollback witness: every commit that takes authority
//! away, by whichever path, and that nothing of it waits for the witness.
//!
//! That each operation is counted that is declared to take some away is held
//! with the rest of its declaration (`conformance.rs`).

use arca::{StoreError, WriteTx};
use prima::Mark;
use sanctum::testing::{FakeWitness, lodger, tells};
use sanctum::{AUTHORITY_REDUCED, Notice};

use super::*;

impl Home {
    /// How many commits took authority away, and how many records of one there
    /// were.
    pub(super) async fn counts(&self) -> [u64; 2] {
        let store = self.sanctum.store();
        let reduced = store.mark().await.unwrap().authority_rev;
        [reduced, *store.signal(Head::of(AUTHORITY_REDUCED)).borrow()]
    }
}

/// A home whose witness is this one.
fn witnessed(witness: &Arc<FakeWitness>) -> Home {
    let directory = Directory::holding(&[&alice(), &bob()]);
    let witness = witness.clone();
    home_of_parts(None, directory, |parts| Parts { witness, ..parts })
}

/// What no operation asks for: whoever signs out, is taken out of the home, has
/// their account closed or a standing of theirs ended, and a thread that is
/// erased. Each is counted once in its commit, with its record, and one that
/// comes to nothing or gives something is not.
#[tokio::test]
async fn whatever_takes_authority_away_is_counted_though_no_operation_asked_for_it() {
    let home = home();
    let sanctum = &home.sanctum;
    let me = home.alice().await;
    let (visitor, _) = lodger(sanctum, 1, false).await;
    let mut counted = home.counts().await;
    let mut takes = async |what: &str, some: bool| {
        let now = home.counts().await;
        assert_eq!(now, counted.map(|it| it + u64::from(some)), "{what}");
        counted = now;
    };

    let _ = home.session_of(visitor).await;
    takes("somebody signs in", false).await;
    let undone = sanctum.store().write(Lane::Control, {
        let sanctum = sanctum.clone();
        move |tx| {
            testing::departs(&sanctum, tx, visitor)?;
            Err::<(), _>(Refusal::from(StoreError::Unavailable))
        }
    });
    undone.await.unwrap_err();
    takes("somebody is taken out, and it does not commit", false).await;
    testing::deny(sanctum, visitor).await;
    takes("somebody is taken out", true).await;
    testing::readmit(sanctum, visitor).await;
    takes("they are let in again", false).await;

    let closes = {
        let (sanctum, account) = (sanctum.clone(), alice().identifier);
        move |tx: &WriteTx<'_>| testing::closes_account(&sanctum, tx, &account)
    };
    sanctum
        .store()
        .write(Lane::Control, closes.clone())
        .await
        .unwrap();
    takes("an account is closed", true).await;
    sanctum.store().write(Lane::Control, closes).await.unwrap();
    takes("it is closed already", false).await;
    drop(me);
}

/// A key that its account took away signs nobody in any more: that is counted
/// as the home reads it, though nothing the key had opened is there to end.
#[tokio::test]
async fn a_key_that_its_account_took_away_is_counted_though_nothing_ends_with_it() {
    let home = home();
    let (me, token) = home.signs_in(&alice()).await.unwrap();
    let person = me.person().unwrap();
    home.sanctum
        .people()
        .sign_out(&token, ORIGIN)
        .await
        .unwrap();
    assert!(home.probe(&me, raw(json!({}))).await.is_err());
    testing::reading_arrives(&home.sanctum, person, &alice().log).await;
    let counted = home.counts().await;
    let without = alice().without_its_passkey();
    testing::reading_arrives(&home.sanctum, person, &without).await;
    assert_eq!(home.counts().await, counted.map(|it| it + 1));
    // Read again, it takes nothing more.
    testing::reading_arrives(&home.sanctum, person, &without).await;
    assert_eq!(home.counts().await, counted.map(|it| it + 1));
}

/// The witness has each reduction before its record is passed. One answer
/// passes all that were owed by then, and one that it has already is passed
/// without asking.
#[tokio::test]
async fn a_record_is_passed_once_the_witness_has_it() {
    let witness = Arc::new(FakeWitness::default());
    let home = witnessed(&witness);
    let sanctum = &home.sanctum;
    let store = sanctum.store();
    let reduces = async |number: u64| {
        let (somebody, _) = lodger(sanctum, number, false).await;
        testing::deny(sanctum, somebody).await;
        store.mark().await.unwrap()
    };
    assert!(tells(sanctum).await);
    assert_eq!(witness.told(), []);

    let first = reduces(1).await;
    assert!(tells(sanctum).await);
    assert_eq!(witness.told(), [first]);
    reduces(2).await;
    let last = reduces(3).await;
    assert!(tells(sanctum).await);
    assert_eq!(witness.told(), [first, last]);
    // Nothing is owed any more.
    assert!(tells(sanctum).await);
    assert_eq!(witness.told(), [first, last]);
    assert_eq!(*sanctum.notices().borrow(), None);

    // As an opening leaves it that told of what the last one had not.
    let ahead = Mark {
        authority_rev: 9,
        ..Mark::of(Generation::FIRST)
    };
    let witness = Arc::new(FakeWitness::having(ahead));
    let home = witnessed(&witness);
    let (somebody, _) = lodger(&home.sanctum, 1, false).await;
    testing::deny(&home.sanctum, somebody).await;
    assert!(tells(&home.sanctum).await);
    assert_eq!(witness.told(), []);
}

/// A witness that says nothing keeps nobody from being taken out: it is done at
/// once, the home says that its witness is silent and since when, and all of it
/// is told once the witness answers.
#[tokio::test]
async fn what_is_taken_away_waits_for_no_witness_and_is_told_once_it_answers() {
    let witness = Arc::new(FakeWitness::default());
    let home = witnessed(&witness);
    let sanctum = &home.sanctum;
    let mut notices = sanctum.notices();
    witness.is_silent();
    let since = home.clock.now();
    for number in 1..=3 {
        let (somebody, _) = lodger(sanctum, number, false).await;
        let session = home.session_of(somebody).await;
        testing::deny(sanctum, somebody).await;
        assert!(home.probe(&session, raw(json!({}))).await.is_err());
        // However often it is asked, nothing is passed and nothing given up.
        for _ in 0..=arca::MAX_FAILURES {
            assert!(!tells(sanctum).await);
        }
        home.clock.advance_ms(MINUTE_MS);
        let is = *notices.borrow_and_update();
        assert_eq!(
            is,
            Some(Notice::Unwitnessed {
                since,
                refused: false
            }),
            "{number}"
        );
    }
    assert_eq!(sanctum.store().parked().await, Ok(Vec::new()));
    assert!(!notices.has_changed().unwrap());

    // Nor is it another silence where it answers, and will not have it.
    witness.refuses();
    assert!(!tells(sanctum).await);
    let refused = Notice::Unwitnessed {
        since,
        refused: true,
    };
    assert_eq!(*notices.borrow_and_update(), Some(refused));

    witness.answers();
    assert!(tells(sanctum).await);
    assert!(notices.has_changed().unwrap());
    assert_eq!(*notices.borrow(), None);
    let last = witness.told().pop();
    assert_eq!(last, sanctum.store().mark().await.ok());
    // It has all of it: nothing is told again.
    let told = witness.told().len();
    assert!(tells(sanctum).await);
    assert_eq!(witness.told().len(), told);
}
