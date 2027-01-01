// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A device let in where it waits, by a passkey of its person's: what they sign,
//! what that is good for, and who hears of it.

use prima::device::shown_code;
use prima::identity::sign_in::{LIFETIME_MS, PasskeyAnswer, Purpose, Request};
use sanctum::ops::{DecisionHandlers, DecisionList};
use sanctum::{DEVICES, Greeted, Settled, Waits};

use super::sessions::{bob_and_device, home_of_both};
use super::*;

const PHONE: &str = "phone";

impl Home {
    async fn asked(&self, waits: &Waits) -> Request {
        self.sanctum.devices().asked(waits).await.unwrap()
    }

    /// Why `answer` does not let the device that `waits` in, or none where it does.
    async fn refused(&self, waits: &Waits, answer: PasskeyAnswer) -> Option<String> {
        let devices = self.sanctum.devices();
        let why = devices.confirmed(waits, answer).await.err()?;
        Some(why.reason.as_str().to_owned())
    }

    /// The open cards that `caller` is only told something by.
    async fn news(&self, caller: &Caller) -> Vec<Card> {
        tokio::task::yield_now().await;
        let mut changes = self.cards_after(caller, Some(0)).await;
        let mut told: Vec<Card> = Vec::new();
        while let Some(Some(event)) = ready(changes.next()) {
            told.retain(|card| card.card != event.data.card);
            told.push(event.data);
            tokio::task::yield_now().await;
        }
        told.retain(|card| card.kind == CardKind::News && card.state == CardState::Open);
        told
    }

    /// Puts away all that `caller` is told.
    pub(super) async fn has_read(&self, caller: &Caller) {
        for told in self.news(caller).await {
            answer(self.says(caller, told.card, "dismiss").await);
        }
    }

    /// What was done as `caller`'s person, as they are told it.
    async fn did(&self, caller: &Caller) -> Vec<Value> {
        let first = self.sanctum.clone();
        let list = move |call| -> BoxFuture<'static, _> {
            Box::pin(async move { DecisionHandlers::list(&*first, call).await })
        };
        let gate = self.sanctum.gate();
        let args = raw(json!({}));
        let listed = gate.answer::<DecisionList>(caller, args, list, sanctum::unrepeatable);
        let listed = answer(listed.await)["decisions"]["decisions"].clone();
        serde_json::from_value(listed).unwrap()
    }
}

/// What is signed names this home, this key and five minutes, and whether its
/// person removed the device, and it has no way back to the home by a browser.
#[tokio::test]
async fn what_is_signed_names_the_home_the_key_and_the_time_and_nothing_else() {
    let home = home();
    let me = home.alice().await;
    let alice = alice();
    for is_out in [false, true] {
        if is_out {
            drop(home.lets_device_in(&alice).await);
            home.removes_device(&me, &alice).await;
        }
        let waits = home.waits(&alice).await;
        let asked = home.asked(&waits).await;
        let expected = Purpose::LetIn {
            kid: alice.device_kid(),
            removed: is_out,
        };
        assert_eq!(asked.purpose, expected);
        assert_eq!(asked.audience.as_str(), ORIGIN);
        assert_eq!(asked.expires_at, home.clock.now().0 + LIFETIME_MS);
        assert_eq!(asked.return_to, None);
    }
}

/// An answer is good once, for five minutes, for what the device asked last, and
/// for that device alone: by whichever passkey of its person's account, and by
/// no one else's.
#[tokio::test]
async fn an_answer_lets_in_that_device_once_and_while_it_lasts() {
    let home = home_of_both();
    home.alice().await;
    let alice = alice();
    let over = Some("let_in_over".to_owned());
    let no = Some("signature_refused".to_owned());
    let mut waits = home.waits(&alice).await;
    let stands = async |waits: &mut Waits| {
        let stands = home.sanctum.devices().settled(waits).await;
        assert!(matches!(stands, Ok(Settled::Waits)));
    };

    // Before it asked there is nothing to answer.
    let asked = home.asked(&waits).await;
    let first = alice.passkey_answers(&asked);
    assert_eq!(home.refused(&waits, first.clone()).await, None);
    home.came_in(&mut waits).await;
    assert_eq!(home.refused(&waits, first.clone()).await, over);

    // Another device of hers.
    let other = home.adds_device(alice.clone(), "alice-recovery");
    let mut waits = home.waits(&other).await;
    assert_eq!(home.refused(&waits, first.clone()).await, over);
    let before = home.asked(&waits).await;
    let asked = home.asked(&waits).await;
    for answer in [first, alice.passkey_answers(&before)] {
        assert_eq!(home.refused(&waits, answer).await, over);
    }
    // Somebody else's passkey, one used on another's pages, and one that signed
    // for another device.
    let for_another = Request {
        purpose: Purpose::LetIn {
            kid: alice.device_kid(),
            removed: false,
        },
        ..asked.clone()
    };
    for answer in [
        bob_and_device().passkey_answers(&asked),
        alice.passkey_answers_at(&asked, "https://evil.test"),
        alice.passkey_answers(&for_another),
    ] {
        assert_eq!(home.refused(&waits, answer).await, no);
        stands(&mut waits).await;
    }
    // Too late.
    let answer = alice.passkey_answers(&asked);
    home.clock.advance_ms(LIFETIME_MS);
    assert_eq!(home.refused(&waits, answer).await, over);
    stands(&mut waits).await;

    // It is good on whichever channel this device says it, and on no other's.
    let asked = home.asked(&waits).await;
    let answer = alice.passkey_answers(&asked);
    let mut again = home.waits(&other).await;
    assert_eq!(home.refused(&again, answer).await, None);
    for waits in [&mut waits, &mut again] {
        home.came_in(waits).await;
    }
}

/// What was signed before its person sent a device away lets it in no more: they
/// refused it, or whoever administers the home kept them out and let them in
/// again. What they sign after that does.
#[tokio::test]
async fn what_was_signed_before_a_device_was_sent_away_is_good_no_more() {
    let home = home_of_both();
    let me = home.alice().await;
    let bob = bob_and_device();
    let him = home.bob_comes(&me).await;
    let over = Some("let_in_over".to_owned());
    let mut waits = home.waits(&bob).await;
    let signed = bob.passkey_answers(&home.asked(&waits).await);
    answer(home.refuses_device(&him, &bob).await);
    for _ in 0..2 {
        assert_eq!(home.refused(&waits, signed.clone()).await, over);
    }
    let told = home.sanctum.devices().settled(&mut waits).await;
    assert!(matches!(told, Ok(Settled::Refused)));

    // Asked anew it is another question: he lets it back in.
    let signed = bob.passkey_answers(&home.asked(&waits).await);
    super::door::keeps_out(&home, &me, &bob).await;
    super::door::lets_back(&home, &me, &bob).await;
    assert_eq!(home.refused(&waits, signed).await, over);
    home.confirms(&waits, &bob).await.unwrap();
    home.came_in(&mut waits).await;
}

/// What was signed is good where the device asked it, and its key has to be on the
/// account still as the answer comes. One whose key is not asks nothing any more,
/// so it waits on no longer than it may.
#[tokio::test]
async fn an_answer_is_good_at_the_address_it_names_and_for_a_key_that_is_listed() {
    let home = home();
    home.alice().await;
    let alice = alice();
    let here = home.waits(&alice).await;
    let answer = alice.passkey_answers(&home.asked(&here).await);
    let elsewhere = home.says_hello(&alice, "http://127.0.0.1:4000", None).await;
    let Ok(Greeted::Waits(elsewhere)) = elsewhere else {
        panic!("it waits there too")
    };
    let refused = home.refused(&elsewhere, answer.clone()).await;
    assert_eq!(refused.as_deref(), Some("signature_refused"));

    let without = alice.without_its_device("alice-recovery");
    home.directory.serve(&alice.identifier, without);
    let refused = home.refused(&here, answer).await;
    assert_eq!(refused.as_deref(), Some("signature_refused"));
    testing::follow_all(&home.sanctum).await;
    let asks = home.sanctum.devices().asked(&here).await;
    let why = asks.map(drop).unwrap_err();
    assert_eq!(why.reason.as_str(), "device_not_let_in");
}

/// A device waits for as long as its person could let it in there, new or removed
/// before. Once the home lets them in no more, or its own key is off their
/// account, it is told at once what it hears as it says hello again.
#[tokio::test]
async fn a_device_that_nobody_can_let_in_any_more_waits_no_longer() {
    for was_in in [false, true] {
        for (of, ends_by) in [
            (bob_and_device(), "removed"),
            (alice(), "device_not_let_in"),
        ] {
            let home = home_of_both();
            let me = home.alice().await;
            let his = home.bob_comes(&me).await;
            if was_in {
                let person = if ends_by == "removed" { &his } else { &me };
                drop(home.lets_device_in(&of).await);
                home.removes_device(person, &of).await;
            }
            let mut waits = home.waits(&of).await;
            let devices = home.sanctum.devices();
            let stands = devices.settled(&mut waits).await;
            assert!(matches!(stands, Ok(Settled::Waits)));
            let mut heard = home.sanctum.store().signal(DEVICES);
            heard.borrow_and_update();
            if ends_by == "removed" {
                super::door::keeps_out(&home, &me, &of).await;
            } else {
                let without = of.without_its_device("alice-recovery");
                home.directory.serve(&of.identifier, without);
                testing::follow_all(&home.sanctum).await;
            }
            assert!(heard.has_changed().unwrap(), "{ends_by}");
            let told = devices.settled(&mut waits).await.err().unwrap();
            assert_eq!(told.reason.as_str(), ends_by);
            let asked = devices.asked(&waits).await.map(drop).unwrap_err();
            let again = home.says_hello(&of, ORIGIN, None).await.err().unwrap();
            assert_eq!([asked, again], [told.clone(), told]);
        }
    }
}

/// Whoever is signed in elsewhere is told that a device was let in, which it was
/// and when. The device is not, by its connection or by a session it opened, and
/// cannot put that away. It ends as the device is removed, as it is let in anew,
/// and by itself.
#[tokio::test]
async fn a_persons_other_places_are_told_of_a_device_that_was_let_in() {
    let home = home();
    let me = home.alice().await;
    let alice = alice();
    let at = home.clock.now().0;
    let device = home.lets_in_as(&alice, PHONE).await;
    let in_session = home.unlocks(&device, &alice).await.caller;
    let [told] = &home.news(&me).await[..] else {
        panic!("she is told of it")
    };
    assert_eq!(
        told.title,
        "Another device, not this one, was let in with your passkey"
    );
    assert_eq!(told.verdicts, [Verdict::Dismiss]);
    // It names the device as she knows it, which is what she may remove.
    let named = |card: &Card| card.device.clone().map(|it| (it.key, it.name));
    let its = Some((alice.device_kid().to_string(), PHONE.to_owned()));
    assert_eq!(named(told), its);
    let facts: Vec<_> = told
        .facts
        .iter()
        .map(|it| (&*it.label, &*it.value))
        .collect();
    // When it was is a time, which each place says by its own clock.
    assert_eq!(told.asked_at, Some(at));
    let code = shown_code(&alice.device_kid());
    let says = "Remove the device here, and remove the passkey that was used from your account.";
    let expected = [
        ("Code", &*code),
        ("Calls itself", PHONE),
        ("If it wasn't you", says),
    ];
    assert_eq!(facts, expected);
    for its in [&device, &in_session] {
        assert_eq!(home.news(its).await, []);
        let dismisses = json!({ "card": told.card, "revision": 0, "verdict": "dismiss" });
        let dismissed = home.settle(its, raw(dismisses)).await;
        assert_eq!(why(dismissed).0, Class::NotFound);
    }

    // Let in anew it is told anew, and once.
    home.removes_device(&me, &alice).await;
    assert_eq!(home.news(&me).await, []);
    let device = home.lets_in_as(&alice, PHONE).await;
    let [anew] = &home.news(&me).await[..] else {
        panic!("she is told of it again")
    };
    assert_ne!(anew.card, told.card);

    // One that comes after it is told of it, in the same moment too, and it of
    // that one: else whoever lost a device to somebody would hear nothing of it
    // on the next. It ends after a month.
    let account = home.adds_device(alice, "alice-recovery");
    let other = home.lets_in_as(&account, "another").await;
    let in_its = home.unlocks(&other, &account).await.caller;
    let of = async |caller: &Caller| {
        let told = home.news(caller).await.into_iter();
        told.map(|card| card.card).collect::<Vec<_>>()
    };
    let [its] = of(&device).await[..] else {
        panic!("it is told of the other one")
    };
    for its in [&other, &in_its] {
        assert_eq!(of(its).await, [anew.card]);
    }
    assert_eq!(of(&me).await, [anew.card, its]);
    home.clock.advance_ms(30 * 24 * 60 * 60 * 1_000);
    let me = home.alice().await;
    assert_eq!(home.news(&me).await, []);
}

/// A device comes back by another name, or by its first one again. What tells of
/// it says what it calls itself now, and so does the list, once it is let in and
/// no sooner. Its person knows it by the first name still.
#[tokio::test]
async fn a_device_that_comes_back_is_told_of_by_what_it_calls_itself_now() {
    let home = home();
    let me = home.alice().await;
    let alice = alice();
    drop(home.lets_in_as(&alice, "First name").await);
    let listed = async || {
        let device = home.listed(&me).await["devices"][0].clone();
        assert_eq!(device["name"], "First name");
        device["calls_itself"].clone()
    };
    let mut before = Value::Null;
    for name in ["New name", "First name"] {
        home.removes_device(&me, &alice).await;
        let hello = home.says_hello_as(&alice, name).await;
        let Ok(Greeted::Waits(mut waits)) = hello else {
            panic!("it waits")
        };
        assert_eq!(listed().await, before);
        home.confirms(&waits, &alice).await.unwrap();
        home.came_in(&mut waits).await;
        before = match name {
            "First name" => Value::Null,
            new => json!(new),
        };
        assert_eq!(listed().await, before);
        let [told] = &home.news(&me).await[..] else {
            panic!("she is told of it once")
        };
        assert_eq!(told.device.as_ref().unwrap().name, "First name");
        let says = told.facts.iter().find(|it| it.label == "Calls itself");
        assert_eq!(says.unwrap().value, name);
    }
}

/// Whoever has her passkey signs in beside the computer that they let in, before
/// it or after, and puts away what tells of it: there it is away, and everywhere
/// else she is told of it still, until she puts it away there or removes that
/// computer.
#[tokio::test]
async fn what_tells_of_a_device_is_put_away_by_each_place_for_itself() {
    let home = home();
    let (laptop, thiefs) = (alice(), home.alice().await);
    let here = home.lets_in_as(&laptop, "laptop").await;
    answer(
        home.says(&thiefs, home.news(&thiefs).await[0].card, "dismiss")
            .await,
    );
    let stolen = home.adds_device(alice(), "alice-recovery");
    let there = home.lets_in_as(&stolen, "the thief's").await;
    let [told] = &home.news(&here).await[..] else {
        panic!("she is told of it")
    };
    let mut open = home.cards_after(&here, Some(0)).await;
    while let Some(Some(_)) = ready(open.next()) {
        tokio::task::yield_now().await;
    }

    let after = home.alice().await;
    for place in [&thiefs, &after] {
        let is_told = async || {
            let all = home.news(place).await;
            all.iter().any(|it| it.card == told.card)
        };
        assert!(is_told().await);
        answer(home.says(place, told.card, "dismiss").await);
        assert!(!is_told().await);
        let again = json!({ "card": told.card, "revision": 0, "verdict": "dismiss" });
        let (class, reason, _) = why(home.settle(place, raw(again)).await);
        assert_eq!((class, &*reason), (Class::Conflict, "card_settled"));
    }
    // Where it stands open it stands as it did, and is answered as it was shown.
    tokio::task::yield_now().await;
    let Some(Some(event)) = ready(open.next()) else {
        panic!("the change has its place there")
    };
    assert_eq!(
        (event.data.state, event.data.revision),
        (CardState::Open, 0)
    );
    assert_eq!(home.news(&here).await[0].card, told.card);

    let (new, hers) = (
        home.adds_device(alice(), "alice-recovery"),
        home.alice().await,
    );
    let new = home.lets_in_as(&new, "new laptop").await;
    for (place, has) in [(&here, 2), (&new, 2), (&hers, 3), (&there, 2)] {
        let all = home.news(place).await;
        assert_eq!(all.len(), has, "{all:?}");
    }
    let in_session = home.unlocks(&here, &laptop).await.caller;
    answer(home.says(&in_session, told.card, "dismiss").await);
    for (place, is_told) in [
        (&here, false),
        (&in_session, false),
        (&new, true),
        (&hers, true),
    ] {
        let all = home.news(place).await;
        assert_eq!(all.iter().any(|it| it.card == told.card), is_told);
    }
    home.removes_device(&here, &stolen).await;
    for place in [&here, &new, &hers] {
        let all = home.news(place).await;
        assert!(all.iter().all(|it| it.card != told.card));
    }
}

/// A call that puts it away and is made again, since its answer was lost, is
/// answered as it was: with the revision that stands everywhere else. So it is
/// after the device was removed, which ended what told of it.
#[tokio::test]
async fn what_was_put_away_is_answered_alike_as_often_as_it_is_asked() {
    let (home, alice) = (home(), alice());
    let me = home.alice().await;
    drop(home.lets_device_in(&alice).await);
    let told = home.news(&me).await.pop().unwrap();
    let args = json!({"card": told.card, "revision": told.revision, "verdict": "dismiss"});
    let puts_away = async || answer(home.settle(&me, keyed("once", args.clone())).await);
    let first = puts_away().await;
    assert_eq!(first["settled"]["revision"], told.revision);
    assert_eq!(puts_away().await, first);
    home.removes_device(&me, &alice).await;
    assert_eq!(puts_away().await, first);
}

/// It is written down as what its person did, by a name of its own, since nobody
/// calls it. What let nothing in is not.
#[tokio::test]
async fn a_device_that_was_let_in_is_written_down() {
    let home = home();
    let me = home.alice().await;
    let alice = alice();
    let waits = home.waits(&alice).await;
    let asked = home.asked(&waits).await;
    let stranger = bob().passkey_answers(&asked);
    assert!(home.refused(&waits, stranger).await.is_some());
    assert_eq!(home.did(&me).await, Vec::<Value>::new());
    let answer = alice.passkey_answers(&asked);
    assert_eq!(home.refused(&waits, answer).await, None);
    let at = home.clock.now().0;
    let [did] = &home.did(&me).await[..] else {
        panic!("it is written down once")
    };
    for (name, value) in [
        ("operation", json!("device.let_in")),
        ("title", json!("Let this device in")),
        ("actor", json!("person")),
        ("admitted", json!(true)),
        ("came_to", json!("done")),
        ("at", json!(at)),
    ] {
        assert_eq!(did[name], value, "{name}");
    }
}
