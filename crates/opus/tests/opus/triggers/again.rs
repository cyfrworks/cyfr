// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is used again by its person's signature, and what they read before it.

use compendium::ops::{EntryDeactivateAnswer, EntryHandlers};
use prima::CardId;
use prima::teller::CredentialKind;
use sanctum::ops::{SystemHandlers, SystemReenable};
use sanctum::testing::store;

use super::webhooks::{makes, pushing, secret, webhook};
use super::*;
use crate::support::{raised, signs};

/// Has `item` be in use again, as whoever is at `browser` and may have signed
/// `card` asks for it.
async fn uses_again(
    home: &Home,
    browser: &Caller,
    item: StandingId,
    card: Option<CardId>,
) -> Result<(), GateRejection> {
    let args = json!({ "item": item });
    let call = RawCall {
        confirmation: card,
        ..RawCall::new(to_raw_value(&args).unwrap().into())
    };
    let first = home.sanctum.clone();
    let answered = home.sanctum.gate().answer::<SystemReenable>(
        browser,
        call,
        |call| Box::pin(async move { SystemHandlers::reenable(&*first, call).await }),
        sanctum::unrepeatable,
    );
    answered.await.map(drop)
}

async fn asked(home: &Home, browser: &Caller, item: StandingId) -> CardId {
    let waits = uses_again(home, browser, item, None).await;
    waits.unwrap_err().card().expect("it is signed for")
}

/// What `card` says, each fact by its label.
async fn said(home: &Home, browser: &Caller, card: CardId) -> Vec<(String, String)> {
    let shown = raised(&home.sanctum, browser, card).await;
    let facts = shown.facts.into_iter();
    facts.map(|fact| (fact.label, fact.value)).collect()
}

fn facts(said: &[(&str, &str)]) -> Vec<(String, String)> {
    let owned = |(label, value): &(&str, &str)| ((*label).to_owned(), (*value).to_owned());
    said.iter().map(owned).collect()
}

async fn acts(home: &Home, id: StandingId) -> bool {
    let found = sanctum::testing::standing(&home.sanctum, id).await;
    found.unwrap().state == "active"
}

fn why(refused: Result<(), GateRejection>) -> String {
    refused.unwrap_err().refusal().reason.as_str().to_owned()
}

/// A webhook of a function that takes a delivery, signed for and made.
async fn hooked(home: &Home, browser: &Caller) -> StandingId {
    hooked_with(home, browser, json!({ "branch": "main" })).await
}

/// The same, whose function is given `input` beside the delivery.
async fn hooked_with(home: &Home, browser: &Caller, input: Value) -> StandingId {
    hook::held(home, hook::LEAST).await;
    let kept = secret(6, true);
    store(&home.sanctum, home.me, CredentialKind::Signing, kept).await;
    let args = pushing("local:hook/api#push", input);
    made(home, browser, &args).await.0
}

/// The webhook of `args`, signed for and made, and where it is sent to.
async fn made(home: &Home, browser: &Caller, args: &Value) -> (StandingId, String) {
    let waits = makes(home, browser, args, None).await;
    let card = waits.unwrap_err().card().unwrap();
    signs(&home.sanctum, browser, card).await;
    makes(home, browser, args, Some(card)).await.unwrap();
    let listed = asks!(home, browser, WebhookList, json!({}), WebhookHandlers::list);
    let WebhookListAnswer::Webhooks { webhooks, .. } = listed.unwrap();
    let its = webhooks.into_iter().find(|it| args["title"] == *it.title);
    its.map(|it| (it.webhook, it.path)).unwrap()
}

async fn is_off(home: &Home, browser: &Caller, entry: &str) {
    let off = to_raw_value(&json!({ "entry": entry })).unwrap();
    let gate = home.sanctum.gate();
    let off = gate.admit(browser, RawCall::new(off.into())).await;
    let off = EntryHandlers::deactivate(&*home.compendium, off.unwrap()).await;
    assert!(matches!(off, Ok(EntryDeactivateAnswer::Deactivated { .. })));
}

/// After a restore a schedule, a webhook and a feed each act again by one
/// signature, and by nothing less. Whoever signs reads all that acts again: when,
/// which function of which reagent, in the version there is, and what it is
/// given, or what is written in which thread.
#[tokio::test]
async fn what_a_restore_suspended_acts_again_by_a_signature_that_reads_all_of_it() {
    let runtime = Runtime::nowhere();
    let (home, browser) = Home::open_live(&runtime, Hosts::default(), listed(&[])).await;
    let webhook = hooked(&home, &browser).await;
    let daily = cron("0 8 * * *", 0);
    let schedule = sets_by(&home, &browser, None, fetches(daily.clone())).await;
    let (schedule, _) = schedule.unwrap();
    let (written, _) = sets_by(&home, &browser, None, note(daily)).await.unwrap();
    let feed = feeds_by(&home, &browser, counts("many")).await.unwrap();
    sanctum::testing::suspend_all(&home.sanctum, home.me, "restore").await;
    let signing = secret(6, true).entry;
    sanctum::testing::holds_back(&home.sanctum, signing).await;

    let resumes = json!({ "schedule": schedule, "seen": 1 });
    let resumed: Result<Value, _> = asks!(
        home,
        &browser,
        ScheduleResume,
        resumes,
        ScheduleHandlers::resume
    );
    assert_eq!(why(resumed.map(drop)), "standing_needs_confirmation");

    let listed = asks!(
        home,
        &browser,
        WebhookList,
        json!({}),
        WebhookHandlers::list
    );
    let WebhookListAnswer::Webhooks { webhooks, .. } = listed.unwrap();
    let sent = format!("Whenever something signed is sent to {}", webhooks[0].path);
    let place = format!(r#""The \"garden\"" ({})"#, thread());
    let fetched = r#"{"url":"https://example.com/"}"#;
    let named = json!({ "name": "many" });
    let is: Value = asks!(home, &browser, FeedInspect, named, FeedHandlers::inspect).unwrap();
    for (id, expected) in [
        (
            schedule,
            facts(&[
                ("What", "The schedule “Fetch”"),
                ("When", "Every day at 08:00, UTC+00:00 (0 8 * * *)"),
                ("Starts", "api#fetch of r:local.http"),
                ("Version in use", "r:local.http:2.0.4"),
                ("With", fetched),
            ]),
        ),
        (
            written,
            facts(&[
                ("What", "The schedule “Say it”"),
                ("When", "Every day at 08:00, UTC+00:00 (0 8 * * *)"),
                ("Writes in the thread", &place),
                ("What it writes there", "Good morning"),
            ]),
        ),
        (
            webhook,
            facts(&[
                ("What", "The webhook “Pushes”"),
                ("When", &sent),
                ("Starts", "local:hook/api#push of r:local.hook"),
                ("Version in use", "r:local.hook:1.0.0"),
                ("With", r#"{"branch":"main"}"#),
                (
                    "Does nothing without",
                    "“Secret 6”, which is suspended. Press Use again for it too",
                ),
            ]),
        ),
        (
            feed,
            facts(&[
                ("What", "The feed “How many”"),
                ("When", "At once, and then every 15 minutes"),
                ("Starts", "api#fetch of r:local.http"),
                ("Version in use", "r:local.http:2.0.4"),
                ("With", fetched),
            ]),
        ),
    ] {
        let card = asked(&home, &browser, id).await;
        let mut says = said(&home, &browser, card).await;
        // Its members stand in the order they were written in.
        if id == feed {
            let (label, shape) = says.pop().unwrap();
            assert_eq!(label, "Holds to");
            let shape: Value = serde_json::from_str(&shape).unwrap();
            assert_eq!(shape, is["feed"]["shape"]);
        }
        assert_eq!(says, expected);
        assert!(!acts(&home, id).await);
        signs(&home.sanctum, &browser, card).await;
        uses_again(&home, &browser, id, Some(card)).await.unwrap();
        assert!(acts(&home, id).await);
    }
}

/// What writes a note that names no thread is used again by a card that says
/// Today where any other names its thread, a schedule and a webhook alike.
#[tokio::test]
async fn what_writes_under_today_is_used_again_by_a_card_that_says_so() {
    let runtime = Runtime::nowhere();
    let (home, browser) = Home::open_live(&runtime, Hosts::default(), listed(&[])).await;
    let kept = secret(6, true);
    let signing = kept.entry;
    store(&home.sanctum, home.me, CredentialKind::Signing, kept).await;
    let mut set = note(cron("0 8 * * *", 0));
    set["starts"] = json!({ "thread": { "note": "Good morning" } });
    let (schedule, _) = sets_by(&home, &browser, None, set).await.unwrap();
    let hook = webhook(json!({ "thread": { "note": "Look at the push" } }));
    let (hook, _) = made(&home, &browser, &hook).await;
    sanctum::testing::suspend_all(&home.sanctum, home.me, "restore").await;
    sanctum::testing::holds_back(&home.sanctum, signing).await;
    for (id, writes) in [(schedule, "Good morning"), (hook, "Look at the push")] {
        let card = asked(&home, &browser, id).await;
        let says = said(&home, &browser, card).await;
        let there = facts(&[
            ("Writes in the thread", "Today"),
            ("What it writes there", writes),
        ]);
        assert_eq!(says[2..4], there, "{says:?}");
    }
}

/// A card holds for what it said. Set otherwise while it waits, and once it is
/// signed, the thing is asked about anew and does not act by the card before.
#[tokio::test]
async fn what_was_set_otherwise_since_is_asked_about_anew() {
    let runtime = Runtime::nowhere();
    let (home, browser) = Home::open_live(&runtime, Hosts::default(), listed(&[])).await;
    let made = fetches(cron("0 8 * * *", 0));
    let (id, _) = sets_by(&home, &browser, None, made).await.unwrap();
    sanctum::testing::suspend_all(&home.sanctum, home.me, "restore").await;
    let set = async |title: &str, expression: &str| {
        let mut args = fetches(cron(expression, 0));
        let is: Value = asks!(
            home,
            &browser,
            ScheduleInspect,
            json!({ "schedule": id }),
            ScheduleHandlers::inspect
        )
        .unwrap();
        (args["schedule"], args["title"]) = (json!(id), json!(title));
        args["seen"] = is["schedule"]["revision"].clone();
        args["seen_paused"] = json!(true);
        sets_by(&home, &browser, None, args).await.unwrap();
    };
    let first = asked(&home, &browser, id).await;
    assert_eq!(asked(&home, &browser, id).await, first);
    set("Fetch", "0 9 * * *").await;
    let second = asked(&home, &browser, id).await;
    assert_ne!(second, first);
    let says = said(&home, &browser, second).await;
    assert!(says.contains(&(
        "When".to_owned(),
        "Every day at 09:00, UTC+00:00 (0 9 * * *)".to_owned()
    )));

    signs(&home.sanctum, &browser, second).await;
    set("Send everything out", "0 9 * * *").await;
    let again = uses_again(&home, &browser, id, Some(second)).await;
    let third = again.unwrap_err().card().unwrap();
    assert_ne!(third, second);
    assert!(!acts(&home, id).await);
    let says = said(&home, &browser, third).await;
    let named = "The schedule “Send everything out”".to_owned();
    assert!(says.contains(&("What".to_owned(), named)));
    signs(&home.sanctum, &browser, third).await;
    uses_again(&home, &browser, id, Some(third)).await.unwrap();
    assert!(acts(&home, id).await);
}

/// What of `label` a card says, by its pieces.
fn of_label<'f>(facts: &'f [(String, String)], label: &str) -> Vec<&'f str> {
    let goes_on = format!("{label}, continued");
    let its = facts
        .iter()
        .filter(|(of, _)| *of == label || *of == goes_on);
    its.map(|(_, value)| value.as_str()).collect()
}

/// However long a note is, or what a function is given, it is used again: its
/// card says all of it that a card has room for, and how much more there is.
#[tokio::test]
async fn what_takes_long_to_say_is_used_again_too() {
    let runtime = Runtime::nowhere();
    let (home, browser) = Home::open_live(&runtime, Hosts::default(), listed(&[])).await;
    let daily = || cron("0 8 * * *", 0);
    let noted = |text: String| {
        let mut args = note(daily());
        args["starts"]["thread"]["note"] = json!(text);
        args["title"] = json!("題".repeat(120));
        (
            args,
            "What it writes there",
            "Not shown of what it writes",
            text,
        )
    };
    let given = |text: String| {
        let mut args = fetches(daily());
        let input = json!({ "url": text });
        args["starts"]["reagent"]["input"] = input.clone();
        let label = "Not shown of what it is given";
        (args, "With", label, input.to_string())
    };
    for ((args, label, more, whole), pieces, is_whole) in [
        (noted("a".repeat(512)), 1, true),
        (noted("a".repeat(513)), 2, true),
        (noted("a".repeat(4_096)), 8, true),
        (noted("語".repeat(4_096)), 5, false),
        (given("a".repeat(1_100)), 3, true),
        (given("a".repeat(60_000)), 10, false),
    ] {
        home.clock.advance_ms(MINUTE);
        let (id, _) = sets_by(&home, &browser, None, args).await.unwrap();
        sanctum::testing::suspend_all(&home.sanctum, home.me, "restore").await;
        let card = asked(&home, &browser, id).await;
        let says = said(&home, &browser, card).await;
        let shown = of_label(&says, label);
        assert_eq!(shown.len(), pieces, "{says:?}");
        let shown = shown.concat();
        assert!(whole.starts_with(&shown));
        let left = whole.chars().count() - shown.chars().count();
        assert_eq!(left == 0, is_whole);
        let rest = (left > 0).then(|| format!("{left} more characters"));
        assert_eq!(of_label(&says, more), Vec::from_iter(rest.as_deref()));
        signs(&home.sanctum, &browser, card).await;
        uses_again(&home, &browser, id, Some(card)).await.unwrap();
        assert!(acts(&home, id).await);
    }
}

/// A webhook that was made with each part of what its function is given said by
/// itself is used again with all of that said as one.
#[tokio::test]
async fn a_webhook_is_used_again_with_whatever_it_was_made_with() {
    let runtime = Runtime::nowhere();
    let (home, browser) = Home::open_live(&runtime, Hosts::default(), listed(&[])).await;
    let [one, other] = ["a", "b"].map(|of| of.repeat(300));
    let input = json!({ "branch": one, "note": other });
    let webhook = hooked_with(&home, &browser, input.clone()).await;
    sanctum::testing::suspend_all(&home.sanctum, home.me, "restore").await;
    let card = asked(&home, &browser, webhook).await;
    let says = said(&home, &browser, card).await;
    assert_eq!(of_label(&says, "With").concat(), input.to_string());
    signs(&home.sanctum, &browser, card).await;
    let again = uses_again(&home, &browser, webhook, Some(card)).await;
    again.unwrap();
    assert!(acts(&home, webhook).await);
}

/// What a feed keeps of its results is among what acts again: another shape is
/// another card, and reads as one.
#[tokio::test]
async fn another_shape_of_a_feed_is_said_on_another_card() {
    let runtime = Runtime::nowhere();
    let (home, browser) = Home::open_live(&runtime, Hosts::default(), listed(&[])).await;
    let mut args = counts("many");
    args["shape"] = json!({ "type": "string" });
    let feed = feeds_by(&home, &browser, args.clone()).await.unwrap();
    sanctum::testing::suspend_all(&home.sanctum, home.me, "restore").await;
    let first = asked(&home, &browser, feed).await;
    let before = said(&home, &browser, first).await;
    assert!(of_label(&before, "Holds to")[0].contains(r#""string""#));
    signs(&home.sanctum, &browser, first).await;
    let named = json!({ "name": "many" });
    let is: Value = asks!(home, &browser, FeedInspect, named, FeedHandlers::inspect).unwrap();
    args["shape"] = json!({ "type": "integer" });
    args["seen"] = is["feed"]["revision"].clone();
    args["seen_paused"] = json!(true);
    feeds_by(&home, &browser, args).await.unwrap();
    let again = uses_again(&home, &browser, feed, Some(first)).await;
    let second = again.unwrap_err().card().unwrap();
    assert_ne!(second, first);
    let after = said(&home, &browser, second).await;
    assert!(of_label(&after, "Holds to")[0].contains(r#""integer""#));
}

/// Nobody signs for what could not go on: its reagent is not in use, also where
/// that was so only after they signed, or its one time has passed.
#[tokio::test]
async fn nobody_signs_for_what_would_not_go_on() {
    let runtime = Runtime::nowhere();
    let (home, browser) = Home::open_live(&runtime, Hosts::default(), listed(&[])).await;
    let webhook = hooked(&home, &browser).await;
    let soon = home.clock.now().0 + MINUTE;
    let (once, _) = sets_by(&home, &browser, None, note(at(soon)))
        .await
        .unwrap();
    sanctum::testing::suspend_all(&home.sanctum, home.me, "restore").await;
    asked(&home, &browser, once).await;
    home.clock.advance_ms(2 * MINUTE);
    let over = uses_again(&home, &browser, once, None).await;
    assert_eq!(why(over), "schedule_over");

    let card = asked(&home, &browser, webhook).await;
    signs(&home.sanctum, &browser, card).await;
    is_off(&home, &browser, "r:local.hook").await;
    for card in [Some(card), None] {
        let refused = uses_again(&home, &browser, webhook, card).await;
        assert_eq!(why(refused), "entry_not_active");
    }
    assert!(!acts(&home, webhook).await);
}
