// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A device let in by a passkey of its person's, there: what they sign, what that is
//! good for and for whom, and who hears of it.

use prima::device::shown_code;
use prima::device::wire::Admission;
use prima::identity::sign_in::{LIFETIME_MS, PasskeyAnswer, Purpose, Request};
use prima::task::Canceller;
use sanctum::ops::{DecisionHandlers, DecisionList, VaultHandlers, VaultPut};
use sanctum::testing::carol;
use sanctum::{Greeted, LetIn, Waits};
use tokio::task::JoinHandle;

use super::door::home_of_three;
use super::sessions::{ATTEMPT, NO_LONGER, device_of, home_of_both};
use super::*;

const PHONE: &str = "phone";
/// Where the tests' accounts sign with a passkey.
const PAGES: &str = "https://dir.test";

impl Home {
    async fn asked(&self, waits: &Waits) -> Request {
        self.sanctum.devices().asked(waits, ATTEMPT).await.unwrap()
    }

    /// Why `answer` does not let the device that `waits` in, or none where it does.
    async fn refused(&self, waits: &Waits, answer: PasskeyAnswer) -> Option<String> {
        let devices = self.sanctum.devices();
        let why = devices.confirmed(waits, &answer).await.err()?;
        Some(why.reason.as_str().to_owned())
    }

    /// Begins `says`, and waits until the home has asked the directory of an account for
    /// it. What it answers comes once the first of these is cancelled.
    async fn reads_for<T: Send + 'static>(
        &self,
        says: impl Future<Output = T> + Send + 'static,
    ) -> (Canceller, JoinHandle<T>) {
        let arrives = self.directory.slow();
        self.directory.asked();
        let said = tokio::spawn(says);
        while self.directory.asked().is_empty() {
            tokio::task::yield_now().await;
        }
        (arrives, said)
    }

    /// The same of `answer`, which the device that `waits` says.
    async fn says_answer(
        &self,
        waits: &Waits,
        answer: &PasskeyAnswer,
    ) -> (Canceller, JoinHandle<Result<LetIn, Refusal>>) {
        let devices = self.sanctum.devices();
        let (waits, answer) = (waits.clone(), answer.clone());
        self.reads_for(async move { devices.confirmed(&waits, &answer).await })
            .await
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

/// What is signed names this home, this key, what its app drew and five minutes, and
/// whether its person removed the device, and it has no way back to the home by a
/// browser.
#[tokio::test]
async fn what_is_signed_names_the_home_the_key_the_app_and_the_time_and_nothing_else() {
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
            attempt: ATTEMPT,
            removed: is_out,
        };
        assert_eq!(asked.purpose, expected);
        assert_eq!(asked.audience.as_str(), ORIGIN);
        assert_eq!(asked.expires_at, home.clock.now().0 + LIFETIME_MS);
        assert_eq!(asked.return_to, None);
    }
}

/// An answer is good once, for five minutes, for what the device asked last, and
/// for that device alone, by a passkey used on the account's own pages.
#[tokio::test]
async fn an_answer_lets_in_that_device_once_and_while_it_lasts() {
    let home = home_of_both();
    home.alice().await;
    let alice = alice();
    let over = Some("let_in_over".to_owned());
    let no = Some("signature_refused".to_owned());
    let waits = home.waits(&alice).await;
    let asked = home.asked(&waits).await;
    let first = alice.passkey_answers(&asked);
    assert_eq!(home.refused(&waits, first.clone()).await, None);
    assert_eq!(home.refused(&waits, first.clone()).await, over);

    // Another device of hers.
    let other = alice.clone().at_device(2);
    let waits = home.waits(&other).await;
    assert_eq!(home.refused(&waits, first.clone()).await, over);
    let before = home.asked(&waits).await;
    drop(home.asked(&waits).await);
    for answer in [first, alice.passkey_answers(&before)] {
        assert_eq!(home.refused(&waits, answer).await, over);
    }
    // One used on another's pages, and one that signed for another device, for
    // another attempt of the app's or for one that she had removed.
    let signed_for = |kid, attempt, removed| Purpose::LetIn {
        kid,
        attempt,
        removed,
    };
    let (its, hers) = (other.device_kid(), alice.device_kid());
    for (purpose, pages) in [
        (None, "https://evil.test"),
        (Some(signed_for(hers, ATTEMPT, false)), PAGES),
        (Some(signed_for(its, [8; 32], false)), PAGES),
        (Some(signed_for(its, ATTEMPT, true)), PAGES),
    ] {
        let asked = home.asked(&waits).await;
        let signs = purpose.map_or_else(
            || asked.clone(),
            |purpose| Request {
                purpose,
                ..asked.clone()
            },
        );
        let answer = alice.passkey_answers_at(&signs, pages);
        assert_eq!(home.refused(&waits, answer).await, no);
        // What is no answer takes what was asked with it.
        let true_one = alice.passkey_answers(&asked);
        assert_eq!(home.refused(&waits, true_one).await, over);
    }
    let asked = home.asked(&waits).await;
    // Too late.
    let answer = alice.passkey_answers(&asked);
    home.clock.advance_ms(LIFETIME_MS);
    assert_eq!(home.refused(&waits, answer).await, over);

    // It is good on whichever channel this device says it, and on no other's.
    let asked = home.asked(&waits).await;
    let answer = alice.passkey_answers(&asked);
    let thiefs = home.waits(&alice.at_device(3)).await;
    assert_eq!(home.refused(&thiefs, answer.clone()).await, over);
    let again = home.waits(&other).await;
    assert_eq!(home.refused(&again, answer).await, None);
}

/// Whose passkey signs is whose the device is, whoever it was asked of. One that is
/// somebody's here already is nobody else's, in or out.
#[tokio::test]
async fn a_device_is_whoevers_passkey_let_it_in_and_nobody_elses_after() {
    let home = home_of_both();
    let me = home.alice().await;
    let him = home.bob_comes(&me).await;
    let his = bob();
    let waits = home.waits(&his).await;
    drop(home.confirms(&waits, &his).await.unwrap());
    let no = Some("device_not_let_in".to_owned());
    for is_out in [false, true] {
        if is_out {
            home.removes_device(&him, &his).await;
        }
        let asked = home.asked(&waits).await;
        let hers = alice().passkey_answers(&asked);
        assert_eq!(home.refused(&waits, hers).await, no);
    }
    assert_eq!(home.listed(&me).await["devices"], json!([]));
    drop(home.confirms(&waits, &his).await.unwrap());

    // Another that he was at is hers, as it was she who signed there.
    let other = home.waits(&his.at_device(2)).await;
    let asked = home.asked(&other).await;
    let let_in = lets_in(&home, &other, alice().passkey_answers(&asked)).await;
    assert_eq!(person_of(&device_of(&let_in)), person_of(&me));
}

async fn lets_in(home: &Home, waits: &Waits, answer: PasskeyAnswer) -> LetIn {
    let devices = home.sanctum.devices();
    devices.confirmed(waits, &answer).await.unwrap()
}

/// What was signed before its person sent a device away lets it in no more: they
/// removed it, or whoever administers the home kept them out and let them in
/// again. What they sign after that does.
#[tokio::test]
async fn what_was_signed_before_a_device_was_sent_away_is_good_no_more() {
    let home = home_of_both();
    let me = home.alice().await;
    let (bob, over) = (bob(), Some("let_in_over".to_owned()));
    let him = home.bob_comes(&me).await;
    let waits = home.waits(&bob).await;
    let signed = bob.passkey_answers(&home.asked(&waits).await);
    drop(home.lets_device_in(&bob).await);
    // It was asked anew for that, which ended the first.
    assert_eq!(home.refused(&waits, signed).await, over);
    let signed = bob.passkey_answers(&home.asked(&waits).await);
    home.removes_device(&him, &bob).await;
    for _ in 0..2 {
        assert_eq!(home.refused(&waits, signed.clone()).await, over);
    }

    // Asked anew it is another question. He is kept out, and comes in again.
    let other = bob.clone().at_device(2);
    for account in [&bob, &other] {
        let waits = home.waits(account).await;
        let signed = bob.passkey_answers(&home.asked(&waits).await);
        super::door::keeps_out(&home, &me, &bob).await;
        let refused = home.refused(&waits, signed.clone()).await;
        assert_eq!(refused.as_deref(), Some("removed"));
        super::door::lets_back(&home, &me, &bob).await;
        assert_eq!(home.refused(&waits, signed).await, over);
        home.confirms(&waits, &bob).await.unwrap();
    }
}

/// What was signed is good where the device asked it, and nowhere else.
#[tokio::test]
async fn an_answer_is_good_at_the_address_it_names() {
    let home = home();
    home.alice().await;
    let alice = alice();
    let here = home.waits(&alice).await;
    let answer = alice.passkey_answers(&home.asked(&here).await);
    let elsewhere = home.says_hello(&alice, "http://127.0.0.1:4000", None).await;
    let Ok(Greeted::Waits(elsewhere)) = elsewhere else {
        panic!("it waits there too")
    };
    let refused = home.refused(&elsewhere, answer).await;
    assert_eq!(refused.as_deref(), Some("signature_refused"));
    let answer = alice.passkey_answers(&home.asked(&here).await);
    assert_eq!(home.refused(&here, answer).await, None);
}

/// Nothing that was asked before the home learned that a passkey was taken off, or
/// that everything was replaced, lets in by it, though the account lists it again:
/// whoever had it may have had it sign before. That is so whichever reading showed
/// it, and for a browser as for a device. What is asked after that does.
#[tokio::test]
async fn no_answer_from_before_its_passkey_was_taken_off_counts() {
    let alice = alice();
    let gone_and_back = alice.with_its_passkey_again();
    for log in [gone_and_back, alice.recovered()] {
        for reads in [true, false] {
            let home = home();
            home.alice().await;
            let waits = home.waits(&alice).await;
            let signed = alice.passkey_answers(&home.asked(&waits).await);
            let people = home.sanctum.people();
            let browser = people.challenge(ORIGIN).await.unwrap();
            home.directory.serve(&alice.identifier, log.clone());
            if reads {
                testing::follow_all(&home.sanctum).await;
            }
            let over = Some("let_in_over".to_owned());
            assert_eq!(home.refused(&waits, signed).await, over, "{reads}");
            let signs_in = |asked: &str| sanctum::SignInAnswer {
                signed: alice.passkey_signs(asked),
                origin: ORIGIN.to_owned(),
                ingress: Ingress::Loopback,
            };
            let why = people.sign_in(signs_in(&browser.request)).await.err();
            assert_eq!(why.unwrap().reason.as_str(), "let_in_over", "{reads}");

            home.confirms(&waits, &alice).await.unwrap();
            let browser = people.challenge(ORIGIN).await.unwrap();
            assert!(people.sign_in(signs_in(&browser.request)).await.is_ok());
        }
    }
}

/// Taken off and then used, or used and then taken off: either way it lets nothing in
/// that stays.
#[tokio::test]
async fn a_passkey_that_is_taken_off_lets_nothing_in_before_or_after() {
    let alice = alice();
    for answers_first in [true, false] {
        let home = home();
        home.alice().await;
        let waits = home.waits(&alice).await;
        let signed = alice.passkey_answers(&home.asked(&waits).await);
        let taken_off = || {
            let log = alice.without_its_passkey();
            home.directory.serve(&alice.identifier, log);
        };
        if answers_first {
            let let_in = lets_in(&home, &waits, signed).await;
            assert!(home.acts(&device_of(&let_in)).await);
            taken_off();
            testing::follow_all(&home.sanctum).await;
            assert!(!home.acts(&device_of(&let_in)).await);
        } else {
            taken_off();
            let refused = home.refused(&waits, signed).await;
            assert_eq!(refused.as_deref(), Some("signature_refused"));
        }
        let told = home.waits(&alice).await.message;
        assert_eq!(told == NO_LONGER, answers_first);
    }
}

/// What was asked is good for five minutes, though the home's clock is put back: nobody
/// answers it for longer than was said, and what was over once is over for good. That is
/// so for a browser as for a device.
#[tokio::test]
async fn what_was_asked_is_open_no_longer_by_a_clock_that_is_put_back() {
    let home = home();
    home.alice().await;
    home.clock.advance_ms(180 * MINUTE_MS);
    let alice = alice();
    let waits = home.waits(&alice).await;
    let people = home.sanctum.people();
    let signs_in = |asked: &str| sanctum::SignInAnswer {
        signed: alice.passkey_signs(asked),
        origin: ORIGIN.to_owned(),
        ingress: Ingress::Loopback,
    };
    let over = Some("let_in_over".to_owned());

    let signed = alice.passkey_answers(&home.asked(&waits).await);
    let browser = people.challenge(ORIGIN).await.unwrap();
    home.clock.set_back_ms(60 * MINUTE_MS);
    home.clock.advance_ms(50 * MINUTE_MS);
    assert_eq!(home.refused(&waits, signed).await, over);
    assert!(people.sign_in(signs_in(&browser.request)).await.is_err());

    let signed = alice.passkey_answers(&home.asked(&waits).await);
    home.clock.advance_ms(LIFETIME_MS);
    assert_eq!(home.refused(&waits, signed.clone()).await, over);
    home.clock.set_back_ms(2 * MINUTE_MS);
    assert_eq!(home.refused(&waits, signed).await, over);
    drop(home.confirms(&waits, &alice).await.unwrap());
}

/// An answer counts by when the home has read the account for it: where that takes longer
/// than what was asked is open, it is too late, at a browser as for a device.
#[tokio::test]
async fn an_answer_that_is_too_late_once_its_account_is_read_lets_nobody_in() {
    let home = home();
    home.alice().await;
    let waits = home.waits(&alice()).await;
    let signed = alice().passkey_answers(&home.asked(&waits).await);
    let (arrives, said) = home.says_answer(&waits, &signed).await;
    home.clock.advance_ms(LIFETIME_MS);
    arrives.cancel();
    let refused = said.await.unwrap().err().unwrap();
    assert_eq!(refused.reason.as_str(), "let_in_over");

    let people = home.sanctum.people();
    let asked = people.challenge(ORIGIN).await.unwrap();
    let signed = sanctum::SignInAnswer {
        signed: alice().passkey_signs(&asked.request),
        origin: ORIGIN.to_owned(),
        ingress: Ingress::Loopback,
    };
    let (arrives, said) = home
        .reads_for(async move { people.sign_in(signed).await.err() })
        .await;
    home.clock.advance_ms(LIFETIME_MS);
    arrives.cancel();
    let refused = said.await.unwrap().unwrap();
    assert_eq!(refused.reason.as_str(), "signature_refused");
}

/// What a passkey signed for is not done once it was taken off, also where the account
/// lists it again: whoever had it may have signed. The session that another passkey
/// opened goes on.
#[tokio::test]
async fn what_a_passkey_signed_is_not_done_once_it_was_taken_off_though_it_is_back() {
    let other = alice().with_another_passkey();
    for (log, is_done) in [
        (other.log.clone(), true),
        (other.without_its_passkey(), false),
        (other.with_its_passkey_again(), false),
    ] {
        let home = home();
        home.directory.serve(&other.identifier, other.log.clone());
        let me = home.alice().await;
        let args = a_key("OpenAI", "api_key", KEY, 1);
        let card = asked(home.put(&me, raw(args.clone())).await);
        answer(home.signs(&me, &other, card).await);
        home.directory.serve(&other.identifier, log);
        testing::follow_all(&home.sanctum).await;
        home.seals();
        let put = home.put(&me, with(card, args)).await;
        if is_done {
            drop(answer(put));
        } else {
            assert_ne!(asked(put), card, "it is asked about anew");
        }
        assert!(home.acts(&me).await);
    }
}

/// Nor does what it signed before that count where it is said only once the account lists
/// it again: the card it was for waits no more, and its person is asked anew. That is so
/// where the home heard of it before, where it hears by that very signature, and where the
/// same was refused in between.
#[tokio::test]
async fn what_a_passkey_signed_before_it_was_taken_off_is_said_in_vain_once_it_is_back() {
    for how in ["heard before", "heard by it", "refused in between"] {
        let other = alice().with_another_passkey();
        let home = home();
        let serves = |log| home.directory.serve(&other.identifier, log);
        serves(other.log.clone());
        let me = home.alice().await;
        let args = a_key("OpenAI", "api_key", KEY, 1);
        let card = asked(home.put(&me, raw(args.clone())).await);
        let shown = home.card(&me, card).await;
        let signed = other.passkey_signs(shown.signing.as_deref().unwrap());
        let says = || {
            raw(json!({
                "card": card, "revision": shown.revision, "verdict": "sign", "signed": signed,
            }))
        };
        if how == "refused in between" {
            serves(other.without_its_passkey());
            assert_eq!(why(home.settle(&me, says()).await).1, "signature_refused");
        }
        serves(other.with_its_passkey_again());
        if how == "heard before" {
            testing::follow_all(&home.sanctum).await;
        }
        assert_eq!(
            why(home.settle(&me, says()).await).1,
            "card_settled",
            "{how}"
        );
        home.seals();
        let anew = asked(home.put(&me, with(card, args.clone())).await);
        assert_ne!(anew, card, "{how}");
        answer(home.signs(&me, &other, anew).await);
        drop(answer(home.put(&me, with(anew, args)).await));
    }
}

/// Whoever takes a passkey off and confirms something here at once is believed, though it
/// is by their signature that the home hears of it: with a passkey that stays, or a device
/// that such a one let in. What else waits is asked about anew. A device that the passkey
/// that is gone let in signs for nothing by then.
#[tokio::test]
async fn a_signature_by_which_the_home_hears_of_a_passkey_taken_off_counts() {
    const BESIDE: &str = "ent_01a09fee-045b-770b-b745-a62792bb8797";
    let other = alice().with_another_passkey();
    for (by, counts) in [
        ("a passkey that stays", true),
        ("a device it let in", true),
        ("a device the other let in", false),
    ] {
        let home = home();
        home.directory.serve(&other.identifier, other.log.clone());
        let me = home.alice().await;
        match by {
            "a device it let in" => drop(home.lets_device_in(&alice()).await),
            "a device the other let in" => drop(home.lets_device_in(&other).await),
            _ => {}
        }
        let args = a_key("OpenAI", "api_key", KEY, 1);
        let card = asked(home.put(&me, raw(args.clone())).await);
        let beside = a_key("Another", "api_key", BESIDE, 1);
        let waits = asked(home.put(&me, raw(beside.clone())).await);
        home.directory
            .serve(&other.identifier, other.with_its_passkey_again());
        let signs = match by {
            "a passkey that stays" => home.signs(&me, &alice(), card).await,
            _ => home.signs_by_device(&me, &alice(), card).await,
        };
        home.seals();
        let put = home.put(&me, with(card, args)).await;
        if counts {
            drop(answer(signs));
            drop(answer(put));
        } else {
            assert_eq!(why(signs).1, "signature_refused");
            assert_ne!(asked(put), card, "{by}");
        }
        let anew = asked(home.put(&me, with(waits, beside)).await);
        assert_ne!(anew, waits, "{by}");
    }
}

/// What the home reads of an account as somebody signs is its own though the signature is
/// refused: what a passkey that is gone had opened ends by it.
#[tokio::test]
async fn a_signature_that_is_refused_brings_the_news_of_its_account_all_the_same() {
    let other = alice().with_another_passkey();
    for by_device in [false, true] {
        let home = home();
        home.directory.serve(&other.identifier, other.log.clone());
        let me = home.alice().await;
        let (there, _) = home.signs_in(&other).await.unwrap();
        let args = a_key("OpenAI", "api_key", KEY, 1);
        let card = asked(home.put(&me, raw(args)).await);
        home.directory
            .serve(&other.identifier, other.without_its_passkey());
        assert!(home.acts(&there).await);
        let signs = if by_device {
            home.signs_by_device(&me, &alice(), card).await
        } else {
            home.signs(&me, &other, card).await
        };
        assert_eq!(why(signs).1, "signature_refused");
        assert!(!home.acts(&there).await, "by a device: {by_device}");
        assert!(home.acts(&me).await);
    }
}

/// What another key signed is done still once a passkey was taken off: one that stays, or
/// a device's that the one that stays let in.
#[tokio::test]
async fn what_another_key_signed_is_done_once_a_passkey_was_taken_off() {
    let other = alice().with_another_passkey();
    for by_device in [false, true] {
        let home = home();
        home.directory.serve(&other.identifier, other.log.clone());
        let me = home.alice().await;
        let args = a_key("OpenAI", "api_key", KEY, 1);
        let card = asked(home.put(&me, raw(args.clone())).await);
        if by_device {
            drop(home.lets_device_in(&alice()).await);
            answer(home.signs_by_device(&me, &alice(), card).await);
        } else {
            answer(home.signs(&me, &alice(), card).await);
        }
        home.directory
            .serve(&other.identifier, other.without_its_passkey());
        testing::follow_all(&home.sanctum).await;
        home.seals();
        drop(answer(home.put(&me, with(card, args)).await));
    }
}

/// What its person signed for is of no session: it is done where the one it was signed in
/// was signed out from elsewhere since.
#[tokio::test]
async fn what_was_signed_for_outlives_the_session_it_was_signed_in() {
    let home = home();
    let me = home.alice().await;
    let (there, _) = home.signs_in(&alice()).await.unwrap();
    let args = a_key("OpenAI", "api_key", KEY, 1);
    let card = asked(home.put(&there, raw(args.clone())).await);
    answer(home.signs(&there, &alice(), card).await);
    home.signs_out_of(&me, &alice(), &there).await;
    assert!(!home.acts(&there).await);
    home.seals();
    drop(answer(home.put(&me, with(card, args)).await));
}

/// Said twice at once, an answer lets in once.
#[tokio::test]
async fn an_answer_that_is_said_twice_at_once_lets_in_once() {
    let home = home();
    home.alice().await;
    let waits = home.waits(&alice()).await;
    let signed = alice().passkey_answers(&home.asked(&waits).await);
    let (first, by_first) = home.says_answer(&waits, &signed).await;
    let (second, by_second) = home.says_answer(&waits, &signed).await;
    first.cancel();
    drop(by_first.await.unwrap().unwrap());
    second.cancel();
    let refused = by_second.await.unwrap().err().unwrap();
    assert_eq!(refused.reason.as_str(), "let_in_over");
}

/// Whoever is kept out while the home reads the account they signed with brings no
/// device in by that, then or once they are let in again.
#[tokio::test]
async fn whoever_is_kept_out_as_their_account_is_read_brings_no_device_in() {
    let home = home_of_both();
    let me = home.alice().await;
    drop(home.bob_comes(&me).await);
    let waits = home.waits(&bob()).await;
    let signed = bob().passkey_answers(&home.asked(&waits).await);
    let (arrives, said) = home.says_answer(&waits, &signed).await;
    super::door::keeps_out(&home, &me, &bob()).await;
    arrives.cancel();
    let refused = said.await.unwrap().err().unwrap();
    assert_eq!(refused.reason.as_str(), "removed");
    super::door::lets_back(&home, &me, &bob()).await;
    let refused = home.refused(&waits, signed).await;
    assert_eq!(refused.as_deref(), Some("let_in_over"));
}

/// A passkey that the home learns is gone while it reads the account for an answer of
/// that passkey lets nothing in: what it reads for the answer is older by then. Nor
/// does one that the account lists again.
#[tokio::test]
async fn a_passkey_that_is_taken_off_as_its_account_is_read_lets_nothing_in() {
    let alice = alice();
    for (log, why) in [
        (alice.without_its_passkey(), "signature_refused"),
        (alice.with_its_passkey_again(), "let_in_over"),
    ] {
        let home = home();
        home.alice().await;
        let waits = home.waits(&alice).await;
        let signed = alice.passkey_answers(&home.asked(&waits).await);
        let (arrives, said) = home.says_answer(&waits, &signed).await;
        home.directory.serve(&alice.identifier, log);
        testing::follow_all(&home.sanctum).await;
        arrives.cancel();
        let refused = said.await.unwrap().err().unwrap();
        assert_eq!(refused.reason.as_str(), why);
        let told = home.waits(&alice).await.message;
        assert_ne!(told, NO_LONGER, "it was never let in");
    }
}

/// A device that its person removes while the home reads their account is out: as it
/// says hello, as it renews its certificate, and where they signed for the setup token
/// it brought, which stays unspent.
#[tokio::test]
async fn a_device_that_is_removed_as_its_account_is_read_is_out() {
    let home = home();
    let me = home.alice().await;
    let alice = alice();
    let devices = || home.sanctum.devices();

    let let_in = home.lets_device_in(&alice).await;
    let hello = alice.device_hello("Laptop", None);
    let asking = devices().hello(ORIGIN, Ingress::Loopback, hello).unwrap();
    let answer = alice.device_answers(asking.request(), None);
    let it = devices();
    let (arrives, greeted) = home
        .reads_for(async move { it.answer(asking, &answer).await })
        .await;
    home.removes_device(&me, &alice).await;
    arrives.cancel();
    let Ok(Greeted::Waits(waits)) = greeted.await.unwrap() else {
        panic!("it was removed meanwhile")
    };
    assert_eq!(waits.message, NO_LONGER);

    drop(home.lets_device_in(&alice).await);
    let by = (&let_in.standing.client_id, prima::device::came::READS);
    let proving = devices().renew(ORIGIN, Ingress::Loopback, by).await;
    let proving = proving.unwrap();
    let proof = alice.device_proves(proving.challenge());
    let it = devices();
    let (arrives, renewed) = home
        .reads_for(async move { it.proven(proving, &proof).await })
        .await;
    home.removes_device(&me, &alice).await;
    arrives.cancel();
    let refused = renewed.await.unwrap().err().unwrap();
    assert_eq!(refused.reason.as_str(), "device_not_let_in");

    drop(home.lets_device_in(&alice).await);
    let token = home.sanctum.mint_setup_token().await.unwrap();
    let setup = || Some(Admission::Setup(Secret::new(token.expose_secret().clone())));
    let Ok(Greeted::Waits(waits)) = home.says_hello(&alice, ORIGIN, setup()).await else {
        panic!("it is asked for her passkey")
    };
    let signed = alice.passkey_answers(&home.asked(&waits).await);
    let (arrives, said) = home.says_answer(&waits, &signed).await;
    home.removes_device(&me, &alice).await;
    arrives.cancel();
    let refused = said.await.unwrap().err().unwrap();
    assert_eq!(refused.reason.as_str(), "let_in_over");
    drop(home.brings(&alice, ORIGIN, setup()).await.unwrap());
}

/// What a device brought is used once, as it is let in and no sooner: an invitation
/// lets somebody new in with it, and the home's setup token has whoever's it is
/// administer the home, also where the device is let in already.
#[tokio::test]
async fn what_a_device_brings_is_used_once_as_its_persons_passkey_signs() {
    let home = home_of_three(None);
    let me = home.alice().await;
    let code = home.invites_bob(&me).await;
    let brings = || Some(Admission::Invitation(Secret::new(code.clone())));
    let (one, other) = (bob(), bob().at_device(2));
    let Ok(Greeted::Waits(waits)) = home.says_hello(&one, ORIGIN, brings()).await else {
        panic!("he shows who he is first")
    };
    let asked = home.asked(&waits).await;
    // By it alone nobody is let in, and hers uses it for nobody: she is here.
    let him = device_of(&lets_in(&home, &waits, one.passkey_answers(&asked)).await);
    assert_ne!(person_of(&him), person_of(&me));
    // He is here now: another of his needs none, and somebody else finds it used.
    drop(home.brings(&other, ORIGIN, brings()).await.unwrap());
    let used = home.brings(&carol(), ORIGIN, brings()).await.err().unwrap();
    assert_eq!(used.reason.as_str(), "not_admitted");

    let token = home.sanctum.mint_setup_token().await.unwrap();
    let setup = || Some(Admission::Setup(Secret::new(token.expose_secret().clone())));
    let Ok(Greeted::Waits(waits)) = home.says_hello(&one, ORIGIN, setup()).await else {
        panic!("no device administers anything by its key")
    };
    assert_eq!(
        waits.message,
        "Confirm with your passkey, on this device, to use this setup link."
    );
    let is_told = home.news(&him).await.len();
    drop(home.confirms(&waits, &one).await.unwrap());
    assert!(home.acts(&him).await, "it was let in all along");
    // Only who administers the home invites somebody.
    drop(home.invites_bob(&him).await);
    assert_eq!(home.news(&him).await.len(), is_told);
    let used = home.brings(&other, ORIGIN, setup()).await.err().unwrap();
    assert_eq!(used.reason.as_str(), "setup_closed");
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
    assert_eq!(told.title, "A device was let in with your passkey");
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
        ("Name", PHONE),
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
    let account = alice.at_device(2);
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
        let Ok(Greeted::Waits(waits)) = hello else {
            panic!("it waits")
        };
        assert_eq!(listed().await, before);
        home.confirms(&waits, &alice).await.unwrap();
        before = match name {
            "First name" => Value::Null,
            new => json!(new),
        };
        assert_eq!(listed().await, before);
        let [told] = &home.news(&me).await[..] else {
            panic!("she is told of it once")
        };
        assert_eq!(told.device.as_ref().unwrap().name, "First name");
        let label = if name == "First name" {
            "Name"
        } else {
            "Now called"
        };
        let says = told.facts.iter().find(|it| it.label == label);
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
    let stolen = alice().at_device(2);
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

    let (new, hers) = (alice().at_device(3), home.alice().await);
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
    let elsewhere = alice.passkey_answers_at(&asked, "https://evil.test");
    assert!(home.refused(&waits, elsewhere).await.is_some());
    assert_eq!(home.did(&me).await, Vec::<Value>::new());
    drop(home.confirms(&waits, &alice).await.unwrap());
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

/// What somebody signed is done while the key that signed it signs for them: a device
/// that was let in, and is not any more as what it signed for is done, had nobody's yes
/// for it. They are asked anew. That is so of one that signed as its person, whichever
/// place the change was begun in.
#[tokio::test]
async fn what_a_device_signed_is_done_only_while_it_is_let_in() {
    for (is_out, is_back) in [(false, false), (true, false), (true, true)] {
        let home = home();
        let me = home.alice().await;
        let alice = alice();
        drop(home.lets_device_in(&alice).await);
        let args = a_key("OpenAI", "api_key", KEY, 1);
        let card = asked(home.put(&me, raw(args.clone())).await);
        answer(home.signs_by_device(&me, &alice, card).await);
        if is_out {
            home.removes_device(&me, &alice).await;
        }
        if is_back {
            drop(home.lets_device_in(&alice).await);
        }
        home.seals();
        let put = home.put(&me, with(card, args)).await;
        if is_out && !is_back {
            assert_ne!(asked(put), card);
            continue;
        }
        assert!(put.is_ok(), "{is_out}");
    }
}

/// The key of a computer that this home never let in signs nothing here, whoever's it is:
/// not where it said hello and waits, and not once it is out.
#[tokio::test]
async fn a_device_that_is_not_let_in_signs_no_card() {
    for stands in ["never here", "waits", "removed"] {
        let home = home();
        let me = home.alice().await;
        if stands == "waits" {
            drop(home.waits(&alice()).await);
        }
        if stands == "removed" {
            drop(home.lets_device_in(&alice()).await);
            home.removes_device(&me, &alice()).await;
        }
        let args = a_key("OpenAI", "api_key", KEY, 1);
        let card = asked(home.put(&me, raw(args.clone())).await);
        let signs = home.signs_by_device(&me, &alice(), card).await;
        assert_eq!(why(signs).1, "signature_refused", "{stands}");
        home.seals();
        let put = home.put(&me, with(card, args)).await;
        assert!(put.is_err(), "{stands}: what nobody signed for is done");
    }
}

/// A passkey that is taken off the account has confirmed nothing that is not done yet:
/// where the home learns so while it reads the account for that very signature, and where
/// it does after that. The session that another passkey opened goes on.
#[tokio::test]
async fn a_passkey_that_is_taken_off_as_it_signs_a_card_confirmed_nothing() {
    for is_meanwhile in [true, false] {
        let other = alice().with_another_passkey();
        let home = home();
        let serves = |log| home.directory.serve(&other.identifier, log);
        serves(other.log.clone());
        let me = home.alice().await;
        let args = a_key("OpenAI", "api_key", KEY, 1);
        let card = asked(home.put(&me, raw(args.clone())).await);
        let goes = async || {
            serves(other.without_its_passkey());
            testing::follow_all(&home.sanctum).await;
        };
        if is_meanwhile {
            let arrives = home.directory.slow();
            home.directory.asked();
            let learns = async {
                while home.directory.asked().is_empty() {
                    tokio::task::yield_now().await;
                }
                goes().await;
                arrives.cancel();
            };
            let (signs, ()) = tokio::join!(home.signs(&me, &other, card), learns);
            assert_eq!(why(signs).1, "signature_refused");
        } else {
            answer(home.signs(&me, &other, card).await);
            goes().await;
        }
        assert!(home.acts(&me).await);
        home.seals();
        let put = home.put(&me, with(card, args)).await;
        assert!(put.is_err(), "{is_meanwhile}: it is done all the same");
    }
}

/// That is asked once more in the commit that does it: the device may be out since the
/// call was let in.
#[tokio::test]
async fn what_a_device_signed_is_asked_about_again_in_the_commit_that_does_it() {
    let home = home();
    let me = home.alice().await;
    drop(home.lets_device_in(&alice()).await);
    let args = a_key("OpenAI", "api_key", KEY, 1);
    let card = asked(home.put(&me, raw(args.clone())).await);
    answer(home.signs_by_device(&me, &alice(), card).await);
    let admitted = home.sanctum.gate().admit::<VaultPut>(&me, with(card, args));
    let admitted = admitted.await.unwrap();
    home.removes_device(&me, &alice()).await;
    home.seals();
    let refused = VaultHandlers::put(&*home.sanctum, admitted).await.err();
    let refused = refused.unwrap().reason;
    assert_eq!(refused.as_str(), "confirmation_not_signed");
}
