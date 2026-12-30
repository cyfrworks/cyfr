// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person changes of a reagent's defaults, as its runs have it.

use opus::ops::{RunGet, RunGetAnswer, RunHandlers};
use prima::locus::authority::Authority;
use sanctum::RawCall;
use serde_json::value::to_raw_value;

use super::children::{CHILD, PARENT, asks_for, family};
use super::*;

const ASKS: &str = "r:local.asks";

/// What a reagent declares that sends a key to the host of the address its
/// person leaves it.
fn addressed() -> serde_json::Value {
    json!({
        "caps": { "egress": { "domains": ["{at}"] } },
        "needs": { "key": {
            "type": "api_key:asks",
            "reason": "to ask",
            "hosts": ["{at}"],
            "attach": { "in": "header", "name": "Authorization", "template": "Bearer {value}" },
        } },
        "defaults": { "at": "https://api.openai.com/v1", "tone": "calm" },
    })
}

fn asking(ask_no: u64, call_id: &str, host: &str) -> String {
    let request = models(ask_no, call_id, "");
    request
        .replace("api_key", "key")
        .replace("api.openai.com", host)
}

/// The hosts `assignment` lets its run send to.
fn reaches(started: &Started) -> Vec<String> {
    let authority = Authority::read(&started.assignment.authority).unwrap();
    authority.egress.domains
}

/// What `run.get` says was changed.
async fn changed(home: &Home, run: prima::RunId) -> Option<serde_json::Value> {
    let call = RawCall::new(to_raw_value(&json!({ "run": run })).unwrap().into());
    let gate = home.sanctum.gate();
    let caller = sanctum::testing::person(home.me);
    let call = gate.admit::<RunGet>(&caller, call).await.unwrap();
    let RunGetAnswer::Run { changes, .. } = RunHandlers::get(&*home.opus, call).await.unwrap();
    changes.map(|it| serde_json::from_str(&prima::json::write(it.value())).unwrap())
}

#[tokio::test]
async fn a_run_has_what_its_person_made_of_the_defaults_as_it_began() {
    let head = || Answer::Head {
        status: 200,
        headers: Vec::new(),
    };
    let custody = FakeCustody::default()
        .answers(Ok(head()))
        .answers(Ok(head()));
    let lines = vec![LineAnswer::Allow, LineAnswer::Allow];
    let (home, mut worker) = home(lines, custody).await;
    home.holds_reagent("asks", addressed()).await;
    let (before, first, mut early) = attached(&home, &mut worker, ASKS, "api#go").await;
    assert_eq!(
        first.input,
        r#"{"args":{},"defaults":{"at":"https://api.openai.com/v1","tone":"calm"},"function":"api#go"}"#
    );
    assert_eq!(reaches(&first), ["api.openai.com"]);

    let made = json!({ "at": "https://example.com/openai" });
    home.changes("r:local.asks:1.0.0", made.clone()).await;
    let (after, second, mut late) = attached(&home, &mut worker, ASKS, "api#go").await;
    assert_eq!(
        second.input,
        r#"{"args":{},"defaults":{"at":"https://example.com/openai","tone":"calm"},"function":"api#go"}"#
    );
    assert_eq!(reaches(&second), ["example.com"]);

    // Each sends to its own host and to no other, the key with it.
    for (runner, own, other) in [
        (&mut early, "api.openai.com", "example.com"),
        (&mut late, "example.com", "api.openai.com"),
    ] {
        let refused = runner
            .call(Callback::AttachedFetch, &asking(1, CALL_ONE, other))
            .await;
        assert!(refused.refused().1.contains("domain_blocked"), "{other}");
        let refused = runner
            .call(Callback::EgressPin, &pin(2, &format!("https://{other}/")))
            .await;
        assert_ne!(refused.refused().0, "asked", "{other}");
        let sent = runner
            .call(Callback::AttachedFetch, &asking(3, CALL_TWO, own))
            .await;
        assert!(matches!(sent, Reply::Frames(_)), "{own}");
        let asked = home.custody.asked();
        let Some((Job::Send { binding, .. }, _)) = asked.last() else {
            panic!("it is sent")
        };
        let own = HostPattern::Exact(own.to_owned());
        assert_eq!(binding.destination.hosts, [own]);
    }
    assert_eq!(home.custody.asked().len(), 2);

    // Its person reads which it was, whatever is so by now.
    home.changes("r:local.asks:1.0.0", json!({})).await;
    assert_eq!(changed(&home, before).await, None);
    assert_eq!(changed(&home, after).await, Some(made));
}

/// No credential goes to a host only because an address was changed to it, and
/// whoever changed it is told that it is why none does.
#[tokio::test]
async fn a_changed_address_that_no_credential_is_for_is_named() {
    let none = || {
        let reason = prima::Reason::new("no_credential_fits");
        let why = prima::Refusal::new(Class::NotFound, reason, "No credential fits.");
        LineAnswer::Refuse(why)
    };
    let (home, mut worker) = home(vec![none(), none()], FakeCustody::default()).await;
    home.holds_reagent("asks", addressed()).await;
    let mut said = Vec::new();
    for host in ["api.openai.com", "example.com"] {
        home.changes(
            "r:local.asks:1.0.0",
            json!({ "at": format!("https://{host}/v1") }),
        )
        .await;
        let (_, _, mut runner) = attached(&home, &mut worker, ASKS, "api#go").await;
        let refused = runner
            .call(Callback::AttachedFetch, &asking(1, CALL_ONE, host))
            .await;
        let (_, fields) = refused.refused();
        assert!(fields.contains("setup_required"), "{fields}");
        said.push(fields.contains("It goes to example.com because you changed at:"));
    }
    assert_eq!(said, [false, true]);
    assert!(home.custody.asked().is_empty());
}

/// What was changed is of whichever version runs. One that cannot be so is not
/// run as it shipped, which its person changed it from.
#[tokio::test]
async fn a_version_that_cannot_be_what_was_changed_is_not_run() {
    let (home, _worker) = home(vec![], FakeCustody::default()).await;
    let mut plain = addressed();
    plain["caps"]["egress"]["domains"] = json!(["api.openai.com"]);
    plain["needs"]["key"]["hosts"] = json!(["api.openai.com"]);
    home.holds_version("asks", "1.0.0", plain).await;
    home.holds_version("asks", "2.0.0", addressed()).await;
    home.changes(
        "r:local.asks:1.0.0",
        json!({ "at": "http://localhost:11434" }),
    )
    .await;
    home.start("r:local.asks:1.0.0", "api#go", json!({})).await;
    let refused = home.start_keyed(None, "r:local.asks:2.0.0", "api#go", json!({}));
    let refused = refused.await.unwrap_err();
    assert_eq!(refused.refusal().reason.as_str(), "changes_do_not_fit");
    assert_eq!(
        refused.refusal().message,
        "You changed at of r:local.asks, and version 2.0.0 cannot be run so. Change it again on \
         its page under Entries, or save {} there to go back to what it ships with."
    );
    home.changes("r:local.asks:1.0.0", json!({})).await;
    home.start("r:local.asks:2.0.0", "api#go", json!({})).await;
}

/// A child whose answer was lost is handed over again as it was admitted.
#[tokio::test]
async fn a_child_has_its_own_defaults_as_it_was_admitted() {
    let (home, mut worker) = family(vec![]).await;
    home.changes(CHILD, json!({ "n": 2 })).await;
    let (_, _, mut runner) = attached(&home, &mut worker, PARENT, "api#go").await;
    let asks = asks_for("ck_1", CHILD);
    let first = runner.call(Callback::AdmitChild, &asks).await.ok();
    assert_eq!(
        first.get("input").unwrap().as_text(),
        Some(r#"{"args":{"n":1},"defaults":{"n":2},"function":"api#go"}"#)
    );
    home.changes(CHILD, json!({ "n": 3 })).await;
    let again = runner.call(Callback::AdmitChild, &asks).await.ok();
    assert_eq!(again.get("input"), first.get("input"));
}
