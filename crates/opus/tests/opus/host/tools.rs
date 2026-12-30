// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The operations a run calls through the Gate.

use prima::{Reason, Refusal, ScopeId, ScopeSet, SharedThreadId};

use super::children::{PARENT, child, family, guest};
use super::*;
use crate::support::Served;

const CALLER: &str = "r:local.caller";

async fn caller() -> (Home, Worker) {
    let (home, worker) = home(vec![], FakeCustody::default()).await;
    home.holds_reagent("caller", json!({})).await;
    (home, worker)
}

fn uses(tool: &str) -> String {
    let args = json!({ "arguments": { "text": "hi" }, "server": "notes", "tool": tool });
    json!({ "action": "call", "args": args, "name": "toolserver" }).to_string()
}

fn no(class: Class, reason: &'static str) -> Served {
    Served::Refuses(Refusal::new(class, Reason::new(reason), "As told."), vec![])
}

#[tokio::test]
async fn a_tool_is_called_as_the_run_and_what_it_drew_on_is_the_run_s_before_its_answer_is() {
    let (home, mut worker) = caller().await;
    let (run, _, mut runner) = attached(&home, &mut worker, CALLER, "api#go").await;
    let own = ScopeId::Athanor(home.athanor);
    let studio = ScopeId::Shared(SharedThreadId::mint(1, [1; 10]));
    home.servers
        .then(Served::Returns(r#"{"added":true}"#, vec![studio]));
    let answer = runner.call(Callback::ToolCall, &uses("add")).await.ok();
    let returned = answer.get("returned").unwrap();
    assert_eq!(
        returned.get("content").unwrap().as_text(),
        Some(r#"{"added":true}"#)
    );
    assert_eq!(home.servers.asked(), ["add"]);
    let view = home.run(run).await.unwrap();
    assert_eq!(view.read_scopes, ScopeSet::from_iter([own, studio]));
    assert_eq!(view.uncertain_posts, []);
}

#[tokio::test]
async fn what_a_refused_tool_was_told_from_is_the_run_s_before_it_is_told_why() {
    let (home, mut worker) = caller().await;
    let (run, _, mut runner) = attached(&home, &mut worker, CALLER, "api#go").await;
    let own = ScopeId::Athanor(home.athanor);
    let studio = ScopeId::Shared(SharedThreadId::mint(1, [1; 10]));
    let taken = Refusal::new(Class::Conflict, Reason::new("taken"), "It is taken.");
    home.servers.then(Served::Refuses(taken, vec![studio]));
    let refused = runner.call(Callback::ToolCall, &uses("add")).await;
    assert_eq!(guest(refused), "dispatch_error");
    let read = home.run(run).await.unwrap().read_scopes;
    assert_eq!(read, ScopeSet::from_iter([own, studio]));
}

#[tokio::test]
async fn an_operation_no_manifest_names_or_no_run_may_call_is_not_called() {
    let (home, mut worker) = caller().await;
    let (run, _, mut runner) = attached(&home, &mut worker, CALLER, "api#go").await;
    let mut kind = async |args: String| guest(runner.call(Callback::ToolCall, &args).await);
    for (from, to) in [
        ("toolserver", "file"),
        ("\"call\"", "\"create\""),
        ("toolserver", "run"),
    ] {
        assert_eq!(kind(uses("add").replace(from, to)).await, "tool_denied");
    }
    assert_eq!(
        home.events(run).await,
        vec![value(r#"{"denied":"tool_undeclared"}"#); 3]
    );
    for (from, to) in [
        ("toolserver", "Tool Server"),
        ("\"call\"", "\"call.now\""),
        (r#"{"arguments""#, r#"{"more":1,"arguments""#),
        (r#""tool":"add""#, r#""tool":"""#),
    ] {
        assert_eq!(
            kind(uses("add").replace(from, to)).await,
            "invalid_argument",
            "{to}"
        );
    }
    assert!(home.servers.asked().is_empty());
}

#[tokio::test]
async fn a_tool_that_may_have_acted_is_answered_nothing_and_kept() {
    let (home, mut worker) = caller().await;
    let (run, _, mut runner) = attached(&home, &mut worker, CALLER, "api#go").await;
    home.servers.then(no(Class::Uncertain, "answer_lost"));
    let mut fields = runner.fields();
    fields.nonce = "n_tool".to_owned();
    let answered = runner
        .call_as(Callback::ToolCall, &uses("add"), fields, |_| {})
        .await;
    assert_eq!(answered, Reply::Nothing);
    let post = opus::UncertainPost {
        op: "tool_call".to_owned(),
        key: "n_tool".to_owned(),
    };
    assert_eq!(
        home.run(run).await.unwrap().uncertain_posts,
        std::slice::from_ref(&post)
    );
    // What was surely refused is told so. One that ran out of time before
    // it was asked did nothing either.
    for (class, reason, kind) in [
        (Class::Forbidden, "not_yours", "tool_denied"),
        (Class::Timeout, "send_timeout", "dispatch_error"),
        (Class::RateLimited, "too_often", "resource_limit"),
    ] {
        home.servers.then(no(class, reason));
        assert_eq!(
            guest(runner.call(Callback::ToolCall, &uses("add")).await),
            kind
        );
    }
    assert_eq!(home.run(run).await.unwrap().uncertain_posts, [post]);
}

#[tokio::test]
async fn a_tool_that_never_answers_is_let_go_of_at_its_deadline() {
    let (home, mut worker) = caller().await;
    let (run, _, mut runner) = attached(&home, &mut worker, CALLER, "api#go").await;
    // From here on nothing waits on a socket, and the clock is the test's.
    tokio::time::pause();
    let began = tokio::time::Instant::now();
    // As many as a tree may call at once, and each gives its place back.
    for _ in 0..9 {
        home.servers.then(Served::Stalls);
        let answered = runner.call(Callback::ToolCall, &uses("add")).await;
        assert_eq!(answered, Reply::Nothing);
    }
    assert_eq!(began.elapsed().as_secs(), 9 * 30);
    assert_eq!(home.run(run).await.unwrap().uncertain_posts.len(), 9);
    assert_eq!(home.run(run).await.unwrap().state, RunState::Running);
}

/// The tools of a tree are its root's to spend, whichever run calls them.
#[tokio::test]
async fn what_a_tree_may_call_is_spent_by_every_run_of_it() {
    let (home, mut worker) = family(vec![]).await;
    let (_, _, mut root) = attached(&home, &mut worker, PARENT, "api#go").await;
    let (_, _, mut below) = child(&mut root, "ck_1", "r:local.child:1.0.0").await;
    for n in 0..256 {
        home.servers.then(Served::Returns("1", vec![]));
        let by = if n % 2 == 0 { &mut root } else { &mut below };
        by.call(Callback::ToolCall, &uses("add")).await.ok();
    }
    for by in [&mut root, &mut below] {
        let more = by.call(Callback::ToolCall, &uses("add")).await;
        assert_eq!(guest(more), "resource_limit");
    }
    assert_eq!(home.servers.asked().len(), 256);
}

/// The run ends while its tool is at work: it is handed nothing, and what
/// the tool did is not known.
#[tokio::test]
async fn a_run_that_ended_is_not_handed_its_tool_s_answer() {
    let (home, mut worker) = caller().await;
    let (run, _, mut runner) = attached(&home, &mut worker, CALLER, "api#go").await;
    home.servers.then(Served::Stalls);
    let asked = uses("add");
    let mut call = Box::pin(runner.call(Callback::ToolCall, &asked));
    while home.servers.asked().is_empty() {
        let waits = tokio::time::timeout(std::time::Duration::from_millis(1), &mut call);
        assert!(waits.await.is_err());
    }
    home.stop(run).await;
    drop(call);
    let view = home.run(run).await.unwrap();
    assert_eq!(view.state, RunState::Ended(RunEnd::Stopped));
    assert_eq!(view.uncertain_posts.len(), 1);
    assert_eq!(view.uncertain_posts[0].op, "tool_call");
}
