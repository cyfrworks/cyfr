// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What ends an offer that its two people did not, and what a turn may offer
//! for its person.

use std::collections::{BTreeMap, BTreeSet};

use arca::testkit::delivered;
use arca::{OutboxRecord, StoreError};
use prima::Revision;
use sanctum::ops::system::Verdict;
use sanctum::ops::{SystemSettle, SystemSettleArgs};
use sanctum::testing::{athanor_of, by_device};
use sanctum::{Caller, RawCall};

use super::*;
use crate::files::home::{Home, home, live_home};
use crate::ops::{FileHandlers, FileOfferArgs, FileOffersArgs, FileWithdrawArgs};

impl Offering {
    /// What nobody was asked about.
    pub(in crate::files) fn made(self) -> Made {
        match self {
            Self::Made(made) => made,
            Self::Asked(card) => panic!("{card} is asked"),
        }
    }

    /// The card its person is asked on.
    fn asked(self) -> CardId {
        match self {
            Self::Asked(card) => card,
            Self::Made(made) => panic!("{made:?} was offered with nobody asked"),
        }
    }
}

impl Home {
    /// Tells Opus that `person` was given a seat in the thread, or lost
    /// theirs, which was at `at` from then on.
    async fn hears(
        &self,
        (person, at): (PersonId, Revision),
        seated: bool,
    ) -> Result<Reaction, Refusal> {
        let (consumer, thread) = (LostSeats(self.opus.sanctum.clone()), self.thread);
        let reacted = self.opus.sanctum.store().write(Lane::Control, move |tx| {
            let said = SeatChanged {
                thread,
                person,
                seated,
            };
            let record = OutboxRecord {
                kind: SEAT_CHANGED,
                source_id: thread.to_string(),
                source_revision: at,
                payload: serde_json::to_value(said).map_err(|_| StoreError::Internal)?,
            };
            let record = delivered(tx, Some(ScopeId::Shared(thread)), record);
            consumer.react(tx, &record)
        });
        reacted.await
    }

    /// `person` leaves the thread, which nobody has seen to yet.
    fn leaves(&self, person: PersonId) -> (PersonId, Revision) {
        (person, self.rights.unseat(person, self.thread))
    }

    /// How many offers the sender's rows say are open.
    async fn open(&self) -> usize {
        let kept = self.kept(self.sender).await.into_iter();
        kept.filter(|(_, state)| *state == OfferState::Offered)
            .count()
    }

    /// Each offer `who` sees, and how its row says it stands: what a reader
    /// is told goes by who sits there now, and this does not.
    async fn kept(&self, who: PersonId) -> Vec<(OfferId, OfferState)> {
        let thread = self.thread;
        let read = self.opus.sanctum.store().read(move |tx| {
            let seat = arca::testkit::seated(tx, thread, who);
            let all = [("offer_id", Value::Text("p")), ("most", stored(500))];
            Ok::<_, StoreError>(whole(tx.shared(&seat).many(OFFERS, all)?))
        });
        let offers = read.await.unwrap().into_iter();
        offers.map(|offer| (offer.id, offer.state)).collect()
    }

    /// The sender says so to the card they were asked on.
    async fn settles(&self, card: CardId, verdict: Verdict) {
        let settles = SystemSettleArgs {
            card,
            revision: 0,
            verdict,
            signed: None,
        };
        let call = self.call::<SystemSettle>(self.sender, &settles).await;
        self.opus.sanctum.cards().settle(call).await.unwrap();
    }

    /// How `who` is told that the last offer they see stands.
    async fn told(&self, who: PersonId) -> OfferState {
        let args = FileOffersArgs {
            thread: self.thread,
            before: None,
        };
        let call = self.call::<FileOffers>(who, &args).await;
        self.files().offers(call, 1).await.unwrap()[0].state
    }
}

const TEN: &[u8] = b"ten bytes.";

/// Whoever else sits in the thread is there for its messages. No statement
/// about offers finds one of other people's by their seat, or changes one.
#[tokio::test]
async fn an_offer_is_reached_by_the_seats_of_its_two_people_alone() {
    let home = home();
    home.puts(home.sender, "data/a.txt", TEN).await;
    let caller = by_device(home.sender);
    let mut raw = RawCall::of(&FileOfferArgs {
        thread: home.thread,
        to: home.recipient,
        files: vec!["data/a.txt".to_owned()],
    })
    .unwrap();
    raw.idem = Some("k1".to_owned());
    let gate = home.opus.sanctum.gate();
    let call = gate.admit::<FileOffer>(&caller, raw).await.unwrap();
    let key = call.key().unwrap().key().to_owned();
    let offer = home.files().offer(call).await.unwrap().made().id;

    let reaches = async |who| {
        let (thread, id, key) = (home.thread, offer.to_string(), key.clone());
        let reached = home.opus.sanctum.store().write(Lane::Control, move |tx| {
            let rows = tx.shared(&arca::testkit::seated(tx, thread, who));
            let found = find(&rows, offer).is_ok();
            let all = [("offer_id", Value::Text("p")), ("most", stored(500))];
            let listed: Vec<Offer> = rows.many(OFFERS, all)?;
            let key = [("call_key", Value::Text(&key))];
            let under: Option<Made> = rows.one(OFFERED_UNDER, key)?;
            // It is ended by neither: none of this is kept.
            let over = OfferState::Withdrawn.name();
            let ended = rows.end(END_OFFER, &id, over).map_or(0, |ended| ended.0);
            Err::<(), _>(Undone::Reached(found, listed.len(), under.is_some(), ended))
        });
        reached.await.unwrap_err()
    };
    assert_eq!(
        reaches(home.sender).await,
        Undone::Reached(true, 1, true, 1)
    );
    assert_eq!(
        reaches(home.recipient).await,
        Undone::Reached(true, 1, false, 1)
    );
    assert_eq!(
        reaches(home.other).await,
        Undone::Reached(false, 0, false, 0)
    );
    assert_eq!(
        home.kept(home.recipient).await,
        [(offer, OfferState::Offered)]
    );
}

/// What one seat finds of an offer by each statement there is, and how many
/// rows of it one that ends it changes. It is answered as a failure, so that
/// nothing of it is kept.
#[derive(Debug, PartialEq, Eq)]
enum Undone {
    Reached(bool, usize, bool, u64),
    Failed(StoreError),
}

impl From<StoreError> for Undone {
    fn from(why: StoreError) -> Self {
        Self::Failed(why)
    }
}

#[tokio::test]
async fn an_offer_ends_once_one_of_its_two_has_left_and_not_for_anyone_else() {
    use OfferState::{Ended, Offered};
    for by_sender in [true, false] {
        let home = home();
        let offer = home.offers(&[("a.txt", TEN), ("b.txt", b"b")]).await;
        assert_eq!(home.used(home.sender).await, 22);
        // Someone else goes, and someone is given a seat.
        let (other, at) = home.leaves(home.other);
        for (person, seated) in [(other, false), (home.sender, true)] {
            let heard = home.hears((person, at), seated).await;
            assert_eq!(heard, Ok(Reaction::Done));
        }
        assert_eq!(home.kept(home.recipient).await, [(offer, Offered)]);

        let (goes, stays) = if by_sender {
            (home.sender, home.recipient)
        } else {
            (home.recipient, home.sender)
        };
        let left = home.leaves(goes);
        // It is over for whoever looks, before anything has ended it.
        assert_eq!(home.told(stays).await, Ended);
        assert_eq!(home.kept(stays).await, [(offer, Offered)]);
        assert_eq!(home.hears(left, false).await, Ok(Reaction::Done));
        assert_eq!(home.kept(stays).await, [(offer, Ended)]);
        // Its copies are gone, and so is what its sender paid for them.
        let thread = ScopeId::Shared(home.thread);
        assert_eq!(home.used(home.sender).await, 11);
        assert!(!home.copied(thread, TEN).await && !home.copied(thread, b"b").await);
        // Seated again, they find it ended.
        home.rights.seat_again(goes, home.thread);
        assert_eq!(home.told(stays).await, Ended);
        assert_eq!(home.hears(left, false).await, Ok(Reaction::Done));
        assert_eq!(home.used(home.sender).await, 11);
    }
}

#[tokio::test]
async fn whoever_leaves_many_offers_behind_has_them_ended_a_part_at_a_time() {
    let home = home();
    home.puts(home.sender, "data/a.txt", b"").await;
    for _ in 0..=ENDED_AT_ONCE {
        let call = home.offering(&by_device(home.sender), &["a.txt"]).await;
        home.files().offer(call).await.unwrap();
    }
    let left = home.leaves(home.recipient);
    assert_eq!(home.hears(left, false).await, Ok(Reaction::More));
    assert_eq!(home.open().await, 1);
    assert_eq!(home.hears(left, false).await, Ok(Reaction::Done));
    assert_eq!(home.open().await, 0);
}

/// The two may both have left before anybody saw to either, while someone
/// else sits there still or has left as well. Whichever is heard of first
/// ends what was between them, and its sender is paid back then.
#[tokio::test]
async fn whichever_of_the_two_is_heard_of_first_ends_it_whoever_else_sits_there() {
    use OfferState::{Ended, Offered};
    for (is_sender, other_stays) in [(true, true), (true, false), (false, true), (false, false)] {
        let home = home();
        let offer = home.offers(&[("a.txt", TEN), ("b.txt", b"b")]).await;
        let gone = [home.leaves(home.sender), home.leaves(home.recipient)];
        if !other_stays {
            let other = home.leaves(home.other);
            assert_eq!(home.hears(other, false).await, Ok(Reaction::Done));
        }
        assert_eq!(home.kept(home.sender).await, [(offer, Offered)]);
        assert_eq!(home.used(home.sender).await, 22);
        let [sender, recipient] = gone;
        let first = if is_sender { sender } else { recipient };
        assert_eq!(home.hears(first, false).await, Ok(Reaction::Done));
        assert_eq!(home.kept(home.sender).await, [(offer, Ended)]);
        assert_eq!(home.used(home.sender).await, 11);
        let thread = ScopeId::Shared(home.thread);
        assert!(!home.copied(thread, TEN).await && !home.copied(thread, b"b").await);
        // It is done with, and is not seen to again.
        home.files().sweep().await.unwrap();
        for left in gone {
            assert_eq!(home.hears(left, false).await, Ok(Reaction::Done));
        }
        for who in [home.sender, home.recipient] {
            home.rights.seat_again(who, home.thread);
        }
        assert_eq!(home.told(home.recipient).await, Ended);
        assert_eq!(home.used(home.sender).await, 11);
    }
}

/// Whoever left and is back sits there anew, in the very instant they left or
/// later. What was offered before is over from then on, before anybody saw
/// to it, and what is offered since is not ended with it.
#[tokio::test]
async fn an_offer_is_of_the_seats_its_two_had_and_of_no_later_ones() {
    use OfferState::{Ended, Offered};
    for by_sender in [true, false] {
        let home = home();
        let before = home.offers(&[("a.txt", TEN)]).await;
        let (goes, stays) = if by_sender {
            (home.sender, home.recipient)
        } else {
            (home.recipient, home.sender)
        };
        let left = home.leaves(goes);
        home.rights.seat_again(goes, home.thread);
        for who in [goes, stays] {
            assert_eq!(home.told(who).await, Ended);
        }
        // Its row says so once it is heard of, and that of the next does not.
        let since = home.offers(&[("b.txt", b"b")]).await;
        assert_eq!(home.used(home.sender).await, 22);
        let kept = async || BTreeMap::from_iter(home.kept(stays).await);
        assert_eq!(kept().await, [(since, Offered), (before, Offered)].into());
        assert_eq!(home.hears(left, false).await, Ok(Reaction::Done));
        assert_eq!(kept().await, [(since, Offered), (before, Ended)].into());
        assert_eq!(home.used(home.sender).await, 12);
        // Someone else who leaves ends nothing between the two.
        let other = home.leaves(home.other);
        assert_eq!(home.hears(other, false).await, Ok(Reaction::Done));
        assert_eq!(kept().await, [(since, Offered), (before, Ended)].into());
    }
}

/// An offer whose time came ends as its sender's, who may sit there no more
/// and be let in nowhere, and pays them back.
#[tokio::test]
async fn an_offer_whose_time_came_needs_nobodys_seat() {
    let home = home();
    let offer = home.offers(&[("a.txt", TEN)]).await;
    for who in [home.sender, home.recipient, home.other] {
        home.leaves(who);
    }
    home.clock.advance_ms(OPEN_MS - 1);
    home.files().sweep().await.unwrap();
    assert_eq!(home.kept(home.sender).await, [(offer, OfferState::Offered)]);
    home.clock.advance_ms(1);
    home.files().sweep().await.unwrap();
    assert_eq!(home.kept(home.sender).await, [(offer, OfferState::Ended)]);
    assert_eq!(home.used(home.sender).await, 10);
}

/// Nobody but its person reads in an athanor, so what a turn takes from it to
/// a thread is always wider than who sits there. It offers what its person
/// was shown and allowed, once, and nothing else.
#[tokio::test]
async fn a_turn_offers_what_its_person_allowed_and_a_person_asks_nobody() {
    let home = live_home().await;
    let caller = home.turn_beside(home.sender, Some(home.thread));
    home.puts(home.sender, "data/a.txt", TEN).await;
    let offer = async || {
        let call = home.offering(&caller, &["a.txt"]).await;
        home.files().offer(call).await
    };
    let asked = |came: Result<Offering, Refusal>| came.unwrap().asked();
    let card = asked(offer().await);
    assert_eq!(asked(offer().await), card, "it is the same question");
    assert!(home.kept(home.recipient).await.is_empty());
    assert_eq!(home.used(home.sender).await, 10);

    // Its person is asked about exactly this, and says yes.
    home.settles(card, Verdict::AllowOnce).await;

    // Another file by the same name is not what was allowed, and what they
    // said no to is not asked about again.
    home.puts(home.sender, "data/a.txt", b"something else")
        .await;
    let other = asked(offer().await);
    assert_ne!(other, card);
    home.settles(other, Verdict::Deny).await;
    let denied = offer().await.unwrap_err();
    assert_eq!(denied.class, Class::Forbidden);
    home.puts(home.sender, "data/a.txt", TEN).await;
    let made = offer().await.unwrap().made();
    let kept = home.kept(home.recipient).await;
    assert_eq!(kept, [(made.id, OfferState::Offered)]);

    // They allowed it once, and are asked about the same again. What they
    // said no to stays so.
    let again = asked(offer().await);
    assert!(![card, other].contains(&again));
    assert_eq!(asked(offer().await), again);
    home.puts(home.sender, "data/a.txt", b"something else")
        .await;
    assert_eq!(offer().await.unwrap_err(), denied);
    assert_eq!(home.kept(home.recipient).await.len(), 1);

    // A person chose to, and nobody is asked.
    let call = home.offering(&by_device(home.sender), &["a.txt"]).await;
    home.files().offer(call).await.unwrap();
    assert_eq!(home.kept(home.recipient).await.len(), 2);
}

/// Nothing is copied and nobody pays before its person has answered, however
/// often it is offered meanwhile. What they allowed finds the room there was.
#[tokio::test]
async fn an_offer_that_waits_for_its_answer_costs_nothing_and_is_charged_once_it_is_made() {
    let home = live_home().await;
    let caller = home.turn_beside(home.sender, Some(home.thread));
    home.puts(home.sender, "data/a.txt", b"12345").await;
    home.puts(home.sender, "data/b.txt", b"67890").await;
    // There is room for what is there, and for a copy of each.
    home.rooms.at(home.sender, 20);
    let offer = async || {
        let call = home.offering(&caller, &["a.txt", "b.txt"]).await;
        home.files().offer(call).await
    };
    let card = offer().await.unwrap().asked();
    for _ in 0..3 {
        assert_eq!(home.charged(home.sender).await, 10);
        assert_eq!(offer().await.unwrap().asked(), card);
    }
    home.settles(card, Verdict::AllowOnce).await;
    let before = home.rooms.asked();
    let made = offer().await.unwrap().made();
    assert_eq!(home.rooms.asked(), before + 1, "both are charged at once");
    assert_eq!(home.charged(home.sender).await, 20);
    let kept = home.kept(home.recipient).await;
    assert_eq!(kept, [(made.id, OfferState::Offered)]);
}

/// Nobody is asked about what could not be made. Where the room is gone once
/// they said yes, that is what is said, and their yes is there still.
#[tokio::test]
async fn an_offer_without_room_asks_nobody_and_uses_no_yes_up() {
    let home = live_home().await;
    let caller = home.turn_beside(home.sender, Some(home.thread));
    home.puts(home.sender, "data/a.txt", TEN).await;
    let offer = async |most: u64| {
        home.rooms.at(home.sender, most);
        let call = home.offering(&caller, &["a.txt"]).await;
        home.files().offer(call).await
    };
    let full = |came: Result<Offering, Refusal>| {
        let why = came.expect_err("there is no room for the copy");
        assert_eq!(why.reason.as_str(), "storage_quota_reached");
    };
    full(offer(19).await);
    let card = offer(20).await.unwrap().asked();
    home.settles(card, Verdict::AllowOnce).await;
    for _ in 0..2 {
        full(offer(19).await);
    }
    offer(20).await.unwrap().made();
    // It was for one offer.
    assert_ne!(offer(30).await.unwrap().asked(), card);
}

/// A file that is written again between being looked at and being copied is
/// another one: its person is asked about that, and what they allowed waits
/// for what it was given for.
#[tokio::test]
async fn what_is_offered_is_what_was_allowed_and_not_what_became_of_it() {
    let home = live_home().await;
    let caller = home.turn_beside(home.sender, Some(home.thread));
    home.puts(home.sender, "data/a.txt", TEN).await;
    let offer = async || {
        let call = home.offering(&caller, &["a.txt"]).await;
        home.files().offer(call).await.unwrap()
    };
    let card = offer().await.asked();
    home.settles(card, Verdict::AllowOnce).await;
    let slow = home.rooms.holds_next();
    let changes = async {
        slow.came.await.unwrap();
        home.puts(home.sender, "data/a.txt", b"something else")
            .await;
        slow.go.send(()).unwrap();
    };
    let (came, ()) = tokio::join!(offer(), changes);
    assert_ne!(came.asked(), card);
    assert!(home.kept(home.recipient).await.is_empty());
    assert_eq!(home.charged(home.sender).await, 14);
    home.puts(home.sender, "data/a.txt", TEN).await;
    offer().await.made();
}

/// It is decided by the transaction that makes the offer, whatever was so
/// when its files were copied: another offer used the yes up, or somebody
/// was given a seat.
#[tokio::test]
async fn an_offer_is_decided_again_as_it_is_made() {
    for used_up in [true, false] {
        let home = live_home().await;
        let (caller, files) = (
            home.turn_beside(home.sender, Some(home.thread)),
            home.files(),
        );
        home.puts(home.sender, "data/a.txt", TEN).await;
        // There is room for the file and one copy, beside any other offer's.
        home.rooms.at(home.sender, if used_up { 30 } else { 20 });
        let offering = async || home.offering(&caller, &["a.txt"]).await;
        let card = files.offer(offering().await).await.unwrap().asked();
        home.settles(card, Verdict::AllowOnce).await;

        let call = Arc::new(offering().await);
        let paths = Arc::new(Ok(vec![FilePath::parse("data/a.txt").unwrap()]));
        let (own, looked) = files.looked_at(&call, &paths).await.unwrap();
        let looked = Arc::new(looked);
        assert_eq!(files.asks(&call, &looked).await, Ok(None));
        let mut charge = home.opus.blobs.charge(own, 10).await.unwrap();
        let into = (ScopeId::Athanor(own), ScopeId::Shared(home.thread));
        let copied = copies(&home.opus.blobs, &looked, into, &mut charge).await;
        if used_up {
            files.offer(offering().await).await.unwrap().made();
        } else {
            let two = [home.sender, home.recipient];
            sanctum::testing::sits(&home.opus.sanctum, home.thread, &two).await;
            let all = [home.sender, home.recipient, home.other];
            sanctum::testing::sits(&home.opus.sanctum, home.thread, &all).await;
        }
        let made = files.makes(&call, looked, copied.unwrap()).await;
        let again = made.unwrap().asked();
        assert_ne!(again, card);
        let kept = home.kept(home.recipient).await;
        assert_eq!(kept.len(), usize::from(used_up));
        // The copies that came to nothing cost nothing from here on, and the
        // next offer finds their room though nobody has collected them.
        let charged = home.charged(home.sender).await;
        assert_eq!(charged, if used_up { 20 } else { 10 });
        home.settles(again, Verdict::AllowOnce).await;
        files.offer(offering().await).await.unwrap().made();
        assert_eq!(home.kept(home.recipient).await.len(), kept.len() + 1);
    }
}

/// A yes for good is to what draws on the same. A file that a run wrote from
/// another thread draws on more, and is asked about anew.
#[tokio::test]
async fn a_yes_for_good_covers_no_file_that_was_written_from_elsewhere() {
    let home = live_home().await;
    let caller = home.turn_beside(home.sender, Some(home.thread));
    let elsewhere = ScopeId::Shared(SharedThreadId::mint(1, [9; 10]));
    for name in ["data/a.txt", "data/b.txt"] {
        home.puts(home.sender, name, TEN).await;
    }
    let from = ScopeSet::from_iter([elsewhere]);
    home.puts_from(home.sender, "data/c.txt", TEN, from).await;
    let offer = async |name: &str| {
        let call = home.offering(&caller, &[name]).await;
        home.files().offer(call).await.unwrap()
    };
    let card = offer("a.txt").await.asked();
    home.settles(card, Verdict::AllowAlways).await;
    for name in ["a.txt", "b.txt"] {
        assert!(matches!(offer(name).await, Offering::Made(_)), "{name}");
    }
    assert!(matches!(offer("c.txt").await, Offering::Asked(_)));
}

/// Which files a turn offers says something of what it had read, whatever is
/// in them. So a yes for good that was given before it read elsewhere is none
/// to that, and what it offered is told with all of it, to its sender alone.
#[tokio::test]
async fn a_turn_that_has_read_elsewhere_is_asked_about_before_it_offers_anything() {
    let home = live_home().await;
    let own = ScopeId::Athanor(athanor_of(home.sender));
    let elsewhere = ScopeId::Shared(SharedThreadId::mint(1, [9; 10]));
    let caller = home.turn_beside(home.sender, Some(home.thread));
    home.puts(home.sender, "data/a.txt", TEN).await;
    let offer = async || {
        let call = home.offering(&caller, &["a.txt"]).await;
        home.files().offer(call).await.unwrap()
    };
    let card = offer().await.asked();
    home.settles(card, Verdict::AllowAlways).await;
    offer().await.made();

    home.turn_reads(home.sender, &ScopeSet::from_iter([elsewhere]));
    let wider = offer().await.asked();
    assert_ne!(wider, card);
    home.settles(wider, Verdict::AllowOnce).await;
    // It reads on before it uses that: what was allowed was less.
    let more = ScopeId::Shared(SharedThreadId::mint(1, [8; 10]));
    home.turn_reads(home.sender, &ScopeSet::from_iter([more]));
    let widest = offer().await.asked();
    assert_ne!(widest, wider);
    assert_eq!(offer().await.asked(), widest);
    home.settles(widest, Verdict::AllowOnce).await;
    let made = offer().await.made();

    let thread = home.thread;
    let drew_on = async |who: PersonId| {
        let found = home.opus.sanctum.store().read(move |tx| {
            let seat = arca::testkit::seated(tx, thread, who);
            find(&tx.shared(&seat), made.id)
        });
        drawn(&found.await.unwrap().files)
    };
    let all = ScopeSet::from_iter([own, elsewhere, more]);
    assert_eq!(drew_on(home.sender).await, all);
    assert_eq!(drew_on(home.recipient).await, ScopeSet::new());
}

/// A seat says that its person may be in a thread. A turn that they asked
/// elsewhere offers nothing there, takes nothing back, and is not told of an
/// offer that it made while it was: each as if there were no such thread.
#[tokio::test]
async fn a_turn_offers_and_takes_back_where_it_was_asked_and_nowhere_else() {
    let home = home();
    let (me, thread, to) = (home.sender, home.thread, home.recipient);
    home.puts(me, "data/a.txt", TEN).await;
    let answered = async |caller: &Caller, key: &str| {
        let args = FileOfferArgs {
            thread,
            to,
            files: vec!["data/a.txt".to_owned()],
        };
        let raw = RawCall {
            idem: Some(key.to_owned()),
            ..RawCall::of(&args).unwrap()
        };
        let (first, again) = (home.opus.clone(), home.opus.clone());
        let answered = home.opus.sanctum.gate().answer::<FileOffer>(
            caller,
            raw,
            move |call| Box::pin(async move { FileHandlers::offer(&first, call).await }),
            move |call| Box::pin(async move { FileHandlers::offer_repeat(&again, call).await }),
        );
        answered.await.map(|it| it.get().to_owned())
    };
    let offer = home.offers(&[("b.txt", TEN)]).await;
    let withdraws = async |caller: &Caller| {
        let args = FileWithdrawArgs { thread, offer };
        let call = home.call_as::<FileWithdraw>(caller, &args).await;
        home.files().withdraw(call).await
    };
    let names = async |caller: &Caller, files: &[&str]| {
        let files = files.iter().map(|it| (*it).to_owned()).collect();
        let args = FileOfferArgs { thread, to, files };
        let call = home.call_as::<FileOffer>(caller, &args).await;
        home.files().offer(call).await.unwrap_err()
    };
    let nothing = |class: Class, reason: &str, what: &str| {
        assert_eq!((class, reason), (Class::NotFound, "not_found"), "{what}");
    };

    let there = home.turn_beside(me, Some(thread));
    let made = answered(&there, "k").await.unwrap();
    assert_eq!(answered(&there, "k").await.unwrap(), made);
    let elsewhere = SharedThreadId::mint(1, [9; 10]);
    for beside in [None, Some(elsewhere)] {
        let turn = home.turn_beside(me, beside);
        for key in ["k", "another"] {
            let why = answered(&turn, key).await.unwrap_err();
            let why = why.refusal();
            nothing(why.class, why.reason.as_str(), key);
        }
        let why = withdraws(&turn).await.unwrap_err();
        nothing(why.class, why.reason.as_str(), "withdrawn");
        // Nor is it told what else its call lacks.
        for files in [&["data/a.txt", "data/b/a.txt"][..], &["no path"]] {
            let why = names(&turn, files).await;
            nothing(why.class, why.reason.as_str(), files[0]);
        }
    }
    for (files, reason) in [
        (&["data/a.txt", "data/b/a.txt"][..], "offer_names_alike"),
        (&["no path"], "file_path_invalid"),
    ] {
        let turn = home.turn_beside(me, Some(thread));
        assert_eq!(names(&turn, files).await.reason.as_str(), reason);
    }
    assert_eq!(home.open().await, 2);
    withdraws(&home.turn_beside(me, Some(thread)))
        .await
        .unwrap();
    assert_eq!(home.open().await, 1);
}

/// Each file stands on the card by itself, whole and as it is called, so that of
/// two with one name, or that read alike, it says which is offered.
#[tokio::test]
async fn every_file_offered_is_shown_whole_by_itself_and_whom_it_is_to() {
    let home = live_home().await;
    let caller = home.turn_beside(home.sender, Some(home.thread));
    let mut asked = BTreeSet::new();
    for (paths, shown) in [
        (&["report.md"][..], &["data/report.md"][..]),
        (&["re\u{3164}port.md"], &["data/re\\u{3164}port.md"]),
        // The same bytes by the same name, from elsewhere.
        (
            &["a, b/report.md", "c.md"],
            &["data/a, b/report.md", "data/c.md"],
        ),
        (&["d/report.md", "c.md"], &["data/d/report.md", "data/c.md"]),
    ] {
        for path in paths {
            home.puts(home.sender, &format!("data/{path}"), TEN).await;
        }
        let call = home.offering(&caller, paths).await;
        let id = home.files().offer(call).await.unwrap().asked();
        assert!(asked.insert(id), "{paths:?}");
        let cards = home.cards().await;
        let facts = &cards.iter().find(|it| it.card == id).unwrap().facts;
        let said = |label: &str| -> Vec<_> {
            let facts = facts
                .iter()
                .filter(|fact| fact.label.trim_end_matches(", continued") == label);
            facts.map(|fact| &*fact.value).collect()
        };
        assert_eq!(said("File"), shown);
        // Nobody here has a name, and nobody is said by a whole id.
        let [to] = said("To")[..] else {
            panic!("it is to one")
        };
        assert!(to.starts_with("Someone (…"), "{to}");
        assert!(
            home.recipient
                .to_string()
                .ends_with(&to["Someone (…".len()..to.len() - 1])
        );
        let [readers] = said("Read by")[..] else {
            panic!("they are said once")
        };
        assert!(
            readers.starts_with("You, ") && readers.contains(to),
            "{readers}"
        );
    }
    // More than a card has room for are offered in two goes.
    let many: Vec<_> = (0..32).map(|at| format!("{at}.txt")).collect();
    for name in &many {
        home.puts(home.sender, &format!("data/{name}"), TEN).await;
    }
    for (count, fits) in [(24, true), (32, false)] {
        let names: Vec<_> = many.iter().take(count).map(|name| &**name).collect();
        let call = home.offering(&caller, &names).await;
        let came = home.files().offer(call).await;
        assert_eq!(came.is_ok(), fits, "{count}");
        if let Err(why) = came {
            assert_eq!(why.reason.as_str(), "line_not_shown");
        }
    }
}

/// Whoever is given a seat after a yes reads what nobody allowed them to, and
/// what a turn has read since is nothing its person was asked about.
#[test]
fn the_same_files_for_other_readers_or_from_more_are_another_question() {
    let (one, other) = (Digest::of(b"1"), Digest::of(b"2"));
    let read = |n: u8| ScopeSet::from_iter([ScopeId::Shared(SharedThreadId::mint(1, [n; 10]))]);
    let asks = |offer, readers, from| question(offer, Revision(readers), &read(from)).unwrap();
    let asked = asks(one, 1, 1);
    assert_eq!(asked, asks(one, 1, 1));
    for another in [asks(one, 2, 1), asks(other, 1, 1), asks(one, 1, 2)] {
        assert_ne!(another, asked);
    }
}

/// A person's file is from nothing beside a folder that a run named which had
/// read elsewhere, whether that sorts before it or after: what they allowed for
/// good of their own holds for it.
#[tokio::test]
async fn a_file_beside_a_folder_named_from_elsewhere_is_offered_as_its_persons_own() {
    for theirs in ["alpha", "zulu"] {
        let home = live_home().await;
        let me = home.sender;
        let caller = home.turn_beside(me, Some(home.thread));
        let read = [
            ScopeId::Athanor(athanor_of(me)),
            ScopeId::Shared(SharedThreadId::mint(1, [9; 10])),
        ];
        let offer = async |name: &str| {
            let call = home.offering(&caller, &[name]).await;
            home.files().offer(call).await.unwrap()
        };
        home.puts(me, "data/notes/personal/base.txt", TEN).await;
        let card = offer("notes/personal/base.txt").await.asked();
        home.settles(card, Verdict::AllowAlways).await;
        offer("notes/personal/base.txt").await.made();
        let draft = format!("data/notes/{theirs}/draft.txt");
        home.puts_from(me, &draft, TEN, ScopeSet::from_iter(read))
            .await;
        home.puts(me, "data/notes/mine.txt", TEN).await;
        home.deletes(me, &draft).await;
        offer("notes/mine.txt").await.made();
    }
}

/// A file whose path takes two facts reads as one file, and never as the two that
/// its halves would be.
#[tokio::test]
async fn one_long_path_never_reads_as_two_files() {
    let home = live_home().await;
    let caller = home.turn_beside(home.sender, Some(home.thread));
    let first = format!(
        "{}/{}/{}",
        "a".repeat(200),
        "b".repeat(200),
        "c".repeat(105)
    );
    let long = format!("{first}data/notes.md");
    let mut shown = Vec::new();
    for names in [vec![&*long], vec![&*first, "notes.md"]] {
        for name in &names {
            home.puts(home.sender, &format!("data/{name}"), TEN).await;
        }
        let call = home.offering(&caller, &names).await;
        let id = home.files().offer(call).await.unwrap().asked();
        let cards = home.cards().await;
        let facts = cards.into_iter().find(|it| it.card == id).unwrap().facts;
        let of_files = facts.into_iter().filter(|it| it.label.starts_with("File"));
        shown.push(of_files.map(|it| (it.label, it.value)).collect::<Vec<_>>());
    }
    let labels = |at: usize| shown[at].iter().map(|it| &*it.0).collect::<Vec<_>>();
    assert_eq!(labels(0), ["File", "File, continued"]);
    assert_eq!(labels(1), ["File", "File"]);
    let values = |at: usize| shown[at].iter().map(|it| &*it.1).collect::<Vec<_>>();
    assert_eq!(values(0), values(1));
}
