// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What ends an offer that its two people did not, and what a turn may offer
//! for its person.

use arca::testkit::delivered;
use arca::{OutboxRecord, StoreError};
use prima::Revision;
use sanctum::RawCall;
use sanctum::ops::system::Verdict;
use sanctum::ops::{SystemSettle, SystemSettleArgs};
use sanctum::testing::by_device;

use super::*;
use crate::files::home::{Home, home, live_home};
use crate::ops::{FileOfferArgs, FileOffersArgs};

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
    /// theirs.
    async fn hears(&self, person: PersonId, seated: bool) -> Result<Reaction, Refusal> {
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
                source_revision: Revision(1),
                payload: serde_json::to_value(said).map_err(|_| StoreError::Internal)?,
            };
            let record = delivered(tx, Some(ScopeId::Shared(thread)), record);
            consumer.react(tx, &record)
        });
        reacted.await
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
    let offer = home.files().offer(call).await.unwrap().made().id;

    let reaches = async |who| {
        let (thread, id) = (home.thread, offer.to_string());
        let reached = home.opus.sanctum.store().write(Lane::Control, move |tx| {
            let rows = tx.shared(&arca::testkit::seated(tx, thread, who));
            let found = find(&rows, offer).is_ok();
            let all = [("offer_id", Value::Text("p")), ("most", stored(500))];
            let listed: Vec<Offer> = rows.many(OFFERS, all)?;
            let open: Vec<Between> = rows.many(OPEN_OFFERS, ())?;
            let key = [("call_key", Value::Text("k1"))];
            let under: Option<Made> = rows.one(OFFERED_UNDER, key)?;
            // It is asked to end as it is, which changes nothing of it.
            let same = [
                ("state", Value::Text(OfferState::Offered.name())),
                ("offer_id", Value::Text(&id)),
            ];
            let ended = rows.run(END_OFFER, same).map_or(0, |ended| ended.0);
            Err::<(), _>(Undone::Reached(
                found,
                listed.len(),
                open.len(),
                under.is_some(),
                ended,
            ))
        });
        reached.await.unwrap_err()
    };
    assert_eq!(
        reaches(home.sender).await,
        Undone::Reached(true, 1, 1, true, 1)
    );
    assert_eq!(
        reaches(home.recipient).await,
        Undone::Reached(true, 1, 1, false, 1)
    );
    assert_eq!(
        reaches(home.other).await,
        Undone::Reached(false, 0, 0, false, 0)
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
    Reached(bool, usize, usize, bool, u64),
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
        home.rights.unseat(home.other, home.thread);
        for (person, seated) in [(home.other, false), (home.sender, true)] {
            let heard = home.hears(person, seated).await;
            assert_eq!(heard, Ok(Reaction::Done));
        }
        assert_eq!(home.kept(home.recipient).await, [(offer, Offered)]);

        let (goes, stays) = if by_sender {
            (home.sender, home.recipient)
        } else {
            (home.recipient, home.sender)
        };
        home.rights.unseat(goes, home.thread);
        // It is over for whoever looks, before anything has ended it.
        assert_eq!(home.told(stays).await, Ended);
        assert_eq!(home.kept(stays).await, [(offer, Offered)]);
        assert_eq!(home.hears(goes, false).await, Ok(Reaction::Done));
        assert_eq!(home.kept(stays).await, [(offer, Ended)]);
        // Its copies are gone, and so is what its sender paid for them.
        let thread = ScopeId::Shared(home.thread);
        assert_eq!(home.used(home.sender).await, 11);
        assert!(!home.copied(thread, TEN).await && !home.copied(thread, b"b").await);
        // Seated again, they find it ended.
        home.rights.seat_again(goes, home.thread);
        assert_eq!(home.told(stays).await, Ended);
        assert_eq!(home.hears(goes, false).await, Ok(Reaction::Done));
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
    home.rights.unseat(home.recipient, home.thread);
    let left = home.recipient;
    let open = async || {
        let kept = home.kept(home.sender).await.into_iter();
        kept.filter(|(_, state)| *state == OfferState::Offered)
            .count()
    };
    assert_eq!(home.hears(left, false).await, Ok(Reaction::More));
    assert_eq!(open().await, 1);
    assert_eq!(home.hears(left, false).await, Ok(Reaction::Done));
    assert_eq!(open().await, 0);
}

/// Once nobody sits in a thread, whoever left it ends what they had offered
/// there, and no one else does. Its copies are gone and its sender is paid
/// back then, and whoever sits there again finds it ended.
#[tokio::test]
async fn what_was_offered_in_a_thread_nobody_sits_in_ends_as_its_senders() {
    use OfferState::{Ended, Offered};
    let home = home();
    let offer = home.offers(&[("a.txt", TEN), ("b.txt", b"b")]).await;
    let all = [home.sender, home.recipient, home.other];
    for who in all {
        home.rights.unseat(who, home.thread);
    }
    for (person, seated) in [
        (home.other, false),
        (home.recipient, false),
        (home.sender, true),
    ] {
        assert_eq!(home.hears(person, seated).await, Ok(Reaction::Done));
        assert_eq!(home.kept(home.sender).await, [(offer, Offered)]);
    }
    assert_eq!(home.used(home.sender).await, 22);
    assert_eq!(home.hears(home.sender, false).await, Ok(Reaction::Done));
    assert_eq!(home.kept(home.sender).await, [(offer, Ended)]);
    assert_eq!(home.used(home.sender).await, 11);
    let thread = ScopeId::Shared(home.thread);
    assert!(!home.copied(thread, TEN).await && !home.copied(thread, b"b").await);
    // It is done with, and is not seen to again.
    home.files().sweep().await.unwrap();
    assert_eq!(home.hears(home.sender, false).await, Ok(Reaction::Done));
    for who in all {
        home.rights.seat_again(who, home.thread);
    }
    assert_eq!(home.told(home.recipient).await, Ended);
    assert_eq!(home.used(home.sender).await, 11);
}

#[tokio::test]
async fn what_was_offered_where_nobody_sits_is_ended_a_part_at_a_time() {
    let home = home();
    home.puts(home.sender, "data/a.txt", b"").await;
    for _ in 0..=ENDED_AT_ONCE {
        let call = home.offering(&by_device(home.sender), &["a.txt"]).await;
        home.files().offer(call).await.unwrap();
    }
    for who in [home.sender, home.recipient, home.other] {
        home.rights.unseat(who, home.thread);
    }
    let open = async || {
        let kept = home.kept(home.sender).await.into_iter();
        kept.filter(|(_, state)| *state == OfferState::Offered)
            .count()
    };
    assert_eq!(home.hears(home.sender, false).await, Ok(Reaction::More));
    assert_eq!(open().await, 1);
    assert_eq!(home.hears(home.sender, false).await, Ok(Reaction::Done));
    assert_eq!(open().await, 0);
}

/// Nobody but its person reads in an athanor, so what a turn takes from it to
/// a thread is always wider than who sits there. It offers what its person
/// was shown and allowed, once, and nothing else.
#[tokio::test]
async fn a_turn_offers_what_its_person_allowed_and_a_person_asks_nobody() {
    let home = live_home().await;
    let caller = home.turn(home.sender);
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
    let caller = home.turn(home.sender);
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
    let caller = home.turn(home.sender);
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
    let caller = home.turn(home.sender);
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
        let (caller, files) = (home.turn(home.sender), home.files());
        home.puts(home.sender, "data/a.txt", TEN).await;
        // There is room for the file and one copy, beside any other offer's.
        home.rooms.at(home.sender, if used_up { 30 } else { 20 });
        let offering = async || home.offering(&caller, &["a.txt"]).await;
        let card = files.offer(offering().await).await.unwrap().asked();
        home.settles(card, Verdict::AllowOnce).await;

        let call = Arc::new(offering().await);
        let paths = Arc::new(vec![FilePath::parse("data/a.txt").unwrap()]);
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
    let caller = home.turn(home.sender);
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

/// A card holds as many lines as there may be files with the longest names.
#[test]
fn every_file_offered_is_shown_on_the_card_and_whom_it_is_to() {
    let to = PersonId::mint(1, [2; 10]);
    let offered = |name: String| Offered {
        name,
        size: 1,
        digest: Digest::of(b"x"),
        drew_on: ScopeSet::new(),
    };
    let files: Vec<_> = (10..42)
        .map(|n| offered(format!("{n}{}", "é".repeat(120))))
        .collect();
    let facts = shown(to, &files);
    assert_eq!(
        (facts[0].label.as_str(), &facts[0].value),
        ("To", &to.to_string())
    );
    assert!(facts[1..].iter().all(|fact| fact.untrusted));
    assert!(facts.iter().all(|fact| fact.value.chars().count() <= 512));
    assert!(facts.len() <= 12, "{}", facts.len());
    let said: Vec<_> = facts[1..]
        .iter()
        .flat_map(|fact| fact.value.split(", "))
        .collect();
    let names: Vec<_> = files.iter().map(|file| file.name.as_str()).collect();
    assert_eq!(said, names);
}

/// Whoever is given a seat after a yes reads what nobody allowed them to.
#[test]
fn the_same_files_for_other_readers_are_another_question() {
    let (one, other) = (Digest::of(b"1"), Digest::of(b"2"));
    let asked = question(one, Revision(1));
    assert_eq!(asked, question(one, Revision(1)));
    for another in [question(one, Revision(2)), question(other, Revision(1))] {
        assert_ne!(another, asked);
    }
}
