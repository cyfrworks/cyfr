// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The runs a run starts, and what each may do to the other.

use opus::Origin;
use opus::testkit::starts;
use prima::json::Value;
use prima::locus::authority::Authority;
use prima::locus::worker::Assignment;
use prima::{Generation, RunId, ScopeId, ScopeSet, SharedThreadId, TurnId};
use sanctum::{Caller, TurnClaim};

use super::*;

pub(super) const PARENT: &str = "r:local.parent";
pub(super) const CHILD: &str = "r:local.child:1.0.0";

/// A home whose first person holds a reagent that may start another, and
/// itself, and what reads and writes their files.
pub(super) async fn family(lines: Vec<LineAnswer>) -> (Home, Worker) {
    let (home, worker) = home(lines, FakeCustody::default()).await;
    let limits =
        json!({ "limits": { "timeout": "2m", "rate_limit": { "requests": 7, "window": "1m" } } });
    home.holds_reagent(
        "child",
        json!({
            "caps": {
                "limits": limits["limits"],
                "storage": { "paths": ["data/"], "actions": ["read", "write"] },
            },
            "defaults": { "n": 1 },
        }),
    )
    .await;
    home.holds_reagent(
        "parent",
        json!({
            "caps": { "limits": { "timeout": "1m" } },
            "dependencies": { "static": [CHILD, "r:local.parent:1.0.0", "r:local.gone:1.0.0"] },
        }),
    )
    .await;
    (home, worker)
}

pub(super) fn asks_for(key: &str, reference: &str) -> String {
    format!(
        r#"{{"args":{{"n":1}},"child_key":"{key}","function":"api#go","need":null,"reference":"{reference}"}}"#
    )
}

/// The child `runner` starts under `key`, and its own runner.
pub(super) async fn child(
    runner: &mut Runner,
    key: &str,
    reference: &str,
) -> (RunId, Assignment, Runner) {
    let answer = runner
        .call(Callback::AdmitChild, &asks_for(key, reference))
        .await;
    let (assignment, child) = runner.child(&answer.ok());
    (id_of(&assignment), assignment, child)
}

fn id_of(assignment: &Assignment) -> RunId {
    let (_, id) = assignment.attempt.execution_id.split_once('/').unwrap();
    RunId::parse(id).unwrap()
}

/// What a guest is told a call was refused for.
pub(super) fn guest(reply: Reply) -> String {
    let (error, fields) = reply.refused();
    assert_eq!(error, "guest_error", "{fields}");
    let kind = value(&fields);
    kind.get("type").unwrap().as_text().unwrap().to_owned()
}

fn released(key: &str) -> String {
    format!(r#"{{"child_key":"{key}"}}"#)
}

const RATE: &str = r#"{"bucket":"b"}"#;

#[tokio::test]
async fn a_child_is_a_run_of_its_own_under_the_one_that_asked() {
    let (home, mut worker) = family(vec![]).await;
    let (parent, given, mut runner) = attached(&home, &mut worker, PARENT, "api#go").await;
    let answer = runner
        .call(Callback::AdmitChild, &asks_for("ck_1", CHILD))
        .await
        .ok();
    assert_eq!(
        answer.get("input").unwrap().as_text(),
        Some(r#"{"args":{"n":1},"defaults":{"n":1},"function":"api#go"}"#)
    );
    let (assignment, mut child) = runner.child(&answer);
    let id = id_of(&assignment);

    // It is told where it stands: under the run that asked, in its tree, on
    // its runner's own service, and stopped no later than it.
    let above = &given.assignment;
    assert_eq!(
        assignment.parent_execution_id.as_deref(),
        Some(above.attempt.execution_id.as_str())
    );
    assert_eq!(assignment.root_execution_id, above.attempt.execution_id);
    assert_eq!(assignment.boot, above.boot);
    assert_eq!(assignment.member, above.member);
    assert_eq!(assignment.attempt.service, above.attempt.service);
    assert_eq!(assignment.actor, above.actor);
    assert_eq!(assignment.timeout_ms, 120_000);
    assert_eq!(assignment.deadline, above.deadline);
    assert_eq!(assignment.reagent.reference, CHILD);
    let authority = Authority::read(&assignment.authority).unwrap();
    assert_eq!(authority.node.as_deref(), Some("r:local.child"));
    assert_eq!(authority.limits.rate_requests, 7);
    let chain = assignment.authority.get("chain").unwrap();
    assert_eq!(chain, &value(r#"["r:local.parent","r:local.child"]"#));
    assert_eq!(assignment.authority.get("depth"), Some(&value("1")));
    // Its token is this home's, and a runner that claims it is its own.
    let signed = prima::locus::worker::Token::from_wire(
        answer
            .get("assignment")
            .unwrap()
            .as_text()
            .unwrap()
            .to_owned(),
    );
    let key = crate::support::root().assign_key();
    assert_eq!(
        Assignment::verify(&signed, &key, crate::support::now_ms()),
        Ok(assignment)
    );

    let view = home.run(id).await.unwrap();
    assert_eq!(
        (view.parent, view.origin),
        (Some(parent), Origin::Interactive)
    );
    assert_eq!(view.state, RunState::Running);
    assert_eq!(view.entry.to_string(), CHILD);
    assert_eq!(
        view.read_scopes,
        ScopeSet::from_iter([ScopeId::Athanor(home.athanor)])
    );
    assert!(home.holds(id).await);
    // The worker service is not asked to start it: it runs beside its parent.
    assert!(worker.started.try_recv().is_err());

    // It calls under its own keys, without a claim, and holds its own lease.
    assert_eq!(
        child.call(Callback::TakeRate, RATE).await.ok(),
        value("true")
    );
    let digest = &home.run(id).await.unwrap().entry;
    assert_eq!(digest.to_string(), CHILD);
    let renew = format!(r#"{{"attempts":["{}"]}}"#, child.attempt.attempt);
    child.call(Callback::Renew, &renew).await.ok();
    // And nothing under its parent's: they are another attempt's.
    let mut fields = child.fields();
    fields.attempt = runner.attempt.clone();
    let forged = child
        .call_as(Callback::TakeRate, RATE, fields, |_| {})
        .await;
    let plain = Reply::Plain(401, r#"{"v":5,"error":"bad_mac"}"#.to_owned());
    assert_eq!(forged, plain);
}

#[tokio::test]
async fn a_repeat_under_a_child_s_key_is_that_child_and_another_call_under_it_is_none() {
    let (home, mut worker) = family(vec![]).await;
    let (_, _, mut runner) = attached(&home, &mut worker, PARENT, "api#go").await;
    let (id, first, mut own) = child(&mut runner, "ck_1", CHILD).await;
    let (again, second, _) = child(&mut runner, "ck_1", CHILD).await;
    assert_eq!((id, &first.attempt), (again, &second.attempt));
    assert_eq!(first.deadline, second.deadline);
    // It took one place of the tree, whatever it was asked: seven are left.
    for n in 2..=8 {
        child(&mut runner, &format!("ck_{n}"), CHILD).await;
    }
    let full = asks_for("ck_9", CHILD);
    assert_eq!(
        guest(runner.call(Callback::AdmitChild, &full).await),
        "resource_limit"
    );

    let other = asks_for("ck_1", CHILD).replace(r#""n":1"#, r#""n":2"#);
    assert_eq!(
        guest(runner.call(Callback::AdmitChild, &other).await),
        "invalid_request"
    );
    let other = asks_for("ck_1", "r:local.parent:1.0.0");
    assert_eq!(
        guest(runner.call(Callback::AdmitChild, &other).await),
        "invalid_request"
    );

    // Once it has ended its key names nothing that runs.
    own.call(Callback::Complete, &completed(&own, 200))
        .await
        .ok();
    let over = runner
        .call(Callback::AdmitChild, &asks_for("ck_1", CHILD))
        .await;
    assert_eq!(over.refused().0, "lost");
}

#[tokio::test]
async fn two_that_ask_at_once_under_one_key_are_handed_one_child() {
    let (home, mut worker) = family(vec![]).await;
    let (_, started, mut runner) = attached(&home, &mut worker, PARENT, "api#go").await;
    let mut beside = Runner::of(&home.opus, &started, "run_one");
    let asked = asks_for("ck_1", CHILD);
    let (one, other) = tokio::join!(
        runner.call(Callback::AdmitChild, &asked),
        beside.call(Callback::AdmitChild, &asked)
    );
    let ids = [one, other].map(|reply| id_of(&runner.child(&reply.ok()).0));
    assert_eq!(ids[0], ids[1]);
}

/// What admits a child is what the runtime of a Locus keeps of the answer until it
/// has all of it: 64 KiB hold it, 96 as it is sealed, for the most that a manifest
/// can name.
#[tokio::test]
async fn what_admits_a_child_that_reaches_all_it_can_name_is_within_64_kib() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    let label = "a".repeat(62);
    let last = "b".repeat(63);
    let domains: Vec<String> = (10..74)
        .map(|n| format!("{n}{}.{label}.{label}.{last}", &label[1..]))
        .collect();
    assert_eq!((domains.len(), domains[0].len()), (64, 253));
    home.holds_reagent(
        "child",
        json!({ "caps": { "egress": { "domains": domains } } }),
    )
    .await;
    let names = json!({ "dependencies": { "static": [CHILD] } });
    home.holds_reagent("parent", names).await;
    let (_, _, mut runner) = attached(&home, &mut worker, PARENT, "api#go").await;
    let asked = asks_for("ck_1", CHILD);
    let answer = runner.call(Callback::AdmitChild, &asked).await.ok();
    let (assignment, _) = runner.child(&answer);
    let authority = Authority::read(&assignment.authority).unwrap();
    assert_eq!(authority.egress.domains, domains);
    let parts = ["assignment", "attempt_keys"].map(|name| answer.get(name).unwrap());
    let bytes: usize = parts.iter().map(|it| it.as_text().unwrap().len()).sum();
    assert!((40_000..64 * 1024).contains(&bytes), "{bytes}");
}

#[tokio::test]
async fn a_child_the_manifest_does_not_name_is_refused_and_the_refusal_is_told() {
    let (home, mut worker) = family(vec![]).await;
    let (run, _, mut runner) = attached(&home, &mut worker, PARENT, "api#go").await;
    let mut refused = async |args: String| guest(runner.call(Callback::AdmitChild, &args).await);
    // One its person holds, and one at another version than is named.
    for undeclared in [
        "r:local.http:2.0.4",
        "r:local.child:1.0.1",
        "t:local.canvas:0.15.6",
    ] {
        assert_eq!(refused(asks_for("ck_1", undeclared)).await, "tool_denied");
    }
    assert_eq!(
        home.events(run).await,
        vec![value(r#"{"denied":"child_undeclared"}"#); 3]
    );
    // One that names a credential is refused for that before anything else,
    // whether or not the manifest names it, and that is told without the name.
    for reference in ["r:local.http:2.0.4", CHILD] {
        let named = asks_for("ck_1", reference)
            .replace(r#""function""#, r#""connection":"Personal","function""#);
        assert_eq!(refused(named).await, "connection_not_granted");
    }
    assert_eq!(
        home.events(run).await[3..],
        vec![value(r#"{"denied":"child_connection"}"#); 2]
    );
    // One it names that its person does not hold.
    assert_eq!(
        refused(asks_for("ck_1", "r:local.gone:1.0.0")).await,
        "dispatch_error"
    );
    let own = asks_for("ck_1", CHILD);
    for malformed in [
        asks_for("ck_1", "r:local.child"),
        asks_for("ck_1", "child"),
        own.replace("api#go", "go"),
        own.replace(r#"{"n":1}"#, "[1]"),
        own.replace(r#""need":null"#, r#""need":"source""#),
    ] {
        assert_eq!(refused(malformed).await, "invalid_request");
    }
    // None of them took anything: the tree may start as many as before.
    for n in 1..=8 {
        child(&mut runner, &format!("ck_{n}"), CHILD).await;
    }
}

#[tokio::test]
async fn a_ninth_level_is_not_reached() {
    let (home, mut worker) = family(vec![]).await;
    let (root, _, runner) = attached(&home, &mut worker, PARENT, "api#go").await;
    let itself = "r:local.parent:1.0.0";
    let mut line = vec![(root, runner)];
    for depth in 1..=8u64 {
        let (_, above) = line.last_mut().unwrap();
        let (id, assignment, own) = child(above, "ck", itself).await;
        assert_eq!(assignment.authority.get("depth"), Some(&Value::from(depth)));
        let chain = assignment.authority.get("chain").unwrap();
        assert_eq!(chain.as_list().unwrap().len() as u64, depth + 1);
        line.push((id, own));
    }
    let (_, deepest) = line.last_mut().unwrap();
    let deeper = asks_for("ck", itself);
    let deeper = deepest.call(Callback::AdmitChild, &deeper).await;
    // It is told that it is too deep, and not that too many are open, which
    // is so of any that is as deep as this.
    let (error, told) = deeper.refused();
    assert_eq!(error, "guest_error");
    assert!(
        told.contains("resource_limit") && told.contains("so deep"),
        "{told}"
    );

    // All of them end with the first, each said to have been stopped, and
    // none is answered anything more.
    home.stop(root).await;
    for (id, runner) in &mut line {
        assert_eq!(
            home.run(*id).await.unwrap().state,
            RunState::Ended(RunEnd::Stopped)
        );
        assert_eq!(
            runner.call(Callback::TakeRate, RATE).await.refused().0,
            "ended"
        );
        assert!(!home.holds(*id).await);
    }
}

#[tokio::test]
async fn what_a_tree_may_start_is_spent_by_every_run_of_it() {
    let (home, mut worker) = family(vec![]).await;
    let (_, _, mut root) = attached(&home, &mut worker, PARENT, "api#go").await;
    let (_, _, mut below) = child(&mut root, "mid", "r:local.parent:1.0.0").await;
    // Seven more at once, wherever in the tree they are asked for.
    let mut open = Vec::new();
    for n in 0..7 {
        let by = if n % 2 == 0 { &mut root } else { &mut below };
        open.push(child(by, &format!("ck_{n}"), CHILD).await.2);
    }
    for by in [&mut root, &mut below] {
        let more = asks_for("more", CHILD);
        let more = by.call(Callback::AdmitChild, &more).await;
        assert_eq!(guest(more), "resource_limit");
    }
    // One that ends makes room for one, until the tree has started all it may.
    for n in 7..63 {
        let mut ended = open.pop().unwrap();
        ended
            .call(Callback::Complete, &completed(&ended, 200))
            .await
            .ok();
        let by = if n % 2 == 0 { &mut root } else { &mut below };
        open.push(child(by, &format!("ck_{n}"), CHILD).await.2);
    }
    let mut last = open.pop().unwrap();
    last.call(Callback::Complete, &completed(&last, 200))
        .await
        .ok();
    let over = asks_for("over", CHILD);
    let spent = root.call(Callback::AdmitChild, &over).await;
    assert_eq!(guest(spent), "resource_limit");
}

#[tokio::test]
async fn a_child_that_is_given_back_ends_and_makes_room() {
    let (home, mut worker) = family(vec![]).await;
    let (_, _, mut runner) = attached(&home, &mut worker, PARENT, "api#go").await;
    let (id, _, mut own) = child(&mut runner, "ck_1", CHILD).await;
    for _ in 0..2 {
        // The same again is as harmless as the first.
        let back = runner.call(Callback::ReleaseChild, &released("ck_1")).await;
        assert_eq!(back.ok(), value("true"));
    }
    let state = home.run(id).await.unwrap().state;
    assert!(
        matches!(&state, RunState::Ended(RunEnd::Failed(why)) if why.reason.as_str() == "child_given_back"),
        "{state:?}"
    );
    assert_eq!(
        own.call(Callback::TakeRate, RATE).await.refused().0,
        "ended"
    );
    for n in 2..=9 {
        child(&mut runner, &format!("ck_{n}"), CHILD).await;
    }

    // Another run names none of them: a key is its own attempt's.
    let (_, _, mut stranger) = attached(&home, &mut worker, PARENT, "api#go").await;
    for key in ["ck_2", "nothing"] {
        let taken = stranger.call(Callback::ReleaseChild, &released(key)).await;
        assert_eq!(taken.refused().0, "lost");
    }
    let its_own = child(&mut stranger, "ck_2", CHILD).await.0;
    assert_eq!(home.run(its_own).await.unwrap().state, RunState::Running);
}

/// Its runner gives back what it could not start, whatever its guest asked
/// before.
#[tokio::test]
async fn a_run_that_calls_without_end_gives_a_child_back_and_makes_room() {
    let (home, mut worker) = family(vec![]).await;
    let (_, _, mut root) = attached(&home, &mut worker, PARENT, "api#go").await;
    let (_, _, mut below) = child(&mut root, "mid", "r:local.parent:1.0.0").await;
    let (id, ..) = child(&mut root, "ck_1", CHILD).await;
    for n in 0..6 {
        child(&mut below, &format!("ck_{n}"), CHILD).await;
    }
    let more = asks_for("more", CHILD);
    let more = below.call(Callback::AdmitChild, &more).await;
    assert_eq!(guest(more), "resource_limit");
    root.has_called_without_end();
    let back = root.call(Callback::ReleaseChild, &released("ck_1")).await;
    assert_eq!(back.ok(), value("true"));
    let state = home.run(id).await.unwrap().state;
    assert!(
        matches!(&state, RunState::Ended(RunEnd::Failed(why)) if why.reason.as_str() == "child_given_back"),
        "{state:?}"
    );
    child(&mut below, "more", CHILD).await;
}

/// A home that could not hear another run's life starts none, and those that it
/// has go on to their end.
#[tokio::test]
async fn a_home_with_as_many_runs_as_it_can_hear_starts_no_child_and_loses_no_run() {
    let (home, mut worker) = family(vec![]).await;
    let (_, _, mut runner) = attached(&home, &mut worker, PARENT, "api#go").await;
    let (_, _, mut below) = child(&mut runner, "ck_1", CHILD).await;
    runner.is_among_all_the_home_can_have();
    // Whatever was refused so took no place in its tree, and was not begun.
    for n in 0..9 {
        let more = asks_for(&format!("more_{n}"), CHILD);
        let more = runner.call(Callback::AdmitChild, &more).await;
        assert_eq!(more.refused().0, "unavailable");
    }
    let lost = runner
        .call(Callback::ReleaseChild, &released("more_0"))
        .await;
    assert_eq!(lost.refused().0, "lost");
    // Nor is another claimed.
    home.start(PARENT, "api#go", json!({})).await;
    let started = worker.started.recv().await.unwrap();
    let mut late = Runner::of(&home.opus, &started, "run_late");
    assert_eq!(late.attach(&started).await.refused().0, "unavailable");
    for its in [&mut below, &mut runner] {
        let renew = format!(r#"{{"attempts":["{}"]}}"#, its.attempt.attempt);
        its.call(Callback::Renew, &renew).await.ok();
        let outcome = completed(its, 200);
        its.call(Callback::Complete, &outcome).await.ok();
    }
}

/// The runner hands a parent its child's result once the home has answered
/// the child's close: whatever the child read is the parent's by then.
#[tokio::test]
async fn a_parent_has_read_what_its_child_read_before_it_is_handed_its_result() {
    let (home, mut worker) = family(vec![LineAnswer::Allow; 4]).await;
    let (parent, _, mut runner) = attached(&home, &mut worker, PARENT, "api#go").await;
    let own = ScopeId::Athanor(home.athanor);
    let [studio, pair] = [1, 2].map(|n| ScopeId::Shared(SharedThreadId::mint(1, [n; 10])));
    let scopes = async |run| home.run(run).await.unwrap().read_scopes;
    home.papers.has(
        home.athanor,
        "data/studio.md",
        b"of the studio",
        ScopeSet::from_iter([studio]),
    );
    home.papers.has(
        home.athanor,
        "data/pair.md",
        b"of the pair",
        ScopeSet::from_iter([pair]),
    );
    let read = |path: &str| format!(r#"{{"action":"read","ask_no":1,"path":"{path}"}}"#);

    let (first, _, mut one) = child(&mut runner, "ck_1", CHILD).await;
    one.call(Callback::Storage, &read("data/studio.md"))
        .await
        .ok();
    assert_eq!(scopes(first).await, ScopeSet::from_iter([own, studio]));
    assert_eq!(scopes(parent).await, ScopeSet::from_iter([own]));
    one.call(Callback::Complete, &completed(&one, 200))
        .await
        .ok();
    assert_eq!(scopes(parent).await, ScopeSet::from_iter([own, studio]));

    // Why one failed is handed on too, and one started after it is started
    // with all its parent has read.
    let (second, _, mut other) = child(&mut runner, "ck_2", CHILD).await;
    assert_eq!(scopes(second).await, ScopeSet::from_iter([own, studio]));
    other
        .call(Callback::Storage, &read("data/pair.md"))
        .await
        .ok();
    let failed = completed(&other, 200)
        .replace(
            r#""output":{"ok":{"status":200}}"#,
            r#""abandoned":false,"error":"boom""#,
        )
        .replace("completed", "failed");
    assert_eq!(
        other.call(Callback::Fail, &failed).await.ok(),
        value(r#""boom""#)
    );
    assert_eq!(
        scopes(parent).await,
        ScopeSet::from_iter([own, studio, pair])
    );
}

/// A turn may tell a run anything it has read, in what it calls it with. So
/// that is what the run has read too, before it does anything, and what it
/// starts itself after it.
#[tokio::test]
async fn a_run_that_a_turn_starts_has_read_all_its_turn_had() {
    let (home, mut worker) = family(vec![]).await;
    let own = ScopeId::Athanor(home.athanor);
    let studio = ScopeId::Shared(SharedThreadId::mint(1, [1; 10]));
    let scopes = async |run| home.run(run).await.unwrap().read_scopes;
    let (turn, fence) = (TurnId::mint(1, [1; 10]), Generation::FIRST);
    let step = home.begins(turn);
    home.turns
        .reads(home.me, step, &ScopeSet::from_iter([studio]));
    let caller = Caller::Turn(TurnClaim::new(turn, fence, home.me, None));
    let run = home.start_as(&caller, None, PARENT, "api#go", json!({}));
    let run = run.await.unwrap();
    assert_eq!(scopes(run).await, ScopeSet::from_iter([own, studio]));

    let started = worker.started.recv().await.unwrap();
    let mut runner = Runner::of(&home.opus, &started, "run_one");
    runner.attach(&started).await.ok();
    let (its_own, _, _) = child(&mut runner, "ck_1", CHILD).await;
    assert_eq!(scopes(its_own).await, ScopeSet::from_iter([own, studio]));

    // What a person starts was told what they chose to tell it.
    let theirs = home.start(PARENT, "api#go", json!({})).await;
    assert_eq!(scopes(theirs).await, ScopeSet::from_iter([own]));
}

/// A transaction that ran past its time was undone. The one that writes a run
/// down is done again, and one of the Gate's before it says nothing of the
/// call: none has whoever asked told for good that there is no run.
#[tokio::test]
async fn a_run_is_not_refused_for_a_transaction_that_ran_past_its_time() {
    let (home, mut worker) = family(vec![]).await;
    let (turn, fence) = (TurnId::mint(1, [1; 10]), Generation::FIRST);
    home.begins(turn);
    let caller = Caller::Turn(TurnClaim::new(turn, fence, home.me, None));
    let mut done_again = 0;
    for others in 0.. {
        home.runs_over.after(others);
        let key = format!("k{others}");
        let start = || home.start_as(&caller, Some(&key), PARENT, "api#go", json!({}));
        let first = start().await;
        if home.runs_over.is_due() {
            break;
        }
        let run = match first {
            Ok(run) => {
                done_again += 1;
                run
            }
            Err(why) => {
                assert!(why.says_nothing(), "the one after {others}: {why:?}");
                start().await.unwrap()
            }
        };
        let started = worker.started.recv().await.unwrap();
        let id = &started.assignment.attempt.execution_id;
        assert!(id.ends_with(&run.to_string()), "{id}");
        assert!(worker.started.try_recv().is_err());
    }
    assert!(done_again > 0);
}

#[tokio::test]
async fn a_child_ends_when_the_run_that_asked_does_however_that_ends() {
    let (home, mut worker) = family(vec![]).await;
    for closes in [true, false] {
        let (parent, _, mut runner) = attached(&home, &mut worker, PARENT, "api#go").await;
        let (id, _, mut own) = child(&mut runner, "ck_1", CHILD).await;
        if closes {
            runner
                .call(Callback::Complete, &completed(&runner, 200))
                .await
                .ok();
        } else {
            let exited = format!(
                r#"{{"attempts":["{}"],"member":"{}","runner":"run_one"}}"#,
                runner.attempt.attempt, runner.member
            );
            report(&home.opus, Callback::RunnerExited, &exited).await;
        }
        assert!(matches!(
            home.run(parent).await.unwrap().state,
            RunState::Ended(_)
        ));
        assert_eq!(
            home.run(id).await.unwrap().state,
            RunState::Ended(RunEnd::Stopped)
        );
        let late = own.call(Callback::Complete, &completed(&own, 200)).await;
        assert_eq!(late.refused().0, "ended");
        let nobody = runner
            .call(Callback::AdmitChild, &asks_for("ck_2", CHILD))
            .await;
        assert_eq!(nobody.refused().0, "ended");
    }
    // One whose own time is up ends alone.
    let (parent, _, mut runner) = attached(&home, &mut worker, PARENT, "api#go").await;
    home.clock.advance_ms(100_000);
    let (id, _, _own) = child(&mut runner, "ck_1", CHILD).await;
    let renew = format!(r#"{{"attempts":["{}"]}}"#, runner.attempt.attempt);
    home.clock.advance_ms(70_000);
    runner.call(Callback::Renew, &renew).await.ok();
    home.clock.advance_ms(110_000);
    home.tends().await;
    assert!(expired(&home, id).await);
    assert_eq!(home.run(parent).await.unwrap().state, RunState::Running);
}

/// A component of so many parts, each with a memory of its own.
fn composed(parts: usize) -> Vec<u8> {
    let module = b"\0asm\x01\0\0\0\x05\x03\x01\0\x01";
    let part = [&b"\0asm\x0d\0\x01\0\x01\x0d"[..], module].concat();
    let part = [&[4, 23][..], &part].concat();
    [&b"\0asm\x0d\0\x01\0"[..], &part.repeat(parts)].concat()
}

/// A runner refuses whatever holds more memories than its assignment allows
/// for, so it is told of all that was built in, and of no more than it may be.
#[tokio::test]
async fn a_runner_is_told_how_many_reagents_are_built_into_the_one_it_runs() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    for (parts, built_in) in [(1, 0), (2, 1), (3, 2), (4, 2)] {
        let name = format!("of-{parts}");
        let entry = format!("r:local.{name}:1.0.0");
        let declares = json!({ "dependencies": { "static": [entry] } });
        home.holds_bytes(&name, "1.0.0", declares, &composed(parts))
            .await;
        let (_, given, mut runner) = attached(&home, &mut worker, &entry, "api#go").await;
        assert_eq!(given.assignment.reagent.libraries, built_in, "{parts}");
        let (_, child, _) = child(&mut runner, "ck_1", &entry).await;
        assert_eq!(child.reagent.libraries, built_in, "{parts}, as a child");
    }
}

/// A child is asked for as whatever began its tree is.
#[tokio::test]
async fn a_child_of_a_schedule_s_run_is_a_schedule_s() {
    let (home, mut worker) = family(vec![]).await;
    let who = (home.me, home.athanor);
    let begun = starts(&home.opus, who, Origin::Schedule, (PARENT, "api#go"));
    let run = begun.await.unwrap();
    let started = worker.started.recv().await.unwrap();
    let mut runner = Runner::of(&home.opus, &started, "run_one");
    runner.attach(&started).await.ok();
    let (id, _, _) = child(&mut runner, "ck_1", CHILD).await;
    let view = home.run(id).await.unwrap();
    assert_eq!((view.origin, view.parent), (Origin::Schedule, Some(run)));
}
