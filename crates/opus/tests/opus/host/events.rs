// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a run says while it runs, and whose it is.

use prima::json::Value;
use prima::locus::worker::Attempt;

use super::children::{PARENT, child, family};
use super::*;

/// The most a tree says.
const MOST: usize = 4_096;

/// `events`, as the runner of `attempt` pushes them.
pub(super) fn deltas(attempt: &Attempt, events: &[&str]) -> String {
    let delta = |event: &&str| {
        json!({
            "attempt": attempt.attempt, "event": event,
            "execution_id": attempt.execution_id, "fence": attempt.fence,
        })
    };
    json!({ "deltas": events.iter().map(delta).collect::<Vec<_>>() }).to_string()
}

/// What each event of a batch was answered: nothing, or why it was refused.
fn refusals(reply: Reply) -> Vec<Option<String>> {
    let answer = reply.ok();
    let kind = |reply: &Value| {
        let reply = value(reply.as_text().unwrap());
        let refused = reply.get("error");
        let kind = refused.map(|error| error.get("type").unwrap().as_text().unwrap().to_owned());
        assert_eq!(kind.is_none(), reply == value(r#"{"ok":true}"#));
        kind
    };
    answer.as_list().unwrap().iter().map(kind).collect()
}

async fn says(runner: &mut Runner, events: &[&str]) -> Vec<Option<String>> {
    let said = deltas(&runner.attempt, events);
    refusals(runner.call(Callback::PushDeltas, &said).await)
}

#[tokio::test]
async fn what_is_no_object_is_no_event_and_spends_nothing() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    let (run, _, mut runner) = attached(&home, &mut worker, HTTP, "api#fetch").await;
    let large = format!(r#"{{"n":"{}"}}"#, "x".repeat(65_536));
    let none = [
        "7",
        "\"said\"",
        "[{\"n\":1}]",
        "null",
        "true",
        "",
        "{",
        "{\"n\":1} {}",
        "{\"n\":1,\"n\":2}",
    ];
    let mut kinds = vec![Some("dispatch_error".to_owned()); none.len()];
    assert_eq!(says(&mut runner, &none).await, kinds);
    kinds = vec![Some("request_too_large".to_owned()), None];
    assert_eq!(says(&mut runner, &[&large, r#"{"n":0}"#]).await, kinds);
    assert_eq!(home.events(run).await, [value(r#"{"n":0}"#)]);

    // Every one it may say but the one it said is still there to be said,
    // and what is none is refused as that and not as one too many.
    let batch = [r#"{"n":1}"#; 256];
    for said in (0..MOST).step_by(256) {
        let mut taken = vec![None; 256];
        if said + 256 == MOST {
            taken[255] = Some("resource_limit".to_owned());
        }
        assert_eq!(says(&mut runner, &batch).await, taken, "after {said}");
    }
    let last = says(&mut runner, &["7", r#"{"n":1}"#]).await;
    assert_eq!(
        last,
        ["dispatch_error", "resource_limit"].map(|kind| Some(kind.to_owned()))
    );
}

#[tokio::test]
async fn what_a_tree_may_say_is_spent_by_every_run_of_it() {
    let (home, mut worker) = family(vec![]).await;
    let (root, _, mut runner) = attached(&home, &mut worker, PARENT, "api#go").await;
    let (id, _, mut below) = child(&mut runner, "ck_1", "r:local.child:1.0.0").await;
    let batch = [r#"{"n":1}"#; 256];
    for _ in 0..MOST / 512 {
        for by in [&mut runner, &mut below] {
            assert_eq!(says(by, &batch).await, vec![None; 256]);
        }
    }
    for by in [&mut runner, &mut below] {
        let more = says(by, &[r#"{"n":1}"#]).await;
        assert_eq!(more, [Some("resource_limit".to_owned())]);
    }
    assert!(!home.events(root).await.is_empty() && !home.events(id).await.is_empty());
}

/// A guest may pass over a refusal, so its tree ends once it has said all it
/// may in bytes: whatever its runner closes it with afterwards, it is not said
/// to have completed.
#[tokio::test]
async fn a_tree_that_said_all_it_may_is_never_completed() {
    let (home, mut worker) = family(vec![]).await;
    let (root, _, mut runner) = attached(&home, &mut worker, PARENT, "api#go").await;
    let (id, _, mut below) = child(&mut runner, "ck_1", "r:local.child:1.0.0").await;
    // As long as one may be, and as many of them as 16 MiB are.
    let long = format!(r#"{{"n":"{}"}}"#, "x".repeat(65_536 - 8));
    for _ in 0..16 {
        for by in [&mut runner, &mut below] {
            assert_eq!(says(by, &[long.as_str(); 8]).await, vec![None; 8]);
        }
    }
    // What the home writes of a refusal is an event as well.
    let denial = json!({ "message": "No.", "type": "domain_blocked" }).to_string();
    let told = below.call(Callback::RecordDenial, &denial).await;
    assert_eq!(told, Reply::Ok(Value::Bool(true)));

    let closed = completed(&runner, 200);
    let refused = runner.call(Callback::Complete, &closed).await.refused();
    assert_eq!(refused.0, "ended");
    let state = home.run(root).await.unwrap().state;
    assert!(
        matches!(&state, RunState::Ended(RunEnd::Failed(why)) if why.reason.as_str() == "said_too_much"),
        "{state:?}"
    );
    assert_eq!(
        home.run(id).await.unwrap().state,
        RunState::Ended(RunEnd::Stopped)
    );
}

/// A runner speaks for the attempt whose keys it holds, and says so of no
/// other: not of its child, of its parent, or of the attempt before.
#[tokio::test]
async fn nobody_says_anything_in_another_run_s_name() {
    let (home, mut worker) = family(vec![]).await;
    let (root, _, mut runner) = attached(&home, &mut worker, PARENT, "api#go").await;
    let (id, _, mut below) = child(&mut runner, "ck_1", "r:local.child:1.0.0").await;
    let said = r#"{"n":1}"#;
    let mut earlier = runner.attempt.clone();
    earlier.fence = 0;
    let mut mixed = runner.attempt.clone();
    mixed.execution_id = below.attempt.execution_id.clone();
    let others = [below.attempt.clone(), earlier, mixed];
    for other in &others {
        let refused = runner
            .call(Callback::PushDeltas, &deltas(other, &[said]))
            .await;
        assert_eq!(refused.refused().0, "lost");
    }
    let above = deltas(&runner.attempt, &[said]);
    let refused = below.call(Callback::PushDeltas, &above).await;
    assert_eq!(refused.refused().0, "lost");
    // Nor is one of its own taken that stands beside another's.
    let both = |runner: &Runner| {
        let own: serde_json::Value =
            serde_json::from_str(&deltas(&runner.attempt, &[said])).unwrap();
        let other: serde_json::Value = serde_json::from_str(&deltas(&others[0], &[said])).unwrap();
        json!({ "deltas": [own["deltas"][0], other["deltas"][0]] }).to_string()
    };
    let refused = runner.call(Callback::PushDeltas, &both(&runner)).await;
    assert_eq!(refused.refused().0, "lost");
    assert!(home.events(root).await.is_empty() && home.events(id).await.is_empty());

    // And nothing more once it is over.
    home.stop(root).await;
    for by in [&mut runner, &mut below] {
        let own = deltas(&by.attempt, &[said]);
        let refused = by.call(Callback::PushDeltas, &own).await;
        assert_eq!(refused.refused().0, "ended");
    }
    assert!(home.events(root).await.is_empty() && home.events(id).await.is_empty());
}

/// A person is told what their reagent was refused, by its kind alone.
#[tokio::test]
async fn a_denial_is_told_by_its_kind_and_a_failure_is_none() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    let (run, _, mut runner) = attached(&home, &mut worker, HTTP, "api#fetch").await;
    for kind in ["domain_blocked", "dns_error", "made up", "rate_limited"] {
        let said = json!({ "message": "its own words", "type": kind }).to_string();
        let taken = runner.call(Callback::RecordDenial, &said).await;
        assert_eq!(taken.ok(), value("true"), "{kind}");
    }
    let told = ["domain_blocked", "rate_limited"];
    let told = told.map(|kind| value(&json!({ "denied": kind }).to_string()));
    assert_eq!(home.events(run).await, told);
}
