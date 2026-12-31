// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is used again by its person's signature, and what they read before it.

use compendium::ops::{EntryDeactivateAnswer, EntryHandlers};
use prima::CardId;
use prima::teller::CredentialKind;
use sanctum::ops::{SystemHandlers, SystemReenable};
use sanctum::testing::store;

use super::webhooks::{makes, pushing, secret};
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
    hook::held(home, hook::LEAST).await;
    let kept = secret(6, true);
    store(&home.sanctum, home.me, CredentialKind::Signing, kept).await;
    let args = pushing("local:hook/api#push", json!({ "branch": "main" }));
    let waits = makes(home, browser, &args, None).await;
    let card = waits.unwrap_err().card().unwrap();
    signs(&home.sanctum, browser, card).await;
    makes(home, browser, &args, Some(card)).await.unwrap();
    let listed = asks!(home, browser, WebhookList, json!({}), WebhookHandlers::list);
    let WebhookListAnswer::Webhooks { webhooks, .. } = listed.unwrap();
    webhooks[0].webhook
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
    for (id, expected) in [
        (
            schedule,
            facts(&[
                ("What", "The schedule “Fetch”"),
                ("When", "0 8 * * * at UTC+00:00"),
                ("Starts", "api#fetch of r:local.http"),
                ("Version in use", "r:local.http:2.0.4"),
                ("With", fetched),
            ]),
        ),
        (
            written,
            facts(&[
                ("What", "The schedule “Say it”"),
                ("When", "0 8 * * * at UTC+00:00"),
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
        assert_eq!(said(&home, &browser, card).await, expected);
        assert!(!acts(&home, id).await);
        signs(&home.sanctum, &browser, card).await;
        uses_again(&home, &browser, id, Some(card)).await.unwrap();
        assert!(acts(&home, id).await);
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
    assert!(says.contains(&("When".to_owned(), "0 9 * * * at UTC+00:00".to_owned())));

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
