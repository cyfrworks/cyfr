// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The files a run reaches, and those it does not.

use prima::{Reason, Refusal, ScopeId, ScopeSet, SharedThreadId, b64};

use super::children::guest;
use super::*;
use crate::support::Served;

const KEEPER: &str = "r:local.keeper";

/// A home whose first person holds a reagent that may do what `actions` say
/// under `data/notes/` and to one file beside it.
async fn keeper(lines: Vec<LineAnswer>, actions: &[&str]) -> (Home, Worker) {
    let (home, worker) = home(lines, FakeCustody::default()).await;
    let storage = json!({ "paths": ["data/notes/", "data/one.txt"], "actions": actions });
    let limits = json!({ "max_request_size": 64, "max_response_size": 128 });
    let declares = json!({ "caps": { "limits": limits, "storage": storage } });
    home.holds_reagent("keeper", declares).await;
    (home, worker)
}

const ALL: [&str; 6] = ["read", "write", "append", "list", "delete", "exists"];

fn act(ask_no: u64, action: &str, path: &str) -> String {
    json!({ "action": action, "ask_no": ask_no, "path": path }).to_string()
}

fn brings(ask_no: u64, action: &str, path: &str, contents: &[u8]) -> String {
    let content = b64::encode(contents);
    json!({ "action": action, "ask_no": ask_no, "content": content, "path": path }).to_string()
}

fn json_of(json: serde_json::Value) -> prima::json::Value {
    value(&json.to_string())
}

#[tokio::test]
async fn each_act_does_what_it_says_to_its_person_s_files() {
    let (home, mut worker) = keeper(vec![LineAnswer::Allow; 20], &ALL).await;
    let run = each_act(&home, &mut worker).await;
    // What it wrote, it wrote from all it had read.
    let (bytes, drew_on) = home.papers.at(home.athanor, "data/notes/old/b.md").unwrap();
    assert_eq!(bytes, b"");
    assert_eq!(drew_on, home.run(run).await.unwrap().read_scopes);

    // The home's own files answer as a test's do.
    let (home, mut worker) = keeper(vec![LineAnswer::Allow; 20], &ALL).await;
    each_act(&home.on_its_own_files(), &mut worker).await;
}

/// A run that does every act there is, and is told what each came to.
async fn each_act(home: &Home, worker: &mut Worker) -> prima::RunId {
    let (run, _, mut runner) = attached(home, worker, KEEPER, "api#go").await;
    let mut answers = async |args: String, expected: serde_json::Value| {
        let answer = runner.call(Callback::Storage, &args).await;
        assert_eq!(answer.ok(), json_of(expected), "{args}");
    };
    let path = "data/notes/a.md";
    let written = json!({ "path": path, "size": 5, "written": true });
    answers(brings(1, "write", path, b"hello"), written).await;
    let appended = json!({ "appended": true, "path": path, "size": 1 });
    answers(brings(2, "append", path, b"!"), appended).await;
    let read =
        json!({ "content": b64::encode(b"hello!"), "encoding": "base64", "path": path, "size": 6 });
    answers(act(3, "read", path), read).await;
    answers(
        brings(4, "write", "data/notes/old/b.md", b""),
        json!({ "path": "data/notes/old/b.md", "size": 0, "written": true }),
    )
    .await;
    let listed = json!({ "files": ["a.md", "old/"], "path": "data/notes/" });
    answers(act(5, "list", "data/notes/"), listed).await;
    // A folder is listed with or without its slash.
    let listed = json!({ "files": ["b.md"], "path": "data/notes/old" });
    answers(act(6, "list", "data/notes/old"), listed).await;
    answers(
        act(7, "exists", path),
        json!({ "exists": true, "path": path }),
    )
    .await;
    answers(
        act(8, "delete", path),
        json!({ "deleted": true, "path": path }),
    )
    .await;
    answers(
        act(9, "delete", path),
        json!({ "deleted": false, "path": path }),
    )
    .await;
    answers(
        act(10, "exists", path),
        json!({ "exists": false, "path": path }),
    )
    .await;
    let gone = runner.call(Callback::Storage, &act(11, "read", path)).await;
    assert_eq!(guest(gone), "not_found");
    assert_eq!(home.run(run).await.unwrap().uncertain_posts, []);
    run
}

#[tokio::test]
async fn nothing_outside_what_the_manifest_names_is_reached_or_asked_about() {
    let (home, mut worker) = keeper(vec![], &["read", "write", "list"]).await;
    let (run, _, mut runner) = attached(&home, &mut worker, KEEPER, "api#go").await;
    let outside = [
        // Another's folder, one that only begins alike, and a way out.
        act(1, "read", "data/private.md"),
        act(1, "read", "data/notesx/a.md"),
        act(1, "read", "data/notes/../private.md"),
        act(1, "read", "data/notes//a.md"),
        act(1, "read", "data/notes/"),
        act(1, "read", "/data/notes/a.md"),
        act(1, "read", "entries/local/r/http/reagent.wasm"),
        act(1, "read", "data/one.txt.bak"),
        act(1, "read", ""),
        act(1, "list", "data/"),
        act(1, "list", ""),
        brings(1, "write", "data/private.md", b"x"),
        // Acts it does not name, of paths it does.
        act(1, "delete", "data/one.txt"),
        act(1, "exists", "data/one.txt"),
        brings(1, "append", "data/one.txt", b"x"),
    ];
    let count = outside.len();
    for args in outside {
        let refused = runner.call(Callback::Storage, &args).await;
        assert_eq!(guest(refused), "storage_denied", "{args}");
    }
    // No line was asked: none is scripted, and one would have been refused so.
    assert!(home.papers.asked().is_empty());
    let told = home.events(run).await;
    assert_eq!(told, vec![value(r#"{"denied":"storage_denied"}"#); count]);
    let unread = runner.call(
        Callback::Storage,
        r#"{"action":"write","ask_no":1,"path":"data/one.txt"}"#,
    );
    assert_eq!(unread.await.refused().0, "malformed");
}

#[tokio::test]
async fn a_file_is_no_larger_than_its_reagent_s_limits() {
    let (home, mut worker) = keeper(vec![LineAnswer::Allow; 6], &ALL).await;
    let (_, _, mut runner) = attached(&home, &mut worker, KEEPER, "api#go").await;
    let mut call = async |args: String| runner.call(Callback::Storage, &args).await;
    call(brings(1, "write", "data/one.txt", &[7; 64]))
        .await
        .ok();
    assert_eq!(
        guest(call(brings(2, "write", "data/one.txt", &[7; 65])).await),
        "request_too_large"
    );
    call(brings(2, "append", "data/one.txt", &[7; 64]))
        .await
        .ok();
    call(act(3, "read", "data/one.txt")).await.ok();
    call(brings(4, "append", "data/one.txt", b"x")).await.ok();
    // A byte more than it may be answered: it is said how large it is.
    let (_, told) = call(act(5, "read", "data/one.txt")).await.refused();
    assert!(
        told.contains("response_too_large") && told.contains("129"),
        "{told}"
    );
}

#[tokio::test]
async fn an_act_is_done_once_however_often_it_is_asked_at_once() {
    let lines = vec![
        LineAnswer::Ask(card()),
        LineAnswer::Allow,
        LineAnswer::Allow,
    ];
    let (home, mut worker) = keeper(lines, &ALL).await;
    let (run, started, mut runner) = attached(&home, &mut worker, KEEPER, "api#go").await;
    let append = brings(1, "append", "data/one.txt", b"once.");
    let asked = runner.call(Callback::Storage, &append).await;
    assert_eq!(
        asked.refused(),
        ("asked".to_owned(), r#"{"ask_no":1}"#.to_owned())
    );
    assert_eq!(home.run(run).await.unwrap().state, RunState::Parked(card()));
    assert!(home.papers.asked().is_empty());
    home.settle(card(), true).await;
    // Another act, and the same with other contents, are not this number's.
    for other in [
        act(1, "read", "data/one.txt"),
        brings(1, "append", "data/one.txt", b"twice"),
    ] {
        let refused = runner.call(Callback::Storage, &other).await;
        assert_eq!(refused.refused().0, "call_mismatch");
    }
    let mut beside = Runner::of(&home.opus, &started, "run_one");
    let (one, other) = tokio::join!(
        runner.call(Callback::Storage, &append),
        beside.call(Callback::Storage, &append)
    );
    let (done, refused) = if matches!(one, Reply::Ok(_)) {
        (one, other)
    } else {
        (other, one)
    };
    done.ok();
    assert_eq!(refused.refused().0, "spent");
    let (bytes, _) = home.papers.at(home.athanor, "data/one.txt").unwrap();
    assert_eq!(bytes, b"once.");
}

/// Allowed, and the run ends before the file is written: nothing is.
#[tokio::test]
async fn nothing_is_written_for_a_run_that_ended_meanwhile() {
    let (mut home, mut worker) = keeper(vec![LineAnswer::Allow; 2], &ALL).await;
    let papers = home.papers.clone().holding();
    home.opus = std::sync::Arc::new(papers.of(&home.opus));
    let (run, _, mut runner) = attached(&home, &mut worker, KEEPER, "api#go").await;
    let write = brings(1, "write", "data/one.txt", b"too late");
    let ends = async {
        while papers.asked().is_empty() {
            tokio::task::yield_now().await;
        }
        home.stop(run).await;
        papers.release();
    };
    let (answered, ()) = tokio::join!(runner.call(Callback::Storage, &write), ends);
    assert_eq!(answered.refused().0, "ended");
    assert_eq!(papers.at(home.athanor, "data/one.txt"), None);
    // Nothing of it is in doubt.
    assert_eq!(home.run(run).await.unwrap().uncertain_posts, []);
}

/// An append that may be there is never told as one that is not: its guest
/// is answered nothing, and the run keeps that nobody knows.
#[tokio::test]
async fn an_act_nobody_can_vouch_for_is_answered_nothing_and_kept() {
    let (home, mut worker) = keeper(vec![LineAnswer::Allow; 6], &ALL).await;
    let (run, _, mut runner) = attached(&home, &mut worker, KEEPER, "api#go").await;
    let refuses = |class, reason| {
        home.papers
            .refuses(Refusal::new(class, Reason::new(reason), "As told."));
    };
    refuses(Class::Uncertain, "commit_lost");
    let append = brings(1, "append", "data/one.txt", b"x");
    let mut fields = runner.fields();
    fields.nonce = "n_append".to_owned();
    let answered = runner
        .call_as(Callback::Storage, &append, fields, |_| {})
        .await;
    assert_eq!(answered, Reply::Nothing);
    let post = opus::UncertainPost {
        op: "storage".to_owned(),
        key: "n_append".to_owned(),
    };
    assert_eq!(home.run(run).await.unwrap().uncertain_posts, [post]);
    // What was surely not done is told as that.
    for (ask_no, class, reason, kind) in [
        (2, Class::Conflict, "changed", "storage_conflict"),
        (
            3,
            Class::Forbidden,
            "storage_quota_reached",
            "storage_quota_exceeded",
        ),
    ] {
        refuses(class, reason);
        let append = brings(ask_no, "append", "data/one.txt", b"x");
        assert_eq!(guest(runner.call(Callback::Storage, &append).await), kind);
    }
    refuses(Class::Unavailable, "store_unavailable");
    let append = brings(4, "append", "data/one.txt", b"x");
    assert_eq!(
        runner.call(Callback::Storage, &append).await.refused().0,
        "unavailable"
    );
    assert_eq!(home.run(run).await.unwrap().uncertain_posts.len(), 1);
}

/// Whoever wrote a file had read something: whoever reads it has too, before
/// its bytes are handed over.
#[tokio::test]
async fn a_file_s_reader_has_read_what_its_writer_had() {
    let (home, mut worker) = keeper(vec![LineAnswer::Allow; 3], &ALL).await;
    let (run, _, mut runner) = attached(&home, &mut worker, KEEPER, "api#go").await;
    let studio = ScopeId::Shared(SharedThreadId::mint(1, [1; 10]));
    let own = ScopeId::Athanor(home.athanor);
    let scopes = async || home.run(run).await.unwrap().read_scopes;
    home.papers.has(
        home.athanor,
        "data/one.txt",
        b"from the studio",
        ScopeSet::from_iter([studio]),
    );
    assert_eq!(scopes().await, ScopeSet::from_iter([own]));
    runner
        .call(Callback::Storage, &act(1, "exists", "data/one.txt"))
        .await
        .ok();
    assert_eq!(scopes().await, ScopeSet::from_iter([own]));
    runner
        .call(Callback::Storage, &act(2, "read", "data/one.txt"))
        .await
        .ok();
    assert_eq!(scopes().await, ScopeSet::from_iter([own, studio]));
    // And so has whoever reads what it writes from there.
    runner
        .call(
            Callback::Storage,
            &brings(3, "write", "data/notes/of.md", b"it says"),
        )
        .await
        .ok();
    let (_, drew_on) = home.papers.at(home.athanor, "data/notes/of.md").unwrap();
    assert_eq!(drew_on, ScopeSet::from_iter([own, studio]));
}

/// A run that ended writes nothing into the home's own files, whoever still
/// asks for it.
#[tokio::test]
async fn the_home_s_own_files_are_reached_by_no_run_that_ended() {
    let (home, mut worker) = keeper(vec![LineAnswer::Allow; 4], &ALL).await;
    let home = home.on_its_own_files();
    let (run, _, mut runner) = attached(&home, &mut worker, KEEPER, "api#go").await;
    let path = "data/notes/a.md";
    let kept = brings(1, "write", path, b"kept");
    runner.call(Callback::Storage, &kept).await.ok();
    home.stop(run).await;
    for ends in [brings(2, "write", path, b"late"), act(2, "delete", path)] {
        let refused = runner.call(Callback::Storage, &ends).await;
        assert_eq!(refused.refused().0, "ended");
    }
    let (_, _, mut next) = attached(&home, &mut worker, KEEPER, "api#go").await;
    let read = next.call(Callback::Storage, &act(1, "read", path)).await;
    let read = read.ok();
    let content = read.get("content").and_then(|it| it.as_text());
    assert_eq!(content, Some(b64::encode(b"kept").as_str()));
}

/// What is told of a file in the home's own tree is read of it: that it is
/// there, what it is called and how large it is, as much as what it says.
#[tokio::test]
async fn whoever_is_told_of_a_file_of_the_home_s_own_has_read_what_it_drew_on() {
    let (home, mut worker) = keeper(vec![LineAnswer::Allow; 15], &ALL).await;
    let own = ScopeId::Athanor(home.athanor);
    let studio = ScopeId::Shared(SharedThreadId::mint(1, [1; 10]));
    let (run, started, mut writer) = attached(&home, &mut worker, KEEPER, "api#go").await;
    home.servers.then(Served::Returns("{}", vec![studio]));
    let uses = json!({ "arguments": {}, "server": "notes", "tool": "add" });
    let uses = json!({ "action": "call", "args": uses, "name": "toolserver" }).to_string();
    writer.call(Callback::ToolCall, &uses).await.ok();
    let home = home.on_its_own_files();
    let mut writer = Runner::of(&home.opus, &started, "run_one");
    let its = home.run(run).await.unwrap().read_scopes;
    assert_eq!(its, ScopeSet::from_iter([own, studio]));
    for (ask_no, path, contents) in [
        (1, "data/notes/of.md", &b"it says"[..]),
        (2, "data/one.txt", &[0; 64]),
        (3, "data/one.txt", &[1; 64]),
        (4, "data/one.txt", &[2; 64]),
    ] {
        let adds = brings(ask_no, "append", path, contents);
        writer.call(Callback::Storage, &adds).await.ok();
    }
    for (action, path) in [
        ("list", "data/notes/"),
        ("exists", "data/notes/of.md"),
        ("exists", "data/notes/"),
        ("read", "data/one.txt"),
        ("delete", "data/notes/of.md"),
    ] {
        let (run, _, mut reader) = attached(&home, &mut worker, KEEPER, "api#go").await;
        let read = async || home.run(run).await.unwrap().read_scopes;
        let none = act(1, "exists", "data/notes/none.md");
        reader.call(Callback::Storage, &none).await.ok();
        assert_eq!(read().await, ScopeSet::from_iter([own]));
        let answer = reader.call(Callback::Storage, &act(2, action, path)).await;
        if action == "read" {
            assert_eq!(guest(answer), "response_too_large");
        } else {
            answer.ok();
        }
        let expected = ScopeSet::from_iter([own, studio]);
        assert_eq!(read().await, expected, "{action} {path}");
    }
}
