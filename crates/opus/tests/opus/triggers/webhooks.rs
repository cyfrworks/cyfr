// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A webhook as whoever sends to it meets one.

use std::collections::BTreeSet;

use compendium::ops::entry::EntryInspectWebhookIs;
use compendium::ops::{
    EntryDeactivateAnswer, EntryHandlers, EntryInspectAnswer, EntryRemoveAnswer,
};
use opus::WEBHOOK_RECEIVED;
use opus::ops::WebhookCreate;
use prima::dest::{Destination, Scheme};
use prima::digest::Digest;
use prima::teller::{CredentialKind, Job};
use prima::{CardId, EntryId};
use sanctum::VaultEntry;
use sanctum::ops::{SystemHandlers, SystemReenable};
use sanctum::testing::store;

use super::*;
use crate::support::{raised, settles, signs};

const SIGNED: &str = "sha256=ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";

fn sent() -> Value {
    json!({ "header": "X-Hub-Signature-256", "prefix": "sha256=", "delivery": "X-GitHub-Delivery" })
}

fn webhook(starts: Value) -> Value {
    let entry = EntryId::mint(1, [6; 10]);
    json!({ "title": "Pushes", "signed_with": entry, "sent": sent(), "starts": starts })
}

/// One that writes a note.
pub fn noting() -> Value {
    webhook(json!({ "thread": { "thread": thread(), "note": "Look at the push" } }))
}

/// One that starts a function which takes a delivery.
fn pushing(function: &str, input: Value) -> Value {
    webhook(json!({ "reagent": { "entry": "r:local.hook", "function": function, "input": input } }))
}

/// What `entry.inspect` says of a webhook that is to start `function` of
/// `entry`: whether it may, what was looked at, and which may.
async fn told(
    home: &Home,
    entry: &str,
    function: &str,
) -> (EntryInspectWebhookIs, Option<String>, Vec<String>) {
    let args = to_raw_value(&json!({ "entry": entry, "webhook": function })).unwrap();
    let (me, gate) = (me(home), home.sanctum.gate());
    let call = gate.admit(&me, RawCall::new(args.into()));
    let answer = EntryHandlers::inspect(&*home.compendium, call.await.unwrap()).await;
    let EntryInspectAnswer::Webhook {
        fills,
        is,
        digest,
        others,
        ..
    } = answer.unwrap()
    else {
        panic!("of a webhook")
    };
    assert_eq!(fills, "webhook");
    (is, digest, others)
}

/// Its person is told before they sign what the home would say after.
#[tokio::test]
async fn what_a_person_is_told_of_a_webhook_is_what_making_one_comes_to() {
    use EntryInspectWebhookIs::{Takes, TakesNone, Unknown, Unused};
    let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
    hook::held(&home, hook::LEAST).await;
    // It is one reagent, by whichever of its names and functions.
    let (_, content, _) = told(&home, "r:local.hook", "local:hook/api#push").await;
    assert!(content.is_some());
    let named = |entry: &str, function: &str| {
        let mut args = pushing(function, json!({}));
        args["starts"]["reagent"]["entry"] = json!(entry);
        args
    };
    let agree = async |entry: &str, all: [(&str, EntryInspectWebhookIs, Option<&str>); 5]| {
        for (function, is, refused) in all {
            let function = format!("local:hook/api#{function}");
            let (told, digest, others) = told(&home, entry, &function).await;
            assert_eq!(told, is, "{entry} {function}");
            assert_eq!(digest, content.clone().filter(|_| is != Unused));
            let others: Vec<_> = others.iter().map(String::as_str).collect();
            let all: &[&str] = if is == Unused {
                &[]
            } else {
                &["local:hook/api#push"]
            };
            assert_eq!(others, all);
            let made = creates(&home, None, named(entry, &function)).await;
            let why = made
                .err()
                .map(|why| why.refusal().reason.as_str().to_owned());
            assert_eq!(why.as_deref(), refused, "{entry} {function}");
        }
    };
    for entry in ["r:local.hook", "r:local.hook:1.0.0"] {
        let all = [
            ("push", Takes, None),
            ("pushes", TakesNone, Some("function_takes_no_delivery")),
            ("holds", Unknown, Some("function_unknown")),
            ("pull", Unknown, Some("function_unknown")),
            ("", Unknown, Some("function_unknown")),
        ];
        agree(entry, all).await;
    }
    let off = to_raw_value(&json!({ "entry": "r:local.hook" })).unwrap();
    let (me, gate) = (me(&home), home.sanctum.gate());
    let off = gate.admit(&me, RawCall::new(off.into()));
    let off = EntryHandlers::deactivate(&*home.compendium, off.await.unwrap()).await;
    assert!(matches!(off, Ok(EntryDeactivateAnswer::Deactivated { .. })));
    for entry in ["r:local.hook", "r:local.hook:1.0.0"] {
        let all = ["push", "pushes", "holds", "pull", ""];
        agree(entry, all.map(|it| (it, Unused, Some("entry_not_active")))).await;
    }
}

/// What was looked at is what is asked for: another that is in use by the time
/// it is made is one nobody looked at, though it would do. So is one that was
/// removed and made again under the same version.
#[tokio::test]
async fn a_webhook_is_not_made_of_another_reagent_than_was_looked_at() {
    let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
    let push = "local:hook/api#push";
    let looks = async || {
        let (is, digest, _) = told(&home, "r:local.hook", push).await;
        assert_eq!(is, EntryInspectWebhookIs::Takes);
        digest.unwrap()
    };
    let makes = async |digest: &str| {
        let mut args = pushing(push, json!({}));
        args["digest"] = json!(digest);
        creates(&home, None, args).await.map(drop)
    };
    hook::held(&home, hook::LEAST).await;
    let first = looks().await;
    makes(&first).await.unwrap();
    for (manifest, wit) in [
        (hook::most(), hook::WIT.to_owned()),
        (
            hook::LEAST.to_owned(),
            hook::WIT.replace("branch: string", "branch: u32"),
        ),
    ] {
        removes_hook(&home).await;
        home.holds_component("hook", &manifest, &wit).await;
        let now = looks().await;
        assert_ne!(now, first);
        let refused = makes(&first).await.unwrap_err();
        assert_eq!(refused.refusal().reason.as_str(), "entry_changed");
        makes(&now).await.unwrap();
    }
    // The very same, made again, is what was looked at.
    removes_hook(&home).await;
    hook::held(&home, hook::LEAST).await;
    makes(&first).await.unwrap();
}

/// A person chooses among all of them, whichever answer they are in.
#[tokio::test]
async fn every_function_that_a_webhook_may_start_is_told_some_at_a_time() {
    let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
    let push = "push: func(webhook: webhook-request, branch: string) -> string;";
    let more = |n| format!("    push-n{n}: func(webhook: webhook-request) -> string;\n");
    let all: String = (0..129).map(more).collect();
    let wit = hook::WIT.replacen(push, &format!("{push}\n{all}"), 1);
    home.holds_component("hook", hook::LEAST, &wit).await;
    let page = async |from: Option<u64>| {
        let mut args = json!({ "entry": "r:local.hook", "webhook": "none" });
        if let Some(from) = from {
            args["from"] = json!(from);
        }
        let (me, gate) = (me(&home), home.sanctum.gate());
        let call = gate.admit(&me, RawCall::new(to_raw_value(&args).unwrap().into()));
        let answer = EntryHandlers::inspect(&*home.compendium, call.await.unwrap()).await;
        let EntryInspectAnswer::Webhook { others, next, .. } = answer.unwrap() else {
            panic!("of a webhook")
        };
        (others, next)
    };
    let (mut found, mut pages, mut from) = (BTreeSet::new(), Vec::new(), None);
    loop {
        let (others, next) = page(from).await;
        pages.push(others.len());
        found.extend(others);
        from = next;
        if from.is_none() {
            break;
        }
    }
    assert_eq!(pages, [64, 64, 2]);
    assert_eq!(found.len(), 130);
    for named in ["push", "push-n0", "push-n128"] {
        assert!(
            found.contains(&format!("local:hook/api#{named}")),
            "{named}"
        );
    }
    // What each of them takes is told of the very same.
    let (_, digest, _) = told(&home, "r:local.hook", "none").await;
    let args = to_raw_value(&json!({ "entry": "r:local.hook", "functions": true })).unwrap();
    let (me, gate) = (me(&home), home.sanctum.gate());
    let call = gate.admit(&me, RawCall::new(args.into()));
    let answer = EntryHandlers::inspect(&*home.compendium, call.await.unwrap()).await;
    let EntryInspectAnswer::Functions { digest: of, .. } = answer.unwrap() else {
        panic!("its functions")
    };
    assert_eq!(digest, Some(of));
    // The very last of a page is the last there is.
    assert_eq!(page(Some(66)).await.0.len(), 64);
    assert_eq!(page(Some(66)).await.1, None);
    assert_eq!(page(Some(500)).await, (Vec::new(), None));
}

/// Removes every version of the reagent, as its person does.
async fn removes_hook(home: &Home) {
    let args = to_raw_value(&json!({ "entry": "r:local.hook" })).unwrap();
    let (me, gate) = (me(home), home.sanctum.gate());
    let call = gate.admit(&me, RawCall::new(args.into()));
    let gone = EntryHandlers::remove(&*home.compendium, call.await.unwrap()).await;
    assert!(matches!(gone, Ok(EntryRemoveAnswer::Removed { .. })));
}

/// What GitHub sends beside a body, and what it never should.
fn headers(delivery: &str) -> Vec<(String, String)> {
    let headers = [
        ("Host", "home.example"),
        ("User-Agent", "GitHub-Hookshot/1"),
        ("Content-Type", "application/json"),
        ("X-GitHub-Event", "push"),
        ("X-GitHub-Delivery", delivery),
        ("X-Hub-Signature-256", SIGNED),
        ("Authorization", "Bearer of-theirs"),
    ];
    let owned = headers.map(|(name, value)| (name.to_owned(), value.to_owned()));
    owned.to_vec()
}

fn slug(path: &str) -> String {
    path.strip_prefix("/hooks/").unwrap().to_owned()
}

/// Whoever sent it is told no more than this, whatever is wrong.
fn is_nobodys(received: Result<Received, Refusal>) {
    let why = received.unwrap_err();
    assert_eq!(
        (why.class, why.reason.as_str()),
        (Class::Unauthenticated, "delivery_refused")
    );
}

#[tokio::test]
async fn a_delivery_starts_a_run_that_is_given_all_that_may_be_known_of_it() {
    let mut worker = Worker::serve();
    let custody = FakeCustody::default();
    let home = home(&worker.runtime, custody.clone()).await;
    hook::held(&home, hook::LEAST).await;
    let made = pushing("local:hook/api#push", json!({ "branch": "main" }));
    let (id, path) = creates(&home, Some("k1"), made.clone()).await.unwrap();
    assert_eq!(
        creates(&home, Some("k1"), made).await.unwrap(),
        (id, path.clone())
    );
    let (slug, body) = (slug(&path), "{\"ref\": \"main\",\r\n \"é\": 1}");
    assert_eq!(slug.len(), 24);
    let webhooks = home.opus.webhooks();
    let received = webhooks.receive(&slug, body.into(), headers("d-1")).await;
    assert_eq!(received, Ok(Received::New));

    // The teller was asked about the very bytes that came, with the MAC the
    // header held and nothing of what stood before it.
    let asked = custody.asked();
    let [(Job::Verify { signature, .. }, bytes)] = &asked[..] else {
        panic!("it was asked once");
    };
    assert_eq!(bytes, body.as_bytes());
    let mac = prima::testkit::unhex(&json!(SIGNED.strip_prefix("sha256=").unwrap()));
    assert_eq!(*signature, prima::b64::encode_url(&mac));

    assert_eq!(home.tasks.settle().await, ["opus.hand_out"]);
    let started = worker.started.recv().await.unwrap();
    let call = value(&started.input);
    let given = call
        .get("args")
        .and_then(|args| args.get("webhook"))
        .unwrap();
    let text = |name: &str| given.get(name).and_then(|it| it.as_text()).unwrap();
    assert_eq!((text("body"), text("body-json")), (body, body));
    assert_eq!(
        (text("webhook-slug"), text("webhook-name")),
        (slug.as_str(), "Pushes")
    );
    assert_eq!(text("received-at"), "2026-09-13T13:14:09.602Z");
    assert!(text("request-id").starts_with("req_") && text("request-id").len() > 20);
    let passed = value(
        r#"[["user-agent","GitHub-Hookshot/1"],["content-type","application/json"],
        ["x-github-event","push"],["x-github-delivery","d-1"]]"#,
    );
    assert_eq!(given.get("headers"), Some(&passed));
    assert_eq!(given.as_object().unwrap().len(), 7);
    let branch = call.get("args").and_then(|args| args.get("branch"));
    assert_eq!(branch.and_then(|it| it.as_text()), Some("main"));

    let (listed, _) = webhooks_of(&home, json!({})).await;
    let last = listed[0].last.as_ref().unwrap();
    assert_eq!((&listed[0].path, last.at), (&path, home.clock.now().0));
    let run = home.run(last.run.unwrap()).await.unwrap();
    assert_eq!((run.origin, run.standing), (Origin::Webhook, Some(id)));

    // A body that is no JSON is told so, and given all the same.
    let received = webhooks
        .receive(&slug, b"ref=main".to_vec(), headers("d-2"))
        .await;
    assert_eq!(received, Ok(Received::New));
    home.tasks.settle().await;
    let started = value(&worker.started.recv().await.unwrap().input);
    let given = started
        .get("args")
        .and_then(|args| args.get("webhook"))
        .unwrap();
    assert_eq!(given.get("body-json"), Some(&value("null")));
}

#[tokio::test]
async fn a_delivery_sent_twice_at_once_starts_one_run() {
    let mut worker = Worker::serve();
    let home = home(&worker.runtime, FakeCustody::default()).await;
    hook::held(&home, hook::LEAST).await;
    let made = pushing("local:hook/api#push", json!({ "branch": "main" }));
    let (_, path) = creates(&home, None, made).await.unwrap();
    let slug = slug(&path);
    let webhooks = home.opus.webhooks();
    let send = |delivery: &str| webhooks.receive(&slug, b"{}".to_vec(), headers(delivery));
    let (one, other) = tokio::join!(send("d-1"), send("d-1"));
    let mut both = [one.unwrap(), other.unwrap()];
    both.sort_by_key(|it| *it == Received::Already);
    assert_eq!(both, [Received::New, Received::Already]);
    // However long after, it is the same delivery still, and another is
    // another, which makes the first no new one.
    home.clock.advance_ms(400 * 24 * 60 * MINUTE);
    assert_eq!(send("d-1").await, Ok(Received::Already));
    assert_eq!(send("d-2").await, Ok(Received::New));
    assert_eq!(send("d-1").await, Ok(Received::Already));
    home.tasks.settle().await;
    for _ in 0..2 {
        worker.started.recv().await.unwrap();
    }
    assert!(worker.started.try_recv().is_err());
}

/// Nobody can tell a webhook that is not there from one that was signed
/// otherwise, paused or ended, and none of them starts anything.
#[tokio::test]
async fn whoever_is_not_taken_is_told_nothing_of_why() {
    let custody = FakeCustody::default().verifies(Ok(false));
    let home = home(&Runtime::nowhere(), custody.clone()).await;
    let mut received = home.sanctum.store().signal(Head::of(WEBHOOK_RECEIVED));
    received.mark_unchanged();
    let (id, path) = creates(&home, None, noting()).await.unwrap();
    let slug = slug(&path);
    let webhooks = home.opus.webhooks();
    let sends = async |slug: &str, headers| webhooks.receive(slug, b"{}".to_vec(), headers).await;
    is_nobodys(sends("no-such-slug", headers("d-1")).await);
    // Signed by somebody else.
    is_nobodys(sends(&slug, headers("d-1")).await);
    assert_eq!(custody.asked().len(), 1);
    // Not signed at all, or not as this one is.
    let unsigned = |with: Option<&str>| {
        let mut headers = headers("d-1");
        headers.retain(|(name, _)| name != "X-Hub-Signature-256");
        headers.extend(with.map(|it| ("x-hub-signature-256".to_owned(), it.to_owned())));
        headers
    };
    let mut twice = headers("d-1");
    twice.push(("x-hub-signature-256".to_owned(), SIGNED.to_owned()));
    for headers in [
        unsigned(None),
        unsigned(Some("sha256=abc")),
        unsigned(Some(&SIGNED[7..])),
        unsigned(Some("sha1=ba7816bf8f01cfea414140de5dae2223b0036100")),
        twice,
    ] {
        is_nobodys(sends(&slug, headers).await);
    }
    assert_eq!(custody.asked().len(), 1);

    suspends(&home, id, false).await;
    is_nobodys(sends(&slug, headers("d-1")).await);
    let (listed, _) = webhooks_of(&home, json!({})).await;
    assert_eq!(listed[0].state, WebhookState::Paused);
    ends_webhook(&home, id).await.unwrap();
    is_nobodys(sends(&slug, headers("d-1")).await);
    assert_eq!(custody.asked().len(), 1);
    assert!(!received.has_changed().unwrap());

    // A teller that cannot be asked says nothing of the sender, who tries
    // again.
    let away = Refusal::new(
        Class::Unavailable,
        prima::Reason::new("credentials_unavailable"),
        "Credentials cannot be used just now.",
    );
    let _teller = custody.clone().verifies(Err(away));
    let (_, path) = creates(&home, None, noting()).await.unwrap();
    let again = path.strip_prefix("/hooks/").unwrap();
    let why = sends(again, headers("d-1")).await.unwrap_err();
    assert_eq!(why.class, Class::Unavailable);
    assert_eq!(sends(again, headers("d-1")).await, Ok(Received::New));
    assert!(received.has_changed().unwrap());
}

#[tokio::test]
async fn what_is_no_delivery_is_refused_before_anything_runs() {
    let custody = FakeCustody::default();
    let home = home(&Runtime::nowhere(), custody.clone()).await;
    let (_, path) = creates(&home, None, noting()).await.unwrap();
    let slug = slug(&path);
    let webhooks = home.opus.webhooks();
    // Bytes that are no text are refused alike wherever they are sent.
    for to in [slug.as_str(), "no-such-slug"] {
        let refused = webhooks.receive(to, vec![b'{', 0xff], headers("d-1")).await;
        assert_eq!(refused.unwrap_err().reason.as_str(), "delivery_not_text");
    }
    assert!(custody.asked().is_empty());
    let mut nameless = headers("d-1");
    nameless.retain(|(name, _)| name != "X-GitHub-Delivery");
    for headers in [nameless, headers(""), headers(&"d".repeat(257))] {
        let refused = webhooks.receive(&slug, b"{}".to_vec(), headers).await;
        assert_eq!(refused.unwrap_err().reason.as_str(), "delivery_unnamed");
    }
    assert_eq!(webhooks_of(&home, json!({})).await.0[0].last, None);
}

/// A body no run could be given is refused as it comes, as often as it does,
/// and nobody is told that it was taken. The most that is taken is given to
/// its run, whatever else that is sent with it.
#[tokio::test]
async fn a_body_too_large_for_a_run_is_not_taken() {
    let mut worker = Worker::serve();
    let home = home(&worker.runtime, FakeCustody::default()).await;
    hook::held(&home, &hook::most()).await;
    let made = pushing("local:hook/api#push", json!({ "branch": "main" }));
    let (_, path) = creates(&home, None, made).await.unwrap();
    let slug = slug(&path);
    let webhooks = home.opus.webhooks();
    let send = |body: String, id: &str| webhooks.receive(&slug, body.into(), headers(id));
    // A JSON body is given twice, as text and as what it reads as.
    let large = format!("{{\"pad\":\"{}\"}}", "x".repeat(600 * 1024));
    for _ in 0..2 {
        let refused = send(large.clone(), "d-1").await.unwrap_err();
        assert_eq!(refused.class, Class::InvalidArgument);
        assert_eq!(refused.reason.as_str(), "input_too_large");
    }
    home.tasks.settle().await;
    assert!(worker.started.try_recv().is_err());
    assert_eq!(webhooks_of(&home, json!({})).await.0[0].last, None);

    // The same delivery is taken once it is one that can be given.
    assert_eq!(send("x".to_owned(), "d-1").await, Ok(Received::New));
    home.tasks.settle().await;
    let least = worker.started.recv().await.unwrap().input;
    let beside = json!(least).to_string().len() - 1;
    let most = (1024 - 64) * 1024 - beside;
    let refused = send("x".repeat(most + 1), "d-2").await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "input_too_large");
    assert_eq!(send("x".repeat(most), "d-2").await, Ok(Received::New));
    home.tasks.settle().await;
    let given = worker.started.recv().await.unwrap().input;
    assert_eq!(given.len(), least.len() - 1 + most);
}

/// A credential that is sent nowhere, the one of this `number`.
fn secret(number: u8, live: bool) -> VaultEntry {
    VaultEntry {
        entry: EntryId::mint(1, [number; 10]),
        revision: 1,
        name: format!("Secret {number}"),
        destination: Destination {
            hosts: Vec::new(),
            scheme: Scheme::Https,
            port: 443,
            methods: Vec::new(),
            paths: Vec::new(),
        },
        placement: None,
        disclosable: false,
        live,
        entered: 1,
        expires_at: None,
    }
}

/// Makes the webhook `args` in a home that asks its person to sign for it, who
/// is at `browser` and may have signed `card`.
async fn makes(
    home: &Home,
    browser: &Caller,
    args: &Value,
    card: Option<CardId>,
) -> Result<(), GateRejection> {
    let call = RawCall {
        confirmation: card,
        ..RawCall::new(to_raw_value(args).unwrap().into())
    };
    let (first, again) = (home.opus.clone(), home.opus.clone());
    let answered = home.sanctum.gate().answer::<WebhookCreate>(
        browser,
        call,
        |call| Box::pin(async move { WebhookHandlers::create(&*first, call).await }),
        |call| Box::pin(async move { WebhookHandlers::create_repeat(&*again, call).await }),
    );
    answered.await.map(drop)
}

/// What the card of the webhook `args` says, or none where nobody is asked.
async fn card_of(home: &Home, browser: &Caller, args: &Value) -> Option<Vec<(String, String)>> {
    let waits = makes(home, browser, args, None).await.unwrap_err();
    let shown = raised(&home.sanctum, browser, waits.card()?).await;
    settles(&home.sanctum, browser, shown.card, "cancel").await;
    let facts = shown.facts.into_iter();
    Some(facts.map(|fact| (fact.label, fact.value)).collect())
}

fn facts(said: &[(&str, &str)]) -> Vec<(String, String)> {
    let owned = |(label, value): &(&str, &str)| ((*label).to_owned(), (*value).to_owned());
    said.iter().map(owned).collect()
}

/// The card of a webhook calls each part of it what its form does, and nothing
/// by a name of the wire's.
#[tokio::test]
async fn the_card_of_a_webhook_says_each_part_of_it_in_words() {
    let runtime = Runtime::nowhere();
    let (home, browser) = Home::open_live(&runtime, Hosts::default(), listed(&[])).await;
    hook::held(&home, hook::LEAST).await;
    store(
        &home.sanctum,
        home.me,
        CredentialKind::Signing,
        secret(6, true),
    )
    .await;
    let sent = [
        "What stands before the signature",
        "Header that tells deliveries apart",
        "Header with the signature",
    ];
    for (args, starts) in [
        (
            pushing("local:hook/api#push", json!({ "branch": "main" })),
            vec!["Starts the reagent", "By its function", "With: branch"],
        ),
        (
            noting(),
            vec!["Writes in the thread", "What it writes there"],
        ),
    ] {
        let said = card_of(&home, &browser, &args).await.unwrap();
        let labels: BTreeSet<_> = said.iter().map(|(label, _)| label.as_str()).collect();
        let whole = ["Called", "Signed with"].into_iter().chain(sent);
        assert_eq!(labels, whole.chain(starts).collect());
    }
}

/// The card of a webhook that writes a note names the thread by what its person
/// calls it, and by its id, once, and before all else it says.
#[tokio::test]
async fn the_card_of_a_webhook_says_what_its_thread_is_called() {
    let runtime = Runtime::nowhere();
    let (home, browser) = Home::open_live(&runtime, Hosts::default(), listed(&[])).await;
    let kept = secret(6, true);
    store(&home.sanctum, home.me, CredentialKind::Signing, kept).await;
    let said = card_of(&home, &browser, &noting()).await.unwrap();
    let named = format!(r#""The \"garden\"" ({})"#, thread());
    let label = "Writes in the thread";
    assert_eq!(said.first(), facts(&[(label, &named)]).first());
    assert_eq!(said.iter().filter(|(it, _)| it == label).count(), 1);
}

/// What stands before a signature may be nothing, and that takes other
/// deliveries than any text does: each reads as what it is, to its last space,
/// and one that was not said is not on the card.
#[tokio::test]
async fn the_card_of_a_webhook_tells_an_empty_prefix_from_every_other() {
    let runtime = Runtime::nowhere();
    let (home, browser) = Home::open_live(&runtime, Hosts::default(), listed(&[])).await;
    hook::held(&home, hook::LEAST).await;
    store(
        &home.sanctum,
        home.me,
        CredentialKind::Signing,
        secret(6, true),
    )
    .await;
    for starts in [noting(), pushing("local:hook/api#push", json!({}))] {
        for (prefix, said) in [
            (None, None),
            (Some(""), Some(r#""""#)),
            (Some(r#""""#), Some(r#""\"\"""#)),
            (Some("sha256="), Some(r#""sha256=""#)),
            (Some("sha256= "), Some(r#""sha256= ""#)),
            (Some("null"), Some(r#""null""#)),
        ] {
            let mut args = starts.clone();
            let sent = args["sent"].as_object_mut().unwrap();
            sent.remove("prefix");
            sent.extend(prefix.map(|it| ("prefix".to_owned(), json!(it))));
            let whole = card_of(&home, &browser, &args).await.unwrap();
            let mut of = whole
                .iter()
                .filter(|(label, _)| label == "What stands before the signature");
            assert_eq!(
                of.next().map(|(_, value)| value.as_str()),
                said,
                "{prefix:?}"
            );
            assert_eq!(of.next(), None);
        }
    }
}

/// What a webhook starts its function with is the caller's own document: its
/// card says every member of it, as JSON writes that, and what a card cannot
/// say whole is signed for by nobody.
#[tokio::test]
async fn the_card_of_a_webhook_says_all_of_what_its_function_is_given() {
    let runtime = Runtime::nowhere();
    let (home, browser) = Home::open_live(&runtime, Hosts::default(), listed(&[])).await;
    hook::held(&home, hook::LEAST).await;
    store(
        &home.sanctum,
        home.me,
        CredentialKind::Signing,
        secret(6, true),
    )
    .await;
    let says = async |input: Value| {
        let args = pushing("local:hook/api#push", input);
        let mut said = card_of(&home, &browser, &args).await?;
        said.retain(|(label, _)| label.starts_with("With"));
        Some(said)
    };
    for (input, said) in [
        (json!({}), &[("With", "{}")][..]),
        (
            json!({ "branch": "main" }),
            &[("With: branch", r#""main""#)],
        ),
        (
            json!({ "branch": "main", "note": null }),
            &[("With: branch", r#""main""#), ("With: note", "null")],
        ),
        (json!({ "publish": true }), &[("With: publish", "true")]),
        (
            json!({ "publish": "yes" }),
            &[("With: publish", r#""yes""#)],
        ),
        (
            json!({ "publish": "true" }),
            &[("With: publish", r#""true""#)],
        ),
        (json!({ "options": {} }), &[("With: options", "{}")]),
        (json!({ "options": "{}" }), &[("With: options", r#""{}""#)]),
        (
            json!({ "options": { "deep": { "is": [1, null, "2"] } } }),
            &[("With: options: deep: is", r#"[1,null,"2"]"#)],
        ),
        (json!({ "": 1 }), &[(r#"With: """#, "1")]),
        (json!({ "user-id": "" }), &[("With: user-id", r#""""#)]),
    ] {
        assert_eq!(says(input.clone()).await, Some(facts(said)), "{input}");
    }
    for input in [
        // Two that have one name in what is signed.
        json!({ "a_b": 1, "a": { "b": 2 } }),
        json!({ "a.b": 1, "a": { "b": 2 } }),
        // One that is named as a secret, and one that nobody would see.
        json!({ "deep": { "password": "x" } }),
        json!({ "note": "a\u{202e}b" }),
    ] {
        assert_eq!(says(input.clone()).await, None, "{input}");
    }
}

/// Whoever is to sign for a webhook is told first of all that keeps it from
/// being made: how it is said, what it starts, what its sender signs with, and
/// that there is no room for one more.
#[tokio::test]
async fn nobody_signs_for_a_webhook_that_would_not_be_made() {
    let runtime = Runtime::nowhere();
    let (home, browser) = Home::open_live(&runtime, Hosts::default(), listed(&[])).await;
    hook::held(&home, hook::LEAST).await;
    for (kind, kept) in [
        (CredentialKind::Signing, secret(6, true)),
        (CredentialKind::Signing, secret(7, false)),
        (CredentialKind::Bundle, secret(8, true)),
    ] {
        store(&home.sanctum, home.me, kind, kept).await;
    }
    let makes = async |args: &Value, card| makes(&home, &browser, args, card).await;
    let push = "local:hook/api#push";
    let with = |name: &str, value: Value| {
        let mut args = pushing(push, json!({}));
        args[name] = value;
        args
    };
    let signed_with = |number: u8| with("signed_with", json!(EntryId::mint(1, [number; 10])));
    let mut gone = pushing(push, json!({}));
    gone["starts"]["reagent"]["entry"] = json!("r:local.none");
    let another = Digest::of(b"another").to_string();
    for (args, reason) in [
        (
            with(
                "sent",
                json!({ "header": "x signature", "delivery": "x-id" }),
            ),
            "delivery_headers_invalid",
        ),
        (gone, "entry_not_found"),
        (with("digest", json!(another)), "entry_changed"),
        (
            pushing(push, json!({ "webhook": "mine" })),
            "input_names_webhook",
        ),
        (
            pushing("local:hook/api#pull", json!({})),
            "function_unknown",
        ),
        (
            pushing("local:hook/api#pushes", json!({})),
            "function_takes_no_delivery",
        ),
        // One that waits since a restore, one that signs nothing and none.
        (signed_with(7), "signing_credential_not_found"),
        (signed_with(8), "signing_credential_not_found"),
        (signed_with(9), "signing_credential_not_found"),
    ] {
        let refused = makes(&args, None).await.unwrap_err();
        assert_eq!(refused.refusal().reason.as_str(), reason, "{args}");
    }

    // One that would be made is signed for, and is.
    let args = pushing(push, json!({}));
    let card = makes(&args, None).await.unwrap_err().card().unwrap();
    signs(&home.sanctum, &browser, card).await;
    makes(&args, Some(card)).await.unwrap();
    // Until there are as many as there may be.
    let daily = note(cron("0 7 * * *", 0));
    for number in 1..128 {
        // Nobody calls more often than they may in a minute.
        if number % 64 == 0 {
            home.clock.advance_ms(60_000);
        }
        sets_by(&home, &browser, None, daily.clone()).await.unwrap();
    }
    let full = makes(&args, None).await.unwrap_err();
    assert_eq!(full.refusal().reason.as_str(), "trigger_limit");
}

/// What of `item` is asked for by whoever is at `browser` and may have signed
/// `card`: that it be in use again.
async fn uses_again(
    home: &Home,
    browser: &Caller,
    item: String,
    card: Option<CardId>,
) -> Result<(), GateRejection> {
    let call = RawCall {
        confirmation: card,
        idem: Some(format!("again-{item}")),
        ..RawCall::new(to_raw_value(&json!({ "item": item })).unwrap().into())
    };
    let (first, again) = (home.sanctum.clone(), home.sanctum.clone());
    let answered = home.sanctum.gate().answer::<SystemReenable>(
        browser,
        call,
        |call| Box::pin(async move { SystemHandlers::reenable(&*first, call).await }),
        |call| Box::pin(async move { SystemHandlers::reenable_repeat(&*again, call).await }),
    );
    answered.await.map(drop)
}

/// After a restore a schedule, a webhook and a feed each go on by one signature
/// of their person's and by nothing less. Nobody is asked to sign for one whose
/// reagent is not in use, and whose signing secret is held back too reads that
/// on the card.
#[tokio::test]
async fn what_a_restore_suspended_is_used_again_by_a_signature_where_it_can_go_on() {
    let runtime = Runtime::nowhere();
    let (home, browser) = Home::open_live(&runtime, Hosts::default(), listed(&[])).await;
    hook::held(&home, hook::LEAST).await;
    let kept = secret(6, true);
    let signing = kept.entry;
    store(&home.sanctum, home.me, CredentialKind::Signing, kept).await;
    let args = pushing("local:hook/api#push", json!({}));
    let card = makes(&home, &browser, &args, None).await.unwrap_err();
    let card = card.card().unwrap();
    signs(&home.sanctum, &browser, card).await;
    makes(&home, &browser, &args, Some(card)).await.unwrap();
    let schedule = sets_by(&home, &browser, None, fetches(cron("0 8 * * *", 0)));
    let (schedule, _) = schedule.await.unwrap();
    let feed = feeds_by(&home, &browser, counts("many")).await.unwrap();
    let list = json!({});
    let hooks = asks!(home, &browser, WebhookList, list, WebhookHandlers::list);
    let WebhookListAnswer::Webhooks { webhooks, .. } = hooks.unwrap();
    let webhook = webhooks[0].webhook;

    sanctum::testing::suspend_all(&home.sanctum, home.me, "restore").await;
    sanctum::testing::holds_back(&home.sanctum, signing).await;
    let resumes = json!({ "schedule": schedule, "seen": 1 });
    let resumed: Result<Value, _> = asks!(
        home,
        &browser,
        ScheduleResume,
        resumes,
        ScheduleHandlers::resume
    );
    let why = resumed.unwrap_err();
    assert_eq!(
        why.refusal().reason.as_str(),
        "standing_needs_confirmation",
        "{why:?}"
    );

    let needs = "“Secret 6”, which is suspended. Press Use again for it too";
    for (id, what, needs) in [
        (schedule, "The schedule “Fetch”", None),
        (webhook, "The webhook “Pushes”", Some(needs)),
        (feed, "The feed “How many”", None),
    ] {
        let asked = uses_again(&home, &browser, id.to_string(), None).await;
        let card = asked.unwrap_err().card().unwrap();
        let shown = raised(&home.sanctum, &browser, card).await;
        let says = |label: &str| {
            let fact = shown.facts.iter().find(|fact| fact.label == label);
            fact.map(|fact| fact.value.as_str())
        };
        assert_eq!(
            (says("What"), says("Does nothing without")),
            (Some(what), needs)
        );
        let acts = async || {
            let found = sanctum::testing::standing(&home.sanctum, id).await;
            found.unwrap().state
        };
        assert_eq!(acts().await, "suspended");
        signs(&home.sanctum, &browser, card).await;
        let done = uses_again(&home, &browser, id.to_string(), Some(card)).await;
        done.unwrap();
        assert_eq!(acts().await, "active");
    }

    // Its reagent was taken out of use, which has it paused: until that is in
    // use again nobody signs for it.
    let off = to_raw_value(&json!({ "entry": "r:local.hook" })).unwrap();
    let off = home
        .sanctum
        .gate()
        .admit(&browser, RawCall::new(off.into()))
        .await;
    let off = EntryHandlers::deactivate(&*home.compendium, off.unwrap()).await;
    assert!(matches!(off, Ok(EntryDeactivateAnswer::Deactivated { .. })));
    suspends(&home, webhook, false).await;
    let refused = uses_again(&home, &browser, webhook.to_string(), None).await;
    assert_eq!(
        refused.unwrap_err().refusal().reason.as_str(),
        "entry_not_active"
    );
}

#[tokio::test]
async fn a_webhook_that_could_take_no_delivery_is_not_made() {
    let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
    hook::held(&home, hook::LEAST).await;
    let sent = |sent: Value| {
        let mut args = noting();
        args["sent"] = sent;
        args
    };
    let push = "local:hook/api#push";
    for (args, reason) in [
        (
            sent(json!({ "header": "x signature", "delivery": "x-id" })),
            "delivery_headers_invalid",
        ),
        (
            sent(json!({ "header": "X-Id", "delivery": "x-id" })),
            "delivery_headers_invalid",
        ),
        (
            sent(json!({ "header": "x-sig", "prefix": "v1=\n", "delivery": "x-id" })),
            "delivery_headers_invalid",
        ),
        (
            pushing(push, json!({ "webhook": "mine" })),
            "input_names_webhook",
        ),
        (
            pushing("local:hook/api#pull", json!({})),
            "function_unknown",
        ),
        (
            pushing("local:hook/api#holds", json!({})),
            "function_unknown",
        ),
        (
            pushing("local:hook/api#pushes", json!({})),
            "function_takes_no_delivery",
        ),
    ] {
        let refused = creates(&home, None, args).await.unwrap_err();
        assert_eq!(refused.refusal().reason.as_str(), reason);
    }
    assert_eq!(webhooks_of(&home, json!({})).await.0, []);
}
