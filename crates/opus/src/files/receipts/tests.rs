// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! An acceptance that is overtaken or left at each of its steps, and who
//! goes on with it. Everyone here sits in one shared thread, and may do
//! whatever they ask.

use std::collections::BTreeMap;

use sanctum::testing::athanor_of;

use super::*;
use crate::core::files::PLACES;
use crate::files::home::{Everything, Home, home};
use crate::ops::{FileAcceptArgs, FileWithdraw, FileWithdrawArgs};

impl Home {
    async fn accepts(&self, offer: OfferId) -> Arc<Admitted<FileAccept>> {
        let args = FileAcceptArgs {
            thread: self.thread,
            offer,
            folder: INBOX.to_owned(),
        };
        Arc::new(self.call(self.recipient, &args).await)
    }

    async fn accept(&self, offer: OfferId) -> Result<Vec<Landed>, Refusal> {
        let call = self.accepts(offer).await;
        let Ok(call) = Arc::try_unwrap(call) else {
            unreachable!("nobody else has it");
        };
        self.files().accept(call).await
    }

    /// An acceptance that is left once the files are their recipient's:
    /// nothing has gone into the tree.
    async fn left_once_taken(&self, offer: OfferId) -> Transfers {
        let call = self.accepts(offer).await;
        let inbox = FolderPath::parse(INBOX).unwrap();
        let (whose, _) = self.files().take(&call, &inbox).await.unwrap();
        whose
    }

    async fn withdraw(&self, offer: OfferId) -> Result<(), Refusal> {
        let args = FileWithdrawArgs {
            thread: self.thread,
            offer,
        };
        let call = self.call::<FileWithdraw>(self.sender, &args).await;
        self.files().withdraw(call).await
    }

    async fn receipts(&self, offer: OfferId) -> Vec<Receipt> {
        let read = self.rows(self.recipient, move |rows| Ok(receipts(rows, offer)?));
        read.await.unwrap()
    }

    /// How each file of the offer is on its way, and which folder it goes to.
    async fn ways(&self, offer: OfferId) -> Vec<(ReceiptState, u64)> {
        let receipts = self.receipts(offer).await.into_iter();
        receipts.map(|it| (it.state, it.place)).collect()
    }

    /// Nothing is left on its way: each file is completed, and the sweep has
    /// nothing to see to.
    async fn is_over(&self, offer: OfferId, whose: Transfers) {
        for receipt in self.receipts(offer).await {
            assert_eq!(receipt.state, ReceiptState::Completed);
        }
        assert!(self.files().left(whose, offer).await.is_err(), "it is open");
    }
}

const INBOX: &str = "data/inbox/";
const TEN: &[u8] = b"ten bytes.";

fn at(offer: OfferId, place: &str, name: &str) -> String {
    format!("data/inbox/{offer}{place}/{name}")
}

fn landed(files: &[(String, &[u8])]) -> Everything {
    let files = files.iter();
    files
        .map(|(path, bytes)| (path.clone(), bytes.to_vec()))
        .collect()
}

/// V1: "after the commit, before publication".
#[tokio::test]
async fn an_acceptance_left_once_it_is_made_is_finished_by_the_sweep_once() {
    let home = home();
    let offer = home.offers(&[("a.txt", TEN)]).await;
    let whose = home.left_once_taken(offer).await;
    assert_eq!(home.ways(offer).await, [(ReceiptState::Received, 1)]);
    // It is theirs, and nobody else's any more.
    assert_eq!(home.used(home.recipient).await, 10);
    assert_eq!(home.used(home.sender).await, 10);
    // Whoever accepted it is given the time to finish it.
    home.files().sweep().await.unwrap();
    assert!(home.everything(home.recipient).await.is_empty());
    home.clock.advance_ms(CLAIM_MS);
    home.files().sweep().await.unwrap();
    let expected = landed(&[(at(offer, "", "a.txt"), TEN)]);
    assert_eq!(home.everything(home.recipient).await, expected);
    assert_eq!(home.used(home.recipient).await, 10);
    home.is_over(offer, whose).await;
    home.clock.advance_ms(CLAIM_MS);
    home.files().sweep().await.unwrap();
    assert_eq!(home.everything(home.recipient).await, expected);
}

/// V1: "an issued attempt whose read answers not_found is re-issued at the
/// same path" and "a claimant dying mid-publication: the claim expires and
/// the sweep resumes at the recorded path". The folder is written down as the
/// files are accepted, and a claim that is not used is respected for its time.
#[tokio::test]
async fn whoever_goes_on_after_one_that_is_gone_goes_to_the_folder_that_was_written_down() {
    let home = home();
    let offer = home.offers(&[("a.txt", TEN)]).await;
    // The offer's own folder has something in it, so the second is written
    // down. By the time anyone goes on, the first is empty again.
    let mine = at(offer, "", "mine.txt");
    home.puts(home.recipient, &mine, b"mine").await;
    let whose = home.left_once_taken(offer).await;
    home.deletes(home.recipient, &mine).await;
    let claimed = home.rows(home.recipient, move |rows| claim(rows, offer, 1, "gone"));
    assert!(matches!(claimed.await, Ok(Some(Claimed::Publish(..)))));

    let busy = home.files().land(whose, offer).await;
    assert_eq!(busy, Err(NOT_YOURS));
    assert_eq!(home.ways(offer).await, [(ReceiptState::Received, 2)]);
    home.clock.advance_ms(CLAIM_MS);
    home.files().sweep().await.unwrap();
    let expected = landed(&[(at(offer, "-2", "a.txt"), TEN)]);
    assert_eq!(home.everything(home.recipient).await, expected);
    home.is_over(offer, whose).await;
}

/// V1: "after published, before the release", "after the create, before
/// published: the retry matches, publishes and releases without the cap" and
/// "a recipient who edits the just-landed file before the comparison". The
/// file and the word that it is there are one commit here, so whoever goes
/// on compares nothing: it lets the copy go, and what its person made of the
/// file meanwhile is theirs.
#[tokio::test]
async fn a_file_that_is_in_its_place_is_not_put_there_again() {
    let home = home();
    let offer = home.offers(&[("a.txt", TEN)]).await;
    let whose = home.left_once_taken(offer).await;
    let claimed = home.rows(home.recipient, move |rows| claim(rows, offer, 1, "gone"));
    let Ok(Some(Claimed::Publish(own, receipt))) = claimed.await else {
        panic!("it was not claimed");
    };
    let staged = tree::stage(&home.opus.blobs, own, TEN.to_vec())
        .await
        .unwrap();
    let published = home.rows(home.recipient, move |rows| {
        publish(rows, offer, &receipt, "gone", staged)
    });
    published.await.unwrap();
    assert_eq!(home.used(home.recipient).await, 20);
    // There is no room for another copy, and none is asked for.
    home.rooms.at(home.recipient, 20);
    let path = at(offer, "", "a.txt");
    home.deletes(home.recipient, &path).await;
    home.puts(home.recipient, &path, b"edited").await;

    home.clock.advance_ms(CLAIM_MS);
    home.files().sweep().await.unwrap();
    let expected = landed(&[(path, b"edited")]);
    assert_eq!(home.everything(home.recipient).await, expected);
    assert_eq!(home.used(home.recipient).await, 6);
    home.is_over(offer, whose).await;
}

/// V1: "a stale completer cannot publish or release another claimant's
/// custody" and "a create sent to path 1 lands late after a delete there".
#[tokio::test]
async fn whoever_lost_their_claim_puts_nothing_anywhere_and_lets_nothing_go() {
    let home = home();
    let offer = home.offers(&[("a.txt", TEN)]).await;
    let whose = home.left_once_taken(offer).await;
    // The first claims it, and is slow to be told how much room there is.
    let slow = home.rooms.holds_next();
    let files = home.files();
    let first = files.land(whose, offer);
    let second = async {
        slow.came.await.unwrap();
        // Something else is at the place it wrote down, and is gone again
        // before it goes on.
        let theirs = at(offer, "", "a.txt");
        home.puts(home.recipient, &theirs, b"someone else's").await;
        home.clock.advance_ms(CLAIM_MS);
        let taken_over = home.rows(home.recipient, move |rows| claim(rows, offer, 1, "next"));
        let Ok(Some(Claimed::Publish(own, receipt))) = taken_over.await else {
            panic!("it was not taken over");
        };
        home.deletes(home.recipient, &theirs).await;
        slow.go.send(()).unwrap();
        (own, receipt)
    };
    let (first, (own, receipt)) = tokio::join!(first, second);
    assert_eq!(first, Err(NOT_YOURS));
    assert!(home.everything(home.recipient).await.is_empty());
    let own_scope = ScopeId::Athanor(own);
    assert!(home.copied(own_scope, TEN).await);
    assert_eq!(home.used(home.recipient).await, 10);
    // It is the next one's to go on with, and nobody else's.
    assert_eq!(files.land(whose, offer).await, Err(NOT_YOURS));

    let staged = tree::stage(&home.opus.blobs, own, TEN.to_vec())
        .await
        .unwrap();
    let published = home.rows(home.recipient, move |rows| {
        publish(rows, offer, &receipt, "next", staged)
    });
    published.await.unwrap();
    // Nor does it say that it is done with what another put there.
    let opus = home.opus.clone();
    let says = home.opus.sanctum.store().write(Lane::Normal, move |tx| {
        let rows = tx.athanor(&whose.enter(&opus.sanctum, tx)?);
        complete(tx, &rows, offer, 1, "first")
    });
    assert_eq!(says.await, Err(NOT_YOURS));
    assert_eq!(home.used(home.recipient).await, 20);
    home.clock.advance_ms(CLAIM_MS);
    home.files().sweep().await.unwrap();
    let expected = landed(&[(at(offer, "", "a.txt"), TEN)]);
    assert_eq!(home.everything(home.recipient).await, expected);
    home.is_over(offer, whose).await;
}

/// A claim is good for its time and no longer, whether or not anybody else
/// has taken it over: whoever is late may have been gone on after already.
#[tokio::test]
async fn whoever_is_past_their_time_puts_nothing_anywhere_and_lets_nothing_go() {
    let home = home();
    let offer = home.offers(&[("a.txt", TEN)]).await;
    let whose = home.left_once_taken(offer).await;
    // It is told how much room there is once its time has run out.
    let slow = home.rooms.holds_next();
    let files = home.files();
    let passes = async {
        slow.came.await.unwrap();
        home.clock.advance_ms(CLAIM_MS);
        slow.go.send(()).unwrap();
    };
    let (late, ()) = tokio::join!(files.land(whose, offer), passes);
    assert_eq!(late, Err(NOT_YOURS));
    assert!(home.everything(home.recipient).await.is_empty());
    assert_eq!(home.ways(offer).await, [(ReceiptState::Received, 1)]);
    assert_eq!(home.used(home.recipient).await, 10);

    // One is in time to put it there, and late to let the copy go.
    let claims = async |by: &'static str| {
        let claimed = home.rows(home.recipient, move |rows| claim(rows, offer, 1, by));
        claimed.await.unwrap().unwrap()
    };
    let Claimed::Publish(own, receipt) = claims("slow").await else {
        panic!("it is in no place yet");
    };
    let staged = tree::stage(&home.opus.blobs, own, TEN.to_vec()).await;
    let staged = staged.unwrap();
    home.clock.advance_ms(CLAIM_MS - 1);
    let published = home.rows(home.recipient, move |rows| {
        publish(rows, offer, &receipt, "slow", staged)
    });
    published.await.unwrap();
    let completes = async |by: &'static str| {
        let sanctum = home.opus.sanctum.clone();
        let done = home.opus.sanctum.store().write(Lane::Control, move |tx| {
            let rows = tx.athanor(&whose.enter(&sanctum, tx)?);
            complete(tx, &rows, offer, 1, by)
        });
        done.await
    };
    home.clock.advance_ms(1);
    assert_eq!(completes("slow").await, Err(NOT_YOURS));
    // Nor is it theirs to give up.
    let gives_up = home.rows(home.recipient, move |rows| {
        let offer = offer.to_string();
        let [id, n] = key(&offer, 1);
        let (by, now) = (("completer", Value::Text("slow")), rows.now().0);
        Ok(rows.run(UNCLAIM, [id, n, by, ("now", stored(now))])?.0)
    });
    assert_eq!(gives_up.await, Ok(0));
    assert_eq!(home.used(home.recipient).await, 20);
    assert!(matches!(claims("next").await, Claimed::Complete));
    home.clock.advance_ms(CLAIM_MS - 1);
    completes("next").await.unwrap();
    assert_eq!(home.used(home.recipient).await, 10);
    let expected = landed(&[(at(offer, "", "a.txt"), TEN)]);
    assert_eq!(home.everything(home.recipient).await, expected);
    home.is_over(offer, whose).await;
}

/// V1: "the acceptance handler's complete racing the sweep's: one publishes,
/// the other is busy" and "expiry cleanup racing an in-flight publication".
#[tokio::test]
async fn of_two_who_finish_one_acceptance_at_once_one_does() {
    let home = home();
    let offer = home.offers(&[("a.txt", TEN)]).await;
    let whose = home.left_once_taken(offer).await;
    home.clock.advance_ms(CLAIM_MS);
    let slow = home.rooms.holds_next();
    let files = home.files();
    let other = async {
        slow.came.await.unwrap();
        assert_eq!(files.land(whose, offer).await, Err(NOT_YOURS));
        // Asked again meanwhile, its person is told it is theirs, and not
        // where: it is in no place yet.
        let again = home.accept(offer).await.unwrap();
        assert_eq!(again[0].path, None);
        assert!(home.everything(home.recipient).await.is_empty());
        slow.go.send(()).unwrap();
    };
    let (swept, ()) = tokio::join!(files.sweep(), other);
    swept.unwrap();
    let expected = landed(&[(at(offer, "", "a.txt"), TEN)]);
    assert_eq!(home.everything(home.recipient).await, expected);
    home.is_over(offer, whose).await;
    let again = home.accept(offer).await.unwrap();
    assert_eq!(again[0].path, Some(at(offer, "", "a.txt")));
}

/// V1: "the recipient precreating the offer's folder: the create answers
/// exists, the transfer lands under -2".
#[tokio::test]
async fn what_its_person_puts_there_first_is_never_written_over() {
    let home = home();
    let offer = home.offers(&[("a.txt", TEN)]).await;
    let whose = home.left_once_taken(offer).await;
    let slow = home.rooms.holds_next();
    let files = home.files();
    let first = at(offer, "", "a.txt");
    let person = async {
        slow.came.await.unwrap();
        home.puts(home.recipient, &first, b"mine").await;
        slow.go.send(()).unwrap();
    };
    let (put, ()) = tokio::join!(files.land(whose, offer), person);
    put.unwrap();
    let expected = landed(&[(first, b"mine"), (at(offer, "-2", "a.txt"), TEN)]);
    assert_eq!(home.everything(home.recipient).await, expected);
    home.is_over(offer, whose).await;
}

/// V1: "a foreign file at one name in the offer's folder moves that file
/// alone to the next index".
#[tokio::test]
async fn a_file_whose_name_is_taken_goes_to_the_next_folder_alone() {
    let home = home();
    let (one, two): (&[u8], &[u8]) = (b"one", b"two");
    let offer = home.offers(&[("a.txt", one), ("b.txt", two)]).await;
    let whose = home.left_once_taken(offer).await;
    home.files().lands(whose, offer, 1, None).await.unwrap();
    let mine = at(offer, "", "b.txt");
    home.puts(home.recipient, &mine, b"mine").await;
    home.files().land(whose, offer).await.unwrap();
    let expected = landed(&[
        (at(offer, "", "a.txt"), one),
        (mine, b"mine"),
        (at(offer, "-2", "b.txt"), two),
    ]);
    assert_eq!(home.everything(home.recipient).await, expected);
    home.is_over(offer, whose).await;
}

/// V1: "the recipient filling the cap between acceptance and publication
/// waits, then publishes" and "a read that cannot answer during
/// reconciliation changes nothing, and the next sweep finishes".
#[tokio::test]
async fn a_file_there_is_no_room_for_yet_waits_and_keeps_its_place() {
    let home = home();
    let offer = home.offers(&[("a.txt", TEN)]).await;
    let whose = home.left_once_taken(offer).await;
    home.puts(home.recipient, "data/full", &[0; 75]).await;
    home.rooms.at(home.recipient, 90);
    let refused = home.files().land(whose, offer).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "storage_quota_reached");
    // Nobody can say how much there is room for, and nothing changes. Whoever
    // could not go on left it to the next at once.
    home.rooms.unanswered(true);
    let refused = home.files().land(whose, offer).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "quota_unread");
    home.clock.advance_ms(CLAIM_MS);
    home.files().sweep().await.unwrap();
    assert_eq!(home.ways(offer).await, [(ReceiptState::Received, 1)]);
    assert_eq!(home.used(home.recipient).await, 85);

    // It is tried again now and then, for as long as it takes.
    home.rooms.unanswered(false);
    home.deletes(home.recipient, "data/full").await;
    home.files().sweep().await.unwrap();
    assert!(home.everything(home.recipient).await.is_empty());
    home.clock.advance_ms(10 * 60 * 1_000);
    home.files().sweep().await.unwrap();
    let expected = landed(&[(at(offer, "", "a.txt"), TEN)]);
    assert_eq!(home.everything(home.recipient).await, expected);
    home.is_over(offer, whose).await;
}

/// There is something of its person's in every folder it could go to, until
/// there is not.
#[tokio::test]
async fn a_file_with_nowhere_to_go_waits_and_the_first_free_folder_is_its() {
    let home = home();
    let offer = home.offers(&[("a.txt", TEN)]).await;
    let whose = home.left_once_taken(offer).await;
    let folder = |place| match place {
        1 => at(offer, "", "a.txt"),
        place => at(offer, &format!("-{place}"), "a.txt"),
    };
    for place in 1..=PLACES {
        home.puts(home.recipient, &folder(place), b"mine").await;
    }
    assert_eq!(home.files().land(whose, offer).await, Err(NO_PLACE));
    assert_eq!(home.ways(offer).await, [(ReceiptState::Received, 1)]);
    home.deletes(home.recipient, &folder(7)).await;
    home.files().land(whose, offer).await.unwrap();
    assert_eq!(home.ways(offer).await, [(ReceiptState::Completed, 7)]);
    let there = home.everything(home.recipient).await;
    assert_eq!(there.len(), PLACES as usize);
    assert_eq!(there[&folder(7)], TEN);
}

/// Where the files go is written down with the commit that makes them their
/// recipient's, by what is there then and not when they were first looked at.
#[tokio::test]
async fn the_folder_is_the_first_that_is_free_as_the_files_are_taken() {
    let home = home();
    let offer = home.offers(&[("a.txt", TEN)]).await;
    let slow = home.rooms.holds_next();
    let mine = at(offer, "", "mine.txt");
    let person = async {
        slow.came.await.unwrap();
        home.puts(home.recipient, &mine, b"mine").await;
        slow.go.send(()).unwrap();
    };
    let (accepted, ()) = tokio::join!(home.accept(offer), person);
    let path = accepted.unwrap()[0].path.clone();
    assert_eq!(path, Some(at(offer, "-2", "a.txt")));
}

/// Two files of one offer may be the same bytes. Their sender's copy is one,
/// and each is its recipient's own.
#[tokio::test]
async fn the_same_bytes_twice_in_one_offer_are_two_files_once_they_land() {
    let home = home();
    let offer = home.offers(&[("a.txt", TEN), ("b.txt", TEN)]).await;
    assert_eq!(home.used(home.sender).await, 30);
    let landed = home.accept(offer).await.unwrap();
    let places = landed.into_iter().map(|file| file.path.unwrap());
    let places: Vec<_> = places.collect();
    assert_eq!(places, [at(offer, "", "a.txt"), at(offer, "", "b.txt")]);
    let used = (
        home.used(home.sender).await,
        home.used(home.recipient).await,
    );
    assert_eq!(used, (20, 20));
    // One goes, and the other keeps its bytes.
    home.deletes(home.recipient, &places[0]).await;
    home.opus.sanctum.store().collect().await.unwrap();
    let there = home.everything(home.recipient).await;
    assert_eq!(there, BTreeMap::from([(places[1].clone(), TEN.to_vec())]));
}

/// V1: "a receipt's completion is announced once it commits, by the
/// acceptance or the sweep". Whoever looks is told to look again each time
/// something of an offer has changed, and what they find then is so.
#[tokio::test]
async fn whoever_watches_is_told_of_each_change_once_it_is_so() {
    let home = home();
    let mut changed = home.opus.sanctum.store().signal(OFFER_CHANGED);
    let mut told = || {
        let told = changed.has_changed().unwrap();
        changed.mark_unchanged();
        told
    };
    assert!(!told());
    let offer = home.offers(&[("a.txt", TEN)]).await;
    assert!(told());
    let whose = home.left_once_taken(offer).await;
    assert!(told());
    home.files().land(whose, offer).await.unwrap();
    assert!(told());
    home.accept(offer).await.unwrap();
    assert!(!told());
    let offer = home.offers(&[("a.txt", TEN)]).await;
    assert!(told());
    home.withdraw(offer).await.unwrap();
    assert!(told());
    home.withdraw(offer).await.unwrap();
    assert!(!told());
}

/// V1: "an acceptance racing a withdrawal: whichever lands first wins, the
/// other is refused", held where V1 holds it and between the copy and the
/// commit.
#[tokio::test]
async fn of_an_acceptance_and_a_withdrawal_the_first_to_commit_stands() {
    let home = home();
    let offer = home.offers(&[("a.txt", TEN)]).await;
    let slow = home.rooms.holds_next();
    let takes_back = async {
        slow.came.await.unwrap();
        home.withdraw(offer).await.unwrap();
        slow.go.send(()).unwrap();
    };
    let (accepted, ()) = tokio::join!(home.accept(offer), takes_back);
    let refused = accepted.unwrap_err();
    assert_eq!(refused.reason.as_str(), "offer_withdrawn");
    assert_eq!(home.used(home.recipient).await, 0);

    let offer = home.offers(&[("a.txt", TEN)]).await;
    let (call, inbox) = (home.accepts(offer).await, FolderPath::parse(INBOX).unwrap());
    let files = home.files();
    let Found::Open(own, open) = files.found(&call, &inbox).await.unwrap() else {
        panic!("it is open");
    };
    let mut charge = home.opus.blobs.charge(own, 20).await.unwrap();
    let into = (ScopeId::Shared(home.thread), ScopeId::Athanor(own));
    let copied = copies(&home.opus.blobs, &open.files, into, &mut charge).await;
    home.withdraw(offer).await.unwrap();
    let refused = files
        .received(&call, &inbox, copied.unwrap())
        .await
        .unwrap_err();
    assert_eq!(refused.reason.as_str(), "offer_withdrawn");
    drop(charge);
    assert!(home.receipts(offer).await.is_empty());
    assert_eq!(home.used(home.recipient).await, 0);
    assert!(!home.copied(ScopeId::Athanor(own), TEN).await);

    // The acceptance first: the withdrawal is refused, and the copy stands.
    let offer = home.offers(&[("a.txt", TEN)]).await;
    home.accept(offer).await.unwrap();
    let refused = home.withdraw(offer).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "offer_accepted");
    let expected = landed(&[(at(offer, "", "a.txt"), TEN)]);
    assert_eq!(home.everything(home.recipient).await, expected);
}

/// V1: "two acceptances of one offer", where the one that is behind finds
/// out before its copy, after it, and where there is room for one alone. It
/// is one person who asks twice, so whoever is behind is told what the other
/// is, and keeps no copy.
#[tokio::test]
async fn two_acceptances_of_one_offer_are_one() {
    let home = home();
    let offer = home.offers(&[("a.txt", TEN)]).await;
    let slow = home.rooms.holds_next();
    let faster = async {
        slow.came.await.unwrap();
        let landed = home.accept(offer).await;
        slow.go.send(()).unwrap();
        landed
    };
    let (behind, first) = tokio::join!(home.accept(offer), faster);
    let one = landed(&[(at(offer, "", "a.txt"), TEN)]);
    assert_eq!(first.unwrap()[0].path, Some(at(offer, "", "a.txt")));
    assert_eq!(behind.unwrap()[0].path, Some(at(offer, "", "a.txt")));
    assert_eq!(home.everything(home.recipient).await, one);
    assert_eq!(home.used(home.recipient).await, 10);

    let offer = home.offers(&[("b.txt", b"another")]).await;
    let (call, inbox) = (home.accepts(offer).await, FolderPath::parse(INBOX).unwrap());
    let files = home.files();
    let Found::Open(own, open) = files.found(&call, &inbox).await.unwrap() else {
        panic!("it is open");
    };
    let mut charge = home.opus.blobs.charge(own, 14).await.unwrap();
    let into = (ScopeId::Shared(home.thread), ScopeId::Athanor(own));
    let copied = copies(&home.opus.blobs, &open.files, into, &mut charge).await;
    home.accept(offer).await.unwrap();
    files
        .received(&call, &inbox, copied.unwrap())
        .await
        .unwrap();
    drop(charge);
    assert_eq!(home.receipts(offer).await.len(), 1);
    assert_eq!(home.everything(home.recipient).await.len(), 2);
    assert_eq!(home.used(home.recipient).await, 17);

    // Both are charged for at once, so there is room for one of them. The
    // other's refusal takes nothing from it.
    let offer = home.offers(&[("c.txt", TEN)]).await;
    home.rooms.at(home.recipient, 17 + 20 + 19);
    let (call, inbox) = (home.accepts(offer).await, FolderPath::parse(INBOX).unwrap());
    let charge = home.opus.blobs.charge(own, 20).await.unwrap();
    let refused = home.accept(offer).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "storage_quota_reached");
    drop(charge);
    files.take(&call, &inbox).await.unwrap();
    assert_eq!(home.used(home.recipient).await, 27);
}

/// V1: "the sender's athanor purged after the commit: the receipt and its
/// custody publish". Nobody who leaves takes with them what was accepted.
#[tokio::test]
async fn what_was_accepted_lands_though_its_sender_is_gone() {
    let home = home();
    let offer = home.offers(&[("a.txt", TEN)]).await;
    let whose = home.left_once_taken(offer).await;
    home.rights.unseat(home.sender, home.thread);
    home.rights.deny(home.sender);
    home.clock.advance_ms(CLAIM_MS);
    home.files().sweep().await.unwrap();
    let expected = landed(&[(at(offer, "", "a.txt"), TEN)]);
    assert_eq!(home.everything(home.recipient).await, expected);
    home.is_over(offer, whose).await;
}

/// What a person's transfers go on as opens their rows while there is one
/// of theirs to see to, and to nobody it is not.
#[tokio::test]
async fn a_transfer_is_entered_as_its_own_person_s_and_only_while_it_is_open() {
    let home = home();
    let offer = home.offers(&[("a.txt", TEN)]).await;
    let whose = home.left_once_taken(offer).await;
    let enters = async |whose: Transfers| {
        let sanctum = home.opus.sanctum.clone();
        let entered = home.opus.sanctum.store().read(move |tx| {
            let grant = whose.enter(&sanctum, tx)?;
            Ok::<_, Refusal>(tx.athanor(&grant).scope())
        });
        entered.await
    };
    let own = ScopeId::Athanor(athanor_of(home.recipient));
    assert_eq!(enters(whose).await, Ok(own));
    let next = whose.attempt.next().unwrap();
    for another in [
        Transfers {
            person: home.sender,
            ..whose
        },
        Transfers {
            attempt: next,
            ..whose
        },
    ] {
        let refused = enters(another).await.unwrap_err();
        assert_eq!(refused.class, Class::Stale);
    }
    home.files().land(whose, offer).await.unwrap();
    assert_eq!(enters(whose).await.unwrap_err().class, Class::Stale);
    // Another offer opens it again.
    let offer = home.offers(&[("b.txt", TEN)]).await;
    assert_eq!(home.left_once_taken(offer).await, whose);
    assert_eq!(enters(whose).await, Ok(own));
    // Of someone the home lets in no more nothing is entered.
    home.rights.deny(home.recipient);
    assert!(enters(whose).await.is_err());
    home.clock.advance_ms(CLAIM_MS);
    home.files().sweep().await.unwrap();
    assert_eq!(home.ways(offer).await, [(ReceiptState::Received, 1)]);
}
