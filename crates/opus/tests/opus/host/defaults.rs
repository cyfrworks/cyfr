// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person changes of a reagent's defaults, as its runs have it.

use opus::ops::{RunGet, RunGetAnswer, RunHandlers};
use prima::locus::authority::Authority;
use prima::{ScopeId, ScopeSet, SharedThreadId};
use sanctum::RawCall;
use serde_json::value::to_raw_value;

use super::children::{CHILD, PARENT, asks_for, child, family, guest};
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
    let (mut said, mut moved) = (Vec::new(), Vec::new());
    for host in ["api.openai.com", "example.com"] {
        home.changes(
            "r:local.asks:1.0.0",
            json!({ "at": format!("https://{host}/v1") }),
        )
        .await;
        let (run, _, mut runner) = attached(&home, &mut worker, ASKS, "api#go").await;
        moved.push(home.moved(run).await);
        let refused = runner
            .call(Callback::AttachedFetch, &asking(1, CALL_ONE, host))
            .await;
        let (_, fields) = refused.refused();
        assert!(fields.contains("setup_required"), "{fields}");
        said.push(fields.contains("It goes to example.com because you changed at:"));
    }
    assert_eq!(said, [false, true]);
    assert_eq!(moved, [None, Some("at".to_owned())]);
    assert!(home.custody.asked().is_empty());
}

/// Nor is it named to whoever lacks a credential that goes there anyway.
#[tokio::test]
async fn a_need_that_goes_there_by_itself_blames_no_change() {
    let reason = prima::Reason::new("no_credential_fits");
    let why = prima::Refusal::new(Class::NotFound, reason, "No credential fits.");
    let (home, mut worker) = home(vec![LineAnswer::Refuse(why)], FakeCustody::default()).await;
    let mut asks = addressed();
    asks["caps"]["egress"]["domains"] = json!(["*"]);
    asks["needs"]["key"]["hosts"] = json!(["example.com"]);
    asks["needs"]["other"] = addressed()["needs"]["key"].clone();
    home.holds_reagent("asks", asks).await;
    home.changes(
        "r:local.asks:1.0.0",
        json!({ "at": "https://example.com/v1" }),
    )
    .await;
    let (_, _, mut runner) = attached(&home, &mut worker, ASKS, "api#go").await;
    let refused = runner
        .call(Callback::AttachedFetch, &asking(1, CALL_ONE, "example.com"))
        .await;
    let (_, fields) = refused.refused();
    assert!(fields.contains("No credential fits.\""), "{fields}");
}

/// Of a run that could use no credential but by the one address its person
/// changed, whoever started it learns which that was. Where any goes elsewhere
/// too it may have lacked that one, and no change is blamed.
#[tokio::test]
async fn a_change_is_named_only_where_every_key_goes_by_it() {
    let (ships, moved) = ("https://api.openai.com/v1", "https://example.com/v1");
    let key = |hosts: &[&str]| {
        let mut key = addressed()["needs"]["key"].clone();
        key["hosts"] = json!(hosts);
        key
    };
    let at = json!({ "at": moved });
    for (needs, changes, named) in [
        (vec![key(&["{at}"])], at.clone(), Some("at")),
        (vec![key(&["{at}"]), key(&["{at}"])], at.clone(), Some("at")),
        (vec![key(&["{at}"])], json!({}), None),
        // Another goes to the very host by itself, or to one of its own.
        (
            vec![key(&["example.com"]), key(&["{at}"])],
            at.clone(),
            None,
        ),
        (vec![key(&["{at}"]), key(&["a.example"])], at.clone(), None),
        // The same one goes to a second host.
        (vec![key(&["{at}", "a.example"])], at.clone(), None),
        (vec![key(&["{at}", "example.com"])], at, None),
        // Each goes by a change of its own.
        (
            vec![key(&["{at}"]), key(&["{to}"])],
            json!({ "at": moved, "to": "https://b.example" }),
            None,
        ),
    ] {
        let (home, mut worker) = home(vec![], FakeCustody::default()).await;
        let mut asks = addressed();
        asks["caps"]["egress"]["domains"] = json!(["*"]);
        asks["defaults"]["to"] = json!(ships);
        let all = needs.iter().enumerate();
        let all = all.map(|(n, need)| (format!("key{n}"), need.clone()));
        asks["needs"] = serde_json::Value::Object(all.collect());
        let said = asks["needs"].to_string();
        home.holds_reagent("asks", asks).await;
        home.changes("r:local.asks:1.0.0", changes).await;
        let run = home.start(ASKS, "api#go", json!({})).await;
        worker.started.recv().await.unwrap();
        assert_eq!(home.moved(run).await.as_deref(), named, "{said}");
    }
}

/// A run is of the build it began with. Its name may be another's by the time
/// it calls, though its version and its manifest read the same.
#[tokio::test]
async fn a_run_goes_on_with_nothing_made_since_by_the_same_name() {
    let of = |at: &str| {
        let mut asks = addressed();
        asks["defaults"]["at"] = json!(at);
        asks
    };
    let (ships, other) = ("https://api.openai.com/v1", "https://example.com/v1");
    for (says, bytes) in [
        (of(other), b"\0asm\x0d\0\x01\0".to_vec()),
        (of(ships), OTHER_BYTES.to_vec()),
    ] {
        let (home, mut worker) = family(vec![LineAnswer::Allow]).await;
        home.holds_reagent("asks", of(ships)).await;
        home.holds_reagent(
            "asker",
            json!({ "dependencies": { "static": ["r:local.asks:1.0.0"] } }),
        )
        .await;
        let (_, _, mut above) = attached(&home, &mut worker, "r:local.asker", "api#go").await;
        let asks = asks_for("ck_1", "r:local.asks:1.0.0");
        let admitted = above.call(Callback::AdmitChild, &asks).await.ok();
        let (_, mut below) = above.child(&admitted);
        let (run, _, mut runner) = attached(&home, &mut worker, ASKS, "api#go").await;

        home.makes_anew("asks", says, &bytes, &[]).await;
        let again = above.call(Callback::AdmitChild, &asks).await;
        assert_eq!(again.refused().0, "unavailable");
        for (runner, call) in [(&mut runner, CALL_ONE), (&mut below, CALL_TWO)] {
            for host in ["api.openai.com", "example.com"] {
                let sent = runner
                    .call(Callback::AttachedFetch, &asking(1, call, host))
                    .await;
                assert_eq!(sent.refused().0, "unavailable", "{host}");
            }
        }
        assert!(home.custody.asked().is_empty());
        // One that begins by now begins with what is there.
        assert!(home.run(run).await.is_some());
        attached(&home, &mut worker, ASKS, "api#go").await;
    }
}

/// Whatever became of its entry, a run ends as its runner says, and what it
/// returned is there.
#[tokio::test]
async fn a_run_ends_whose_entry_was_made_anew_or_removed() {
    for status in ["completed", "failed"] {
        for is_made_anew in [true, false] {
            let (home, mut worker) = home(vec![], FakeCustody::default()).await;
            home.holds_reagent("asks", addressed()).await;
            let (run, _, mut runner) = attached(&home, &mut worker, ASKS, "api#go").await;
            if is_made_anew {
                home.makes_anew("asks", addressed(), OTHER_BYTES, &[]).await;
            } else {
                home.removes(ASKS).await;
            }
            let (callback, outcome) = match status {
                "completed" => (Callback::Complete, completed(&runner, 200)),
                _ => (Callback::Fail, failed(&runner)),
            };
            runner.call(callback, &outcome).await.ok();
            let ended = home.run(run).await.unwrap();
            let RunState::Ended(end) = ended.state else {
                panic!("{status} goes on: {:?}", ended.state)
            };
            assert_eq!(matches!(end, RunEnd::Completed(_)), status == "completed");
            assert_eq!(ended.answered, None);
        }
    }
}

fn failed(runner: &Runner) -> String {
    let outcome = json!({
        "attempt": runner.attempt.attempt, "execution_id": runner.attempt.execution_id,
        "fence": 1, "status": "failed", "uncertain": [], "error": "it failed",
        "abandoned": false,
    });
    json!({ "outcome": outcome }).to_string()
}

/// A component with a custom section of no name, which does nothing either.
const OTHER_BYTES: &[u8] = b"\0asm\x0d\0\x01\0\0\x01\0";

/// Whoever starts with a default that was written from what others said has
/// read that, and so has all that it starts, and whoever is told of it later.
#[tokio::test]
async fn a_run_has_read_what_its_defaults_were_written_from() {
    let (home, mut worker) = family(vec![]).await;
    let shared = ScopeId::Shared(SharedThreadId::mint(1, [7; 10]));
    let own = ScopeId::Athanor(home.athanor);
    home.changed_from(CHILD, json!({ "n": 2 }), &[own, shared])
        .await;
    let has_read = async |run| home.run(run).await.unwrap().read_scopes.contains(&shared);

    let root = home.start(CHILD, "api#go", json!({})).await;
    worker.started.recv().await.unwrap();
    assert!(has_read(root).await);
    let (parent, _, mut runner) = attached(&home, &mut worker, PARENT, "api#go").await;
    assert!(!has_read(parent).await);
    let (child, _, _) = child(&mut runner, "ck_1", CHILD).await;
    assert!(has_read(child).await);

    // It is so of these for good, and of none that begins without it.
    home.changes(CHILD, json!({})).await;
    assert!(has_read(root).await && has_read(child).await);
    let after = home.start(CHILD, "api#go", json!({})).await;
    assert!(!has_read(after).await);
}

/// Whoever runs an entry that was written from what others said is told that by
/// what it does, and by whether it is run at all.
#[tokio::test]
async fn a_run_has_read_what_its_entry_was_made_from() {
    let (home, mut worker) = family(vec![]).await;
    let shared = ScopeId::Shared(SharedThreadId::mint(1, [7; 10]));
    let sources = [ScopeId::Athanor(home.athanor), shared];
    home.holds_reagent("told", json!({})).await;
    for (from, is_told) in [(&[][..], false), (&sources, true)] {
        home.makes_anew("told", json!({}), OTHER_BYTES, from).await;
        let called = ("r:local.told", "api#go", json!({}));
        let answered = home
            .answers_start(&sanctum::testing::person(home.me), None, called)
            .await;
        let answered = answered.unwrap();
        worker.started.recv().await.unwrap();
        assert_eq!(answered.read.contains(&shared), is_told);
        let started: serde_json::Value = serde_json::from_str(answered.get()).unwrap();
        let run = serde_json::from_value(started["started"]["run"].clone()).unwrap();
        let ran = home.run(run).await.unwrap();
        assert_eq!(ran.read_scopes.contains(&shared), is_told);
    }
}

/// Why an entry is not run says something of it as well. So a run that calls
/// one and is refused has read what that was written from.
#[tokio::test]
async fn a_run_that_is_refused_another_has_read_what_that_was_made_from() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    let (own, shared) = (
        ScopeId::Athanor(home.athanor),
        ScopeId::Shared(SharedThreadId::mint(1, [7; 10])),
    );
    let mut plain = addressed();
    plain["caps"]["egress"]["domains"] = json!(["api.openai.com"]);
    plain["needs"]["key"]["hosts"] = json!(["api.openai.com"]);
    home.holds_version("asks", "1.0.0", plain).await;
    home.holds_version("asks", "2.0.0", addressed()).await;
    let (old, new) = ("r:local.asks:1.0.0", "r:local.asks:2.0.0");
    let calls = json!({ "dependencies": { "static": [old] } });
    home.holds_reagent("calls", calls).await;
    home.changes(new, json!({})).await;
    let moved = json!({ "at": "https://example.com/v1" });
    home.changed_from(new, moved, &[own, shared]).await;

    let calls = "r:local.calls:1.0.0";
    let (run, _, mut runner) = attached(&home, &mut worker, calls, "api#go").await;
    let scopes = async || home.run(run).await.unwrap().read_scopes;
    assert_eq!(scopes().await, ScopeSet::from_iter([own]));
    let asks = asks_for("ck_1", old);
    let refused = runner.call(Callback::AdmitChild, &asks).await;
    assert_eq!(guest(refused), "dispatch_error");
    assert_eq!(scopes().await, ScopeSet::from_iter([own, shared]));
}

/// What was changed is of every version. One that does not have it runs as it
/// ships, unless it is an address: it would send where its person moved from.
#[tokio::test]
async fn a_version_is_not_run_that_would_send_where_its_person_moved_from() {
    let (home, _worker) = home(vec![], FakeCustody::default()).await;
    let mut plain = addressed();
    plain["caps"]["egress"]["domains"] = json!(["api.openai.com"]);
    plain["needs"]["key"]["hosts"] = json!(["api.openai.com"]);
    home.holds_version("asks", "1.0.0", plain).await;
    let mut more = addressed();
    more["defaults"]["days"] = json!(3);
    home.holds_version("asks", "2.0.0", more).await;
    let (old, new) = ("r:local.asks:1.0.0", "r:local.asks:2.0.0");
    let starts = async |entry: &str| {
        let started = home.start_keyed(None, entry, "api#go", json!({})).await;
        started.map_err(|why| why.refusal().clone())
    };
    let says = |version: &str| {
        format!(
            "You changed at of r:local.asks, and version {version} cannot be run so. Change it \
             again on its page under Entries, or save {{}} there to go back to what it ships with."
        )
    };

    // The old one runs with a default it never had, and says so.
    home.changes(new, json!({ "days": 4, "tone": "dry" })).await;
    let run = starts(old).await.unwrap();
    assert_eq!(changed(&home, run).await, Some(json!({ "tone": "dry" })));

    // It has the address among its defaults, and sends to a host of its own.
    home.changes(new, json!({ "at": "https://example.com/v1" }))
        .await;
    let refused = starts(old).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "changes_do_not_fit");
    assert_eq!(refused.message, says("1.0.0"));
    starts(new).await.unwrap();
    // Chosen itself, it is what its person has, and what it says of an
    // address does nothing.
    home.changes(old, json!({ "at": "http://localhost:11434" }))
        .await;
    starts(old).await.unwrap();
    assert_eq!(starts(new).await.unwrap_err().message, says("2.0.0"));
    home.changes(old, json!({})).await;
    starts(new).await.unwrap();

    // Switched off, the entry keeps what was changed, and what that refuses.
    for (changes, runs) in [
        (json!({ "at": "https://example.com/v1" }), false),
        (json!({ "days": 4 }), true),
        (json!({}), true),
    ] {
        home.changes(new, changes.clone()).await;
        assert_eq!(starts(old).await.is_ok(), runs, "{changes}");
        home.switches_off("r:local.asks").await;
        assert_eq!(starts(old).await.is_ok(), runs, "{changes}, off");
        starts(new).await.unwrap();
    }
}

/// A dependency is named exactly, and is refused as whoever starts it is, in
/// use or switched off, until its person takes the address back.
#[tokio::test]
async fn a_child_is_not_run_that_would_send_where_its_person_moved_from() {
    let (home, mut worker) = family(vec![]).await;
    home.holds_version("child", "2.0.0", addressed()).await;
    let new = "r:local.child:2.0.0";
    let (_, _, mut runner) = attached(&home, &mut worker, PARENT, "api#go").await;
    let moved = json!({ "at": "https://example.com/v1" });
    home.changes(new, moved).await;
    for key in ["ck_1", "ck_2"] {
        let asks = asks_for(key, CHILD);
        let refused = runner.call(Callback::AdmitChild, &asks);
        assert_eq!(guest(refused.await), "dispatch_error");
        home.switches_off("r:local.child").await;
    }
    home.changes(new, json!({})).await;
    home.switches_off("r:local.child").await;
    child(&mut runner, "ck_3", CHILD).await;
}

/// What is named at an earlier version goes on for whoever changed what only a
/// later one has.
#[tokio::test]
async fn what_depends_on_an_earlier_version_goes_on() {
    let (home, mut worker) = family(vec![]).await;
    home.holds_version("child", "2.0.0", json!({ "defaults": { "n": 1, "m": 1 } }))
        .await;
    home.changes("r:local.child:2.0.0", json!({ "n": 2, "m": 2 }))
        .await;
    let (_, _, mut runner) = attached(&home, &mut worker, PARENT, "api#go").await;
    let answer = runner
        .call(Callback::AdmitChild, &asks_for("ck_1", CHILD))
        .await
        .ok();
    assert_eq!(
        answer.get("input").unwrap().as_text(),
        Some(r#"{"args":{"n":1},"defaults":{"n":2},"function":"api#go"}"#)
    );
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
