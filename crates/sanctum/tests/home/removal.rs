// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Taking a device away. It is asked of whoever began it, and of nobody else:
//! the one that is to go hears nothing of it, and holds nothing up.

use std::cell::Cell;

use prima::SessionId;
use prima::confirm::Reference;
use sanctum::Greeted;
use sanctum::ops::system::AnsweredOnKind;
use sanctum::ops::{DecisionHandlers, DecisionList, SystemCard};

use super::door::comes_at;
use super::sessions::{bob_and_device, device_of};
use super::*;

const STOLEN: &str = "tomas-pc";
const AT_HOME: &str = "home-pc";
/// A credential nobody stored.
const OTHER: &str = "ent_01a09fee-045b-770b-b745-a62792bb8797";

/// Alice's home, a browser she is signed in at, and two computers of hers: one
/// is with her and the other with a thief, where a browser is signed in too.
struct Theft {
    home: Home,
    browser: Caller,
    at_home: Account,
    stolen: Account,
    /// Each computer's own connection.
    here: Caller,
    there: Caller,
    there_browser: Caller,
}

impl Theft {
    async fn new() -> Self {
        let home = home();
        let browser = home.alice().await;
        let stolen = alice();
        let there = home.lets_in_as(&browser, &stolen, STOLEN).await;
        let at_home = home.adds_device(alice(), "alice-recovery");
        let here = home.lets_in_as(&browser, &at_home, AT_HOME).await;
        let there_browser = home.alice().await;
        Self {
            home,
            browser,
            at_home,
            stolen,
            here,
            there,
            there_browser,
        }
    }

    fn named(&self) -> Value {
        json!({ "device": self.stolen.device_kid() })
    }
}

impl Home {
    async fn lets_in_as(&self, me: &Caller, account: &Account, name: &str) -> Caller {
        let greeted = self.says_hello_as(account, name).await.unwrap();
        let Greeted::Waits(waits) = greeted else {
            panic!("nobody was asked");
        };
        answer(self.settles(me, account, "admit").await);
        let settled = self.sanctum.devices().settled(&waits).await;
        device_of(&settled.unwrap().expect("it was let in"))
    }

    async fn reads_card(&self, caller: &Caller, card: CardId) -> Outcome {
        let args = raw(json!({ "reference": Reference::of(&card.to_string()).to_string() }));
        let first = self.sanctum.clone();
        let read = move |call| -> BoxFuture<'static, _> {
            Box::pin(async move { SystemHandlers::card(&*first, call).await })
        };
        let gate = self.sanctum.gate();
        gate.answer::<SystemCard>(caller, args, read, sanctum::unrepeatable)
            .await
    }

    /// Every change to `card` that `caller` was ever told of.
    async fn told_of(&self, caller: &Caller, card: CardId) -> Vec<Card> {
        tokio::task::yield_now().await;
        let mut changes = self.cards_after(caller, Some(0)).await;
        let mut told = Vec::new();
        while let Some(Some(event)) = ready(changes.next()) {
            if event.data.card == card {
                told.push(event.data);
            }
            tokio::task::yield_now().await;
        }
        told
    }
}

/// The whole of what `answered` was refused with.
fn refusal_of(answered: Outcome) -> Refusal {
    answered.map(drop).unwrap_err().refusal().clone()
}

/// Whoever else Alice is signed in by, the stolen computer and its browser among
/// them, is told of no such card, and cannot call it off, sign it, or use it.
#[tokio::test]
async fn a_removal_is_asked_of_whoever_began_it_and_of_nobody_else() {
    for by in 0..3 {
        let it = Theft::new().await;
        let home = &it.home;
        let in_session = home.unlocks(&it.here, &it.at_home).await.caller;
        let theirs = home.unlocks(&it.there, &it.stolen).await.caller;
        home.stores(&it.browser, a_key("Telegram bot", "chat", BOT, 1))
            .await;
        let (_, code) = home.pairs(&it.browser).await;
        let chat = home.redeems(&code).await.unwrap();
        // The home's computer is one, in its session and beside it.
        let (mine, others) = match by {
            0 => (vec![&it.browser], vec![&it.here, &in_session]),
            1 => (vec![&it.here, &in_session], vec![&it.browser]),
            _ => (vec![&in_session, &it.here], vec![&it.browser]),
        };
        let others = [others, vec![&it.there, &theirs, &it.there_browser, &chat]].concat();

        let card = asked(home.asks_removal(mine[0], raw(it.named())).await);
        let shown = home.card(mine[0], card).await;
        for me in &mine {
            assert_eq!(home.waiting(me).await, std::slice::from_ref(&shown));
            // Asked again it is the same card.
            let again = home.asks_removal(me, raw(it.named())).await;
            assert_eq!(asked(again), card);
        }
        let never = CardId::mint(1, [9; 10]);
        let signed = it.stolen.passkey_signs(shown.signing.as_deref().unwrap());
        for (nth, other) in others.iter().enumerate() {
            let is_chat = nth + 1 == others.len();
            assert_eq!(home.waiting(other).await, [], "{by}, {nth}");
            for verdict in ["cancel", "sign"] {
                let mut args = json!({ "revision": shown.revision, "verdict": verdict });
                if verdict == "sign" {
                    args["signed"] = json!(signed);
                }
                let mut settles = async |card: CardId| {
                    args["card"] = json!(card);
                    refusal_of(home.settle(other, raw(args.clone())).await)
                };
                let (refused, nothing) = (settles(card).await, settles(never).await);
                assert_eq!(refused, nothing, "{by}, {nth}, {verdict}");
                assert_eq!(refused.reason.as_str(), "card_not_found");
            }
            if is_chat {
                continue;
            }
            let refused = refusal_of(home.reads_card(other, card).await);
            assert_eq!(refused, refusal_of(home.reads_card(other, never).await));
            // What they ask for themselves is another card, also where they name
            // this one, and calling theirs off leaves this one be.
            let own = asked(home.asks_removal(other, with(card, it.named())).await);
            assert_ne!(own, card, "{by}, {nth}");
            answer(home.says(other, own, "cancel").await);
            assert!(home.told_of(other, card).await.is_empty(), "{by}, {nth}");
        }

        for me in &mine {
            assert_eq!(home.waiting(me).await, std::slice::from_ref(&shown));
        }
        answer(home.signs(mine[0], &it.stolen, card).await);
        // Nor does its signature let anybody else's call on.
        let theirs_again = home.asks_removal(others[0], with(card, it.named())).await;
        assert_ne!(asked(theirs_again), card);
        let last = mine[mine.len() - 1];
        let removed = answer(home.asks_removal(last, with(card, it.named())).await);
        assert_eq!(removed, json!({ "removed": it.named() }));
        assert!(home.probe(&it.there, raw(json!({}))).await.is_err());
        for (nth, other) in others.iter().enumerate().take(1) {
            assert!(home.told_of(other, card).await.is_empty(), "{by}, {nth}");
        }
    }
}

/// A computer that is locked meanwhile, or whose session runs out, goes on with it
/// in its next.
#[tokio::test]
async fn a_removal_outlasts_the_sessions_of_the_device_that_began_it() {
    let it = Theft::new().await;
    let home = &it.home;
    let first = home.unlocks(&it.here, &it.at_home).await;
    let card = asked(home.asks_removal(&first.caller, raw(it.named())).await);
    answer(home.lock(&it.here, &first.lock).await);
    let again = home.unlocks(&it.here, &it.at_home).await;
    answer(home.signs_by_device(&again.caller, &it.at_home, card).await);
    answer(home.lock(&it.here, &again.lock).await);
    let last = home.unlocks(&it.here, &it.at_home).await.caller;
    answer(home.asks_removal(&last, with(card, it.named())).await);
    assert!(home.probe(&it.there, raw(json!({}))).await.is_err());
}

/// Nobody ends the session that a removal was begun in, or the next that its
/// device opens, without their person's signature: a session alone ends itself.
/// What they ask for is on a card of their own, and the removal goes on.
#[tokio::test]
async fn a_removal_is_held_up_by_no_session_that_the_stolen_computer_ends() {
    let it = Theft::new().await;
    let home = &it.home;
    let theirs = home.unlocks(&it.there, &it.stolen).await.caller;
    let in_session = home.unlocks(&it.here, &it.at_home).await.caller;
    for me in [&it.browser, &in_session] {
        let card = asked(home.asks_removal(me, raw(it.named())).await);
        let session = me.session().unwrap().id();
        for thief in [&theirs, &it.there_browser, &it.there] {
            let refused = refusal_of(home.ends_session(thief, session).await);
            let alone = ["not_this_session", "no_session"];
            assert!(alone.contains(&refused.reason.as_str()), "{refused:?}");
            let named = json!({ "session": session });
            let own = asked(home.asks_sign_out(thief, raw(named.clone())).await);
            let all = asked(home.asks_sign_out_elsewhere(thief, raw(json!({}))).await);
            // Unsigned, neither does anything.
            let again = home.asks_sign_out(thief, with(own, named)).await;
            assert_eq!(asked(again), own);
            let again = home
                .asks_sign_out_elsewhere(thief, with(all, json!({})))
                .await;
            assert_eq!(asked(again), all);
        }
        let shown = home.waiting(me).await;
        assert_eq!(shown.iter().map(|it| it.card).collect::<Vec<_>>(), [card]);
        answer(home.says(me, card, "cancel").await);
    }
    home.removes_device(&it.browser, &it.stolen).await;
    assert!(home.probe(&it.there, raw(json!({}))).await.is_err());
}

/// One that was begun in a browser goes with its session, which its person ended
/// there, and is nobody else's then either.
#[tokio::test]
async fn a_removal_that_was_begun_in_a_browser_goes_with_its_session() {
    let it = Theft::new().await;
    let home = &it.home;
    let card = asked(home.asks_removal(&it.browser, raw(it.named())).await);
    let shown = home.card(&it.browser, card).await;
    let session = it.browser.session().unwrap().id();
    answer(home.ends_session(&it.browser, session).await);
    let args = json!({ "card": card, "revision": shown.revision, "verdict": "sign",
        "signed": it.stolen.passkey_signs(shown.signing.as_deref().unwrap()) });
    assert!(home.settle(&it.browser, raw(args.clone())).await.is_err());
    let next = home.alice().await;
    assert_eq!(home.waiting(&next).await, []);
    let refused = refusal_of(home.settle(&next, raw(args)).await);
    assert_eq!(refused.reason.as_str(), "card_not_found");
    // Another is asked for there, and is its own.
    home.removes_device(&next, &it.stolen).await;
}

/// One other place is signed out under a signature. The card says where it is and
/// since when, and nobody is asked to sign for what is no other place of theirs.
#[tokio::test]
async fn another_place_is_signed_out_under_a_signature() {
    let it = Theft::new().await;
    let home = &it.home;
    let theirs = home.unlocks(&it.there, &it.stolen).await.caller;
    let bobs = home.bob_comes(&it.browser).await;
    let id = |caller: &Caller| caller.session().unwrap().id();
    let over = home.alice().await;
    answer(home.ends_session(&over, id(&over)).await);
    let named = |session: SessionId| json!({ "session": session });
    let none = SessionId::mint(1, [9; 10]);
    for not_there in [id(&it.browser), id(&bobs), id(&over), none] {
        let refused = refusal_of(home.asks_sign_out(&it.browser, raw(named(not_there))).await);
        assert_eq!(refused.reason.as_str(), "session_not_found");
        assert_eq!(
            (refused.class, refused.stage),
            (Class::NotFound, Stage::Fresh)
        );
    }
    assert_eq!(home.waiting(&it.browser).await, []);

    let by_link = comes_at(home, &it.stolen, &testing::linked(), None).await;
    let since = prima::words::time(home.clock.now().0);
    for (other, place) in [
        (&theirs, format!("\u{201c}{STOLEN}\u{201d} at {ORIGIN}")),
        // The name that the home has by its link says nothing to anybody.
        (&by_link, "A browser by the private link".to_owned()),
        (&it.there_browser, format!("A browser at {ORIGIN}")),
    ] {
        let args = named(id(other));
        let card = asked(home.asks_sign_out(&it.browser, raw(args.clone())).await);
        assert_eq!(fact_of(home, &it.browser, card, "Where").await, Some(place));
        let signed_in = fact_of(home, &it.browser, card, "Signed in").await;
        assert_eq!(signed_in.as_ref(), Some(&since));
        assert!(home.waiting(other).await.is_empty());
        answer(home.signs(&it.browser, &it.stolen, card).await);
        let keyed = || RawCall {
            idem: Some(format!("out-{}", id(other))),
            ..with(card, args.clone())
        };
        for _ in 0..2 {
            let done = answer(home.asks_sign_out(&it.browser, keyed()).await);
            assert_eq!(done, json!({ "revoked": args }));
        }
        assert!(home.probe(other, raw(json!({}))).await.is_err());
    }
    for stays in [&it.browser, &bobs, &it.there] {
        assert!(home.probe(stays, raw(json!({}))).await.is_ok());
    }
}

/// Every other place is signed out by one signature, whichever they are by then,
/// and the one it is asked at goes on.
#[tokio::test]
async fn everywhere_else_is_signed_out_by_one_signature() {
    let it = Theft::new().await;
    let home = &it.home;
    let bobs = home.bob_comes(&it.browser).await;
    let mut others = vec![it.there_browser.clone()];
    others.push(home.unlocks(&it.there, &it.stolen).await.caller);
    for _ in 0..10 {
        home.clock.advance_ms(1_000);
        others.push(home.alice().await);
    }
    let card = asked(
        home.asks_sign_out_elsewhere(&it.browser, raw(json!({})))
            .await,
    );
    let facts = home.card(&it.browser, card).await.facts;
    let places: Vec<_> = facts
        .iter()
        .filter(|it| it.label.starts_with("Where"))
        .collect();
    let said = places
        .iter()
        .map(|it| it.value.as_str())
        .collect::<Vec<_>>()
        .join("\n");
    assert!(
        said.contains(&format!("A browser at {ORIGIN}, since ")),
        "{facts:?}"
    );
    assert!(said.ends_with("and 2 more"), "{said}");
    // One that signs in meanwhile goes with the rest.
    others.push(home.alice().await);
    answer(home.signs(&it.browser, &it.stolen, card).await);
    let done = home
        .asks_sign_out_elsewhere(&it.browser, with(card, json!({})))
        .await;
    assert_eq!(answer(done), json!({ "revoked_others": {} }));
    for other in &others {
        assert!(home.probe(other, raw(json!({}))).await.is_err());
    }
    for stays in [&it.browser, &bobs] {
        assert!(home.probe(stays, raw(json!({}))).await.is_ok());
    }
    let nowhere = refusal_of(
        home.asks_sign_out_elsewhere(&it.browser, raw(json!({})))
            .await,
    );
    assert_eq!(nowhere.reason.as_str(), "no_other_session");
}

/// Whatever else is signed for is asked everywhere, as ever. Whoever hears that
/// it was called off is told where, and what is so still.
#[tokio::test]
async fn a_card_that_was_called_off_says_where_and_what_is_so_still() {
    let it = Theft::new().await;
    let home = &it.home;
    home.removes_device(&it.browser, &it.stolen).await;
    home.stores(&it.browser, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (_, code) = home.pairs(&it.browser).await;
    let chat = home.redeems(&code).await.unwrap();
    let still = format!("\u{201c}{STOLEN}\u{201d} is still not let in here.");
    for (by, kind, name) in [
        (&it.here, AnsweredOnKind::Device, AT_HOME),
        (&it.there_browser, AnsweredOnKind::Browser, ORIGIN),
        (&chat, AnsweredOnKind::Chat, "Telegram"),
    ] {
        let card = asked(home.asks_return(&it.browser, raw(it.named())).await);
        let open = home.card(&it.browser, card).await;
        assert_eq!((&open.answered_on, &open.undone), (&None, &None));
        answer(home.says(by, card, "cancel").await);
        let told = home.told_of(&it.browser, card).await;
        let [asks, over] = &told[..] else {
            panic!("{told:?}");
        };
        // What it was as it waited stays as it was.
        assert_eq!((&asks.answered_on, &asks.undone), (&None, &None));
        let on = over.answered_on.as_ref().unwrap();
        assert_eq!(on.kind, kind);
        assert!(on.name.starts_with(name), "{}", on.name);
        assert_eq!(over.undone.as_deref(), Some(&*still));
    }

    // One that was signed for says where, and nothing that is so still.
    let card = asked(home.asks_return(&it.browser, raw(it.named())).await);
    answer(home.signs_by_device(&it.here, &it.at_home, card).await);
    let told = home.told_of(&it.browser, card).await;
    let over = told.last().unwrap();
    assert_eq!(over.answered_on.as_ref().unwrap().name, AT_HOME);
    assert_eq!(over.undone, None);
    answer(home.asks_return(&it.browser, with(card, it.named())).await);

    // Nobody answered this one in time, and of most there is nothing more to
    // say than that.
    let removal = asked(home.asks_removal(&it.browser, raw(it.named())).await);
    let stores = asked(
        home.put(&it.browser, raw(a_key("A", "api_key", OTHER, 1)))
            .await,
    );
    home.clock.advance_ms(5 * MINUTE_MS);
    for (card, says) in [
        (
            removal,
            format!("\u{201c}{STOLEN}\u{201d} is still let in here."),
        ),
        (stores, "Nothing was changed.".to_owned()),
    ] {
        let told = home.told_of(&it.browser, card).await;
        let over = told.last().unwrap();
        assert_eq!((&over.answered_on, &over.undone), (&None, &Some(says)));
    }
}

/// Where its person was quicker elsewhere, a card that nobody answered says how
/// the device stands now, and nothing that is asked elsewhere ends it before its
/// time.
#[tokio::test]
async fn a_removal_that_was_done_elsewhere_says_how_the_device_stands_now() {
    let it = Theft::new().await;
    let home = &it.home;
    let card = asked(home.asks_removal(&it.browser, raw(it.named())).await);
    let shown = home.card(&it.browser, card).await;
    home.removes_device(&it.here, &it.stolen).await;
    let again = refusal_of(home.asks_removal(&it.here, raw(it.named())).await);
    assert_eq!(again.reason.as_str(), "device_not_found");
    assert_eq!(home.card(&it.browser, card).await, shown);
    home.clock.advance_ms(5 * MINUTE_MS);
    let told = home.told_of(&it.browser, card).await;
    let says = format!("\u{201c}{STOLEN}\u{201d} is not let in here.");
    assert_eq!(told.last().unwrap().undone, Some(says));
}

/// What `caller` reads of what was asked of the home, each with its number and
/// what came of it, the latest last.
async fn reads_decisions(home: &Home, caller: &Caller) -> Vec<(u64, String, String)> {
    let first = home.sanctum.clone();
    let read = move |call| -> BoxFuture<'static, _> {
        Box::pin(async move { DecisionHandlers::list(&*first, call).await })
    };
    let args = raw(json!({ "limit": 200 }));
    let gate = home.sanctum.gate();
    let listed = gate.answer::<DecisionList>(caller, args, read, sanctum::unrepeatable);
    let listed = answer(listed.await);
    let listed = listed["decisions"]["decisions"].as_array().unwrap();
    let text = |it: &Value, of: &str| it[of].as_str().unwrap().to_owned();
    let each = listed.iter().rev().map(|it| {
        let number = it["decision"].as_u64().unwrap();
        (number, text(it, "operation"), text(it, "came_to"))
    });
    each.collect()
}

/// While it waits nobody but its beginner is told that a removal was begun: not
/// by what was asked of the home, nor by a number or a place that is left out.
/// Once it is done or called off everyone of theirs reads of it.
#[tokio::test]
async fn nobody_else_is_told_of_a_removal_that_waits() {
    let it = Theft::new().await;
    let home = &it.home;
    let theirs = home.unlocks(&it.there, &it.stolen).await.caller;
    let others = [&theirs, &it.there_browser, &it.browser];
    // Something that everyone is told stands before each of what is done here,
    // and after it.
    let count = Cell::new(0);
    let told = async || {
        count.set(count.get() + 1);
        let key = a_key(&format!("Key {}", count.get()), "api_key", OTHER, 1);
        let card = asked(home.put(&it.browser, raw(key)).await);
        answer(home.says(&it.browser, card, "cancel").await);
    };
    let apart = |numbers: &[u64]| {
        let steps = numbers.windows(2).map(|two| two[1] - two[0]);
        steps.collect::<BTreeSet<_>>()
    };
    let common = |each: &[(u64, String, String)]| -> Vec<(String, String)> {
        let each = each.iter().map(|(_, of, came)| (of.clone(), came.clone()));
        each.collect()
    };
    // Each other one reads what everyone is told since, and nothing is missing:
    // what they are not told has no number of the common row. A subscription has
    // one, and is listed to nobody.
    let waits = async |since: usize| {
        let mut read = Vec::new();
        for other in others {
            let all = reads_decisions(home, other).await;
            let is_common = all[since..].iter().all(|it| it.0 % APART == 0);
            assert!(is_common, "{all:?}");
            let places = places_of(home, other).await;
            assert_eq!(apart(&places), BTreeSet::from([APART]), "{places:?}");
            read.push(common(&all[since..]));
        }
        assert!(read.iter().all(|it| *it == read[0]));
        read.swap_remove(0)
    };
    let said = |each: &[(&str, &str)]| -> Vec<(String, String)> {
        let each = each
            .iter()
            .map(|(of, came)| (of.to_string(), came.to_string()));
        each.collect()
    };
    let everyones = [("vault.put", "unsigned"), ("system.settle", "done")];
    let (begun, answered) = (("pairing.remove", "unsigned"), ("system.settle", "done"));

    told().await;
    let since = reads_decisions(home, &it.browser).await.len() - 2;
    let card = asked(home.asks_removal(&it.here, raw(it.named())).await);
    told().await;
    assert_eq!(waits(since).await, said(&everyones.repeat(2)));
    // Whoever began it reads of it, and so does everyone once it is called off.
    let its = [&everyones[..], &[begun], &everyones].concat();
    let read =
        async |who: &Caller, since: usize| common(&reads_decisions(home, who).await[since..]);
    assert_eq!(read(&it.here, since).await, said(&its));
    let hidden = reads_decisions(home, &it.here).await.swap_remove(since + 2);
    assert_ne!(hidden.0 % APART, 0);
    answer(home.says(&it.here, card, "cancel").await);
    let its = [&its[..], &[answered]].concat();
    for who in others {
        assert_eq!(read(who, since).await, said(&its));
    }

    // One that is signed for waits until it is done, and so does each answer to it
    // that its home refused.
    told().await;
    let since = reads_decisions(home, &it.browser).await.len() - 2;
    let card = asked(home.asks_removal(&it.here, raw(it.named())).await);
    let revision = home.card(&it.here, card).await.revision + 1;
    let late = raw(json!({ "card": card, "revision": revision, "verdict": "cancel" }));
    let refused = refusal_of(home.settle(&it.here, late).await);
    assert_eq!(refused.reason.as_str(), "card_changed");
    let forged = raw(json!({
        "card": card, "revision": revision - 1, "verdict": "sign", "signed": "bm90aGluZw",
    }));
    drop(refusal_of(home.settle(&it.here, forged).await));
    answer(home.signs_by_device(&it.here, &it.at_home, card).await);
    told().await;
    assert_eq!(waits(since).await, said(&everyones.repeat(2)));
    answer(home.asks_removal(&it.here, with(card, it.named())).await);
    let failed = ("system.settle", "failed");
    let refused = ("system.settle", "refused");
    let done = ("pairing.remove", "done");
    let its = [
        &everyones[..],
        &[begun, failed, refused, answered],
        &everyones,
        &[done],
    ]
    .concat();
    assert_eq!(read(&it.browser, since).await, said(&its));
}

/// Nor is it told by the numbers and places of what they are told alone
/// themselves, however often they ask for something of their own and compare.
#[tokio::test]
async fn nobody_learns_by_what_they_alone_are_told_that_another_was_told_something() {
    let it = Theft::new().await;
    let home = &it.home;
    let thief = &it.there_browser;
    let of_theirs = raw(json!({ "device": it.at_home.device_kid() }));
    let last = async || {
        let own = reads_decisions(home, thief).await.pop().unwrap();
        assert_eq!((&*own.1, &*own.2), ("pairing.remove", "unsigned"));
        own.0
    };
    // One waits already, so that nothing but what is asked is told.
    let theirs = asked(home.asks_removal(thief, of_theirs.clone()).await);
    let own = asked(home.asks_removal(&it.here, raw(it.named())).await);
    let mut mine = home.cards(&it.here).await;
    let heard = ready(mine.next()).flatten().unwrap();
    assert_eq!(heard.data.card, own);
    let (mut before, mut steps) = (last().await, BTreeSet::new());
    for _ in 0..12 {
        for _ in 0..8 {
            assert_eq!(
                asked(home.asks_removal(&it.here, raw(it.named())).await),
                own
            );
        }
        drop(home.asks_removal(thief, of_theirs.clone()).await);
        let now = last().await;
        // A subscription of anybody's has a number of the common row.
        let is_further = now / APART > before / APART;
        steps.insert(if is_further {
            now % APART
        } else {
            now - before
        });
        before = now;
    }
    // Each is a step of one, whatever was asked elsewhere, and says no number.
    assert!(
        steps.iter().all(|step| (1..=4_096).contains(step)),
        "{steps:?}"
    );
    assert!(steps.len() > 1, "{steps:?}");

    // Each hears of their own in its order, wherever the other's places are.
    answer(home.says(thief, theirs, "cancel").await);
    drop(home.asks_removal(thief, of_theirs.clone()).await);
    assert!(ready(mine.next()).is_none(), "nothing of it is heard here");
    answer(home.says(&it.here, own, "cancel").await);
    let heard = ready(mine.next()).flatten().unwrap();
    assert_eq!(
        (heard.data.card, heard.data.state),
        (own, CardState::Settled)
    );
    assert!(ready(mine.next()).is_none(), "and it is heard once");
}

/// The same of the places of cards: between two of one's own there is a step of
/// one, however many changes there were to cards that another is asked alone.
#[tokio::test]
async fn nobody_learns_by_the_places_of_their_own_cards_that_another_was_asked_something() {
    let it = Theft::new().await;
    let home = &it.home;
    let thief = &it.there_browser;
    let of_theirs = json!({ "device": it.at_home.device_kid() });
    let asks = async |who: &Caller, named: &Value| {
        let card = asked(home.asks_removal(who, raw(named.clone())).await);
        answer(home.says(who, card, "cancel").await);
    };
    asks(thief, &of_theirs).await;
    let first = places_of(home, thief).await;
    for _ in 0..8 {
        for _ in 0..4 {
            asks(&it.here, &it.named()).await;
        }
        asks(thief, &of_theirs).await;
    }
    let places = places_of(home, thief).await;
    assert_eq!(places.len(), first.len() + 16, "its own and no other");
    let steps = places[first.len() - 2..]
        .windows(2)
        .map(|two| two[1] - two[0]);
    let steps: BTreeSet<_> = steps.collect();
    assert!(
        steps.iter().all(|step| (1..=4_096).contains(step)),
        "{steps:?}"
    );
    // The owner reads theirs in their order too.
    assert!(places_of(home, &it.here).await.is_sorted());
}

/// The places of every change to a card that `caller` is told of.
async fn places_of(home: &Home, caller: &Caller) -> Vec<u64> {
    let mut changes = home.cards_after(caller, Some(0)).await;
    let mut places = Vec::new();
    while let Some(Some(event)) = ready(changes.next()) {
        places.push(event.seq.0);
        tokio::task::yield_now().await;
    }
    places
}

/// Of one that ran out everyone of theirs is told too.
#[tokio::test]
async fn a_removal_that_ran_out_is_told_of_to_everyone() {
    let it = Theft::new().await;
    let home = &it.home;
    let before = reads_decisions(home, &it.there_browser).await;
    drop(home.asks_removal(&it.here, raw(it.named())).await);
    assert_eq!(reads_decisions(home, &it.there_browser).await, before);
    home.clock.advance_ms(5 * MINUTE_MS);
    let now = reads_decisions(home, &it.there_browser).await;
    let [(_, of, came)] = &now[before.len()..] else {
        panic!("{now:?}");
    };
    assert_eq!((&**of, &**came), ("pairing.remove", "unsigned"));
}

/// The value of the fact that is called `label` on the card `caller` is asked.
async fn fact_of(home: &Home, caller: &Caller, card: CardId, label: &str) -> Option<String> {
    let facts = home.card(caller, card).await.facts.into_iter();
    facts
        .filter(|it| it.label == label)
        .map(|it| it.value)
        .next()
}

/// The card says which browsers stay signed in, whichever device goes: those
/// their person signed in themselves, but for the one they ask in.
#[tokio::test]
async fn a_removal_says_which_browsers_stay_signed_in() {
    let it = Theft::new().await;
    let home = &it.home;
    drop(home.unlocks(&it.there, &it.stolen).await);
    let says = |many: &str, one: &str| {
        Some(format!(
            "{many} where you signed in with a passkey. This CYFR cannot tell whether {one} is on this device. To be safe, press \u{201c}Sign out everywhere else\u{201d}, under Security."
        ))
    };
    for (asks, expected) in [
        (&it.browser, says("1 browser", "it")),
        (&it.here, says("2 browsers", "one of them")),
    ] {
        let card = asked(home.asks_removal(asks, raw(it.named())).await);
        assert_eq!(fact_of(home, asks, card, "Stays signed in").await, expected);
        answer(home.says(asks, card, "cancel").await);
    }
    let (home, stolen) = (super::home(), alice());
    let alone = home.alice().await;
    drop(home.lets_in_as(&alone, &stolen, STOLEN).await);
    let named = raw(json!({ "device": stolen.device_kid() }));
    let card = asked(home.asks_removal(&alone, named).await);
    assert_eq!(fact_of(&home, &alone, card, "Stays signed in").await, None);
}

/// The card that removes a device, or lets one back in, begins with the code by
/// which its person has just compared it, and has the whole key under that.
#[tokio::test]
async fn a_card_of_a_device_begins_with_its_code() {
    let it = Theft::new().await;
    let home = &it.home;
    let says = async |card: CardId| {
        let facts = home.card(&it.browser, card).await.facts;
        answer(home.says(&it.browser, card, "cancel").await);
        let at = facts.iter().position(|it| it.label == "Code").unwrap();
        let of = |nth: usize| (facts[nth].label.clone(), facts[nth].value.clone());
        assert!(facts[..at].iter().all(|it| it.label == "In"), "{facts:?}");
        [of(at), of(at + 1)]
    };
    let kid = it.stolen.device_kid();
    let named = |label: &str, value: String| (label.to_owned(), value);
    let expected = [
        named("Code", prima::device::shown_code(&kid)),
        named("Device", kid.to_string()),
    ];
    let card = asked(home.asks_removal(&it.browser, raw(it.named())).await);
    assert_eq!(says(card).await, expected);
    home.removes_device(&it.browser, &it.stolen).await;
    let card = asked(home.asks_return(&it.browser, raw(it.named())).await);
    assert_eq!(says(card).await, expected);
}

/// Whoever is asked to let a device back in is told when it was removed, and
/// where: it may be the one that was, which asks.
#[tokio::test]
async fn whoever_lets_a_device_back_in_is_told_when_and_where_it_was_removed() {
    let it = Theft::new().await;
    let home = &it.home;
    home.removes_device(&it.here, &it.stolen).await;
    for (more, since) in [
        (0, "less than a minute"),
        (1, "1 minute"),
        (1, "2 minutes"),
        (58, "1 hour"),
        (60, "2 hours"),
        (22 * 60, "1 day"),
    ] {
        home.clock.advance_ms(more * MINUTE_MS);
        let card = asked(home.asks_return(&it.there_browser, raw(it.named())).await);
        let said = fact_of(home, &it.browser, card, "Removed").await.unwrap();
        let on = format!("on \u{201c}{AT_HOME}\u{201d}");
        assert_eq!(
            said,
            format!("You removed it {on}, {since} before this was asked.")
        );
        answer(home.says(&it.browser, card, "cancel").await);
    }
}

/// The words of the refusal a device is told that says hello.
async fn turned_away(home: &Home, account: &Account) -> String {
    let refused = home.says_hello_as(account, "any name").await;
    let why = refused.map(drop).unwrap_err();
    assert_eq!(why.reason.as_str(), "device_not_let_in");
    why.message.into_owned()
}

/// Whoever comes with the key of a device that was shut out is told by what that
/// was, and how it comes back. Nobody else is.
#[tokio::test]
async fn a_device_that_was_shut_out_is_told_why_and_how_it_comes_back() {
    let it = Theft::new().await;
    let home = &it.home;
    let back =
        "Open Security in a browser or on another device, and press \u{201c}Let back in\u{201d}.";
    let nothing = turned_away(home, &bob_and_device()).await;
    assert_eq!(nothing, "This CYFR does not let this device in.");

    // Removed, by whoever was quicker: at the other computer, and in a browser.
    home.removes_device(&it.here, &it.stolen).await;
    let told = turned_away(home, &it.stolen).await;
    let on = format!("This device was removed here, on \u{201c}{AT_HOME}\u{201d}.");
    assert!(told.starts_with(&on) && told.ends_with(back), "{told}");
    home.removes_device(&it.browser, &it.at_home).await;
    let told = turned_away(home, &it.at_home).await;
    let on = format!("This device was removed here, in a browser at {ORIGIN}.");
    assert!(told.starts_with(&on), "{told}");
    // In the app on a computer, which is that computer, whichever way it came.
    home.readmits_device(&it.browser, &it.at_home).await;
    let greeted = home.says_hello_as(&it.at_home, AT_HOME).await.unwrap();
    let Greeted::LetIn(let_in) = greeted else {
        panic!("it was let back in")
    };
    let there = device_of(&let_in);
    let app = home.unlocks(&there, &it.at_home).await.caller;
    home.readmits_device(&it.browser, &it.stolen).await;
    home.removes_device(&app, &it.stolen).await;
    let told = turned_away(home, &it.stolen).await;
    let on = format!("This device was removed here, on \u{201c}{AT_HOME}\u{201d}.");
    assert!(told.starts_with(&on), "{told}");
    home.removes_device(&it.browser, &it.at_home).await;
    // Let back in it is told nothing of that any more.
    home.readmits_device(&it.browser, &it.at_home).await;
    let greeted = home.says_hello_as(&it.at_home, AT_HOME).await.unwrap();
    assert!(matches!(greeted, Greeted::LetIn(_)));

    // One that the stolen computer had let in goes with it, once that is taken
    // from the account, and is told that.
    home.readmits_device(&it.browser, &it.stolen).await;
    home.removes_device(&it.browser, &it.at_home).await;
    let greeted = home.says_hello_as(&it.stolen, STOLEN).await.unwrap();
    let Greeted::LetIn(there) = greeted else {
        panic!("it is let in");
    };
    home.readmits_device(&device_of(&there), &it.at_home).await;
    let mut gone = it.stolen.clone();
    gone.log = home.directory.log_of(&gone.identifier);
    let without = gone.without_its_device("alice-recovery");
    home.directory.serve(&gone.identifier, without);
    let told = turned_away(home, &it.at_home).await;
    let with = format!(
        "\u{201c}{STOLEN}\u{201d} let this device in, and its key is gone from your account."
    );
    assert!(told.starts_with(&with) && told.ends_with(back), "{told}");
}

/// Of a device that it does not know why it is out, the home says how it comes
/// back all the same.
#[tokio::test]
async fn a_device_that_is_out_for_no_known_reason_is_told_how_it_comes_back() {
    let home = home_in_a_file();
    let (me, alice) = (home.alice().await, alice());
    home.lets_device_in(&me, &alice).await;
    home.removes_device(&me, &alice).await;
    let (folder, _) = home.file.as_ref().unwrap();
    arca::testkit::by_hand(&folder.0, "UPDATE sanctum_devices SET ended_by = NULL");
    let told = turned_away(&home, &alice).await;
    assert_eq!(
        told,
        "This device is let in here no more. Open Security in a browser or on another device, and press \u{201c}Let back in\u{201d}."
    );
}

/// The card says which devices the one that is to go had let in, since they stay,
/// however many somebody let in to have it say more than it has room for.
#[tokio::test]
async fn a_removal_names_what_the_device_had_let_in() {
    let it = Theft::new().await;
    let home = &it.home;
    let says = async || {
        let card = asked(home.asks_removal(&it.browser, raw(it.named())).await);
        let shown = home.card(&it.browser, card).await;
        answer(home.says(&it.browser, card, "cancel").await);
        let said = shown
            .facts
            .into_iter()
            .find(|it| it.label == "Let in from it");
        said.map(|it| it.value)
    };
    assert_eq!(says().await, None);
    let mut names = Vec::new();
    for nth in 0..7 {
        let name = format!("theirs {nth}");
        let other = home.adds_device(alice(), "alice-recovery");
        home.lets_in_as(&it.there, &other, &name).await;
        names.push(name);
    }
    let said = says().await.unwrap();
    assert!(said.ends_with(" and 2 more. They stay let in. Remove what is not yours too."));
    assert_eq!(
        names.iter().filter(|name| said.contains(&**name)).count(),
        5
    );
}
