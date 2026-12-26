// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What ends an offer that its two people did not, and what a turn may offer
//! for its person.

use arca::testkit::delivered;
use arca::{OutboxRecord, StoreError};
use prima::{Actor, Generation, Revision, TurnId};
use sanctum::cards::{Checked, Fact, Line, LineKind};
use sanctum::ops::system::Verdict;
use sanctum::ops::{SystemSettle, SystemSettleArgs};
use sanctum::testing::{athanor_of, by_device};
use sanctum::{Caller, Execution, RawCall, TurnClaim};

use super::*;
use crate::files::home::{Home, home, live_home};
use crate::ops::{FileOfferArgs, FileOffersArgs};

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
    let offer = home.files().offer(call).await.unwrap().id;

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

/// A step of a turn of the sender's, which is open.
fn turn(home: &Home) -> (Caller, Actor) {
    let (id, fence) = (TurnId::mint(1, [1; 10]), Generation::FIRST);
    home.turns
        .open(home.sender, Execution::Turn { turn: id, fence });
    let actor = Actor::Turn {
        id,
        person: home.sender,
    };
    let claim = TurnClaim::new(id, fence, home.sender, None);
    (Caller::Turn(claim), actor)
}

/// Nobody but its person reads in an athanor, so what a turn takes from it to
/// a thread is always wider than who sits there. It offers what its person
/// was shown and allowed, once, and nothing else.
#[tokio::test]
async fn a_turn_offers_what_its_person_allowed_and_a_person_asks_nobody() {
    let home = live_home().await;
    let (caller, by) = turn(&home);
    home.puts(home.sender, "data/a.txt", TEN).await;
    let offer = async || {
        let call = home.offering(&caller, &["a.txt"]).await;
        home.files().offer(call).await
    };
    let refused = |came: Result<Made, Refusal>| {
        let why = came.unwrap_err();
        assert_eq!(why.reason.as_str(), "offer_widens");
    };
    refused(offer().await);
    assert!(home.kept(home.recipient).await.is_empty());
    assert_eq!(home.used(home.sender).await, 10);

    // Its person is asked about exactly this, and says yes.
    let own = ScopeId::Athanor(athanor_of(home.sender));
    let file = |bytes: &[u8]| Offered {
        name: "a.txt".to_owned(),
        size: bytes.len() as u64,
        digest: Digest::of(bytes),
    };
    let digest = said(home.thread, home.recipient, &[file(TEN)]).unwrap();
    let words = Said {
        by,
        fence: Generation::FIRST,
        manifest: Digest::of(own.to_string().as_bytes()),
        read_scopes: ScopeSet::from_iter([own]),
        digest,
    };
    let (sanctum, thread, sender) = (home.opus.sanctum.clone(), home.thread, home.sender);
    let asked = home.opus.sanctum.store().write(Lane::Normal, move |tx| {
        let seat = arca::testkit::seated(tx, thread, sender);
        let Clearance::Wider(widening) = sanctum.flow().clear(&tx.shared(&seat), &words)? else {
            panic!("it is wider");
        };
        let line = Line {
            by,
            fence: Generation::FIRST,
            number: 1,
            manifest: words.manifest,
            entry: None,
            digest,
            kind: LineKind::Aloud { widening },
            facts: vec![Fact {
                label: "File".to_owned(),
                value: "a.txt".to_owned(),
                untrusted: true,
            }],
        };
        match sanctum.cards().check(tx, line)? {
            Checked::Asked(card) => Ok::<_, Refusal>(card),
            Checked::Allowed(_) | Checked::Refused(_) => panic!("its person is asked"),
        }
    });
    let settles = SystemSettleArgs {
        card: asked.await.unwrap(),
        revision: 0,
        verdict: Verdict::AllowOnce,
        signed: None,
    };
    let call = home.call::<SystemSettle>(home.sender, &settles).await;
    home.opus.sanctum.cards().settle(call).await.unwrap();

    // Another file by the same name is not what was allowed.
    home.puts(home.sender, "data/a.txt", b"something else")
        .await;
    refused(offer().await);
    home.puts(home.sender, "data/a.txt", TEN).await;
    let made = offer().await.unwrap();
    let kept = home.kept(home.recipient).await;
    assert_eq!(kept, [(made.id, OfferState::Offered)]);
    refused(offer().await);

    // A person chose to, and nobody is asked.
    let call = home.offering(&by_device(home.sender), &["a.txt"]).await;
    home.files().offer(call).await.unwrap();
    assert_eq!(home.kept(home.recipient).await.len(), 2);
}
