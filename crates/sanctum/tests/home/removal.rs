// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Taking a device away. It is asked of whoever began it, and of nobody else:
//! the one that is to go hears nothing of it, and holds nothing up.

use prima::confirm::Reference;
use sanctum::Greeted;
use sanctum::ops::SystemCard;
use sanctum::ops::system::AnsweredOnKind;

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

/// A computer that is locked meanwhile, or whose session somebody else ends,
/// goes on with it in its next.
#[tokio::test]
async fn a_removal_outlasts_the_sessions_of_the_device_that_began_it() {
    let it = Theft::new().await;
    let home = &it.home;
    let first = home.unlocks(&it.here, &it.at_home).await.caller;
    let card = asked(home.asks_removal(&first, raw(it.named())).await);
    let theirs = home.unlocks(&it.there, &it.stolen).await.caller;
    home.ends_session_of(&theirs, &first).await;
    let again = home.unlocks(&it.here, &it.at_home).await.caller;
    answer(home.signs_by_device(&again, &it.at_home, card).await);
    home.ends_session_of(&theirs, &again).await;
    let last = home.unlocks(&it.here, &it.at_home).await.caller;
    answer(home.asks_removal(&last, with(card, it.named())).await);
    assert!(home.probe(&it.there, raw(json!({}))).await.is_err());
}

/// One that was begun in a browser goes with its session, whoever ends that, and
/// is nobody else's then either.
#[tokio::test]
async fn a_removal_that_was_begun_in_a_browser_goes_with_its_session() {
    let it = Theft::new().await;
    let home = &it.home;
    let card = asked(home.asks_removal(&it.browser, raw(it.named())).await);
    let shown = home.card(&it.browser, card).await;
    home.ends_session_of(&it.there_browser, &it.browser).await;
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
    let back = "choose \u{201c}Let back in\u{201d} under Security.";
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
    let with =
        format!("\u{201c}{STOLEN}\u{201d} that had let this device in was taken from your account");
    assert!(told.starts_with(&with) && told.ends_with(back), "{told}");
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
