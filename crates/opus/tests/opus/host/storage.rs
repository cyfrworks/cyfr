// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The files a run reaches, and those it does not.

use std::collections::VecDeque;
use std::path::Path;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use arca::testkit::{by_hand, read_by_hand};
use arca::{Quota, StorageCeiling};
use compendium::Acted;
use compendium::ops::{EntryActivate, EntryDeactivate, EntryRemove};
use opus::Origin;
use opus::ops::{FileDelete, FileHandlers, FileWrite};
use opus::testkit::starts;
use prima::digest::Digest;
use prima::limits::CapacityCeiling;
use prima::task::BoxFuture;
use prima::{AthanorId, Reason, Refusal, RunId, ScopeId, ScopeSet, SharedThreadId, b64};
use sanctum::ops::{SystemHandlers, SystemSettle};
use sanctum::testing::card_state;
use sanctum::{Caller, RawCall};
use serde_json::value::to_raw_value;
use tokio::sync::oneshot;

use super::children::guest;
use super::questions::left;
use super::*;
use crate::support::{Folder, raised, shipped};

const KEEPER: &str = "r:local.keeper";

/// A home whose first person holds a reagent that may do what `actions` say
/// under `data/notes/` and to one file beside it.
async fn keeper(lines: Vec<LineAnswer>, actions: &[&str]) -> (Home, Worker) {
    let (home, worker) = home(lines, FakeCustody::default()).await;
    holds_keeper(&home, actions).await;
    (home, worker)
}

async fn holds_keeper(home: &Home, actions: &[&str]) {
    let storage = json!({ "paths": ["data/notes/", "data/one.txt"], "actions": actions });
    let limits = json!({ "max_request_size": 64, "max_response_size": 128 });
    let declares = json!({ "caps": { "limits": limits, "storage": storage } });
    home.holds_reagent("keeper", declares).await;
}

const ALL: [&str; 6] = ["read", "write", "append", "list", "delete", "exists"];

fn act(ask_no: u64, action: &str, path: &str) -> String {
    json!({ "action": action, "ask_no": ask_no, "path": path }).to_string()
}

fn brings(ask_no: u64, action: &str, path: &str, contents: &[u8]) -> String {
    let content = b64::encode(contents);
    json!({ "action": action, "ask_no": ask_no, "content": content, "path": path }).to_string()
}

/// Writes `contents` over the file at `path` where that still holds `was`.
fn replaces(ask_no: u64, path: &str, was: &[u8], contents: &[u8]) -> String {
    let (content, was) = (b64::encode(contents), Digest::of(was).to_string());
    let args = json!({ "action": "replace", "ask_no": ask_no, "content": content, "path": path,
        "was": was });
    args.to_string()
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
    // Over what it was, and over nothing else.
    let path = "data/notes/old/b.md";
    let empty = json!({ "content": "", "encoding": "base64", "path": path, "size": 0 });
    answers(act(17, "read", path), empty).await;
    let left = json!({ "path": path, "written": false });
    answers(replaces(11, path, b"another", b"new"), left.clone()).await;
    let written = json!({ "path": path, "size": 3, "written": true });
    answers(replaces(12, path, b"", b"new"), written).await;
    answers(replaces(13, path, b"", b"newer"), left).await;
    let written = json!({ "path": path, "size": 0, "written": true });
    answers(replaces(14, path, b"new", b""), written).await;
    let path = "data/notes/a.md";
    let gone = json!({ "path": path, "written": false });
    answers(replaces(15, path, b"hello!", b"new"), gone).await;
    let gone = runner.call(Callback::Storage, &act(16, "read", path)).await;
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
    let (home, mut worker) = keeper(vec![LineAnswer::Allow; 8], &ALL).await;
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
    let (home, mut worker) = keeper(vec![LineAnswer::Allow; 8], &ALL).await;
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

/// An outage that comes once what its person allowed is used up is no refusal:
/// they are asked again before the same is done. One that comes before is.
#[tokio::test]
async fn an_outage_after_a_yes_was_used_up_has_failed() {
    let (home, mut worker) = keeper(vec![LineAnswer::Allow; 8], &ALL).await;
    let (run, _, mut runner) = attached(&home, &mut worker, KEEPER, "api#go").await;
    let outage = || {
        let why = Reason::new("store_unavailable");
        let why = Refusal::new(Class::Unavailable, why, "Not just now.");
        home.papers.refuses(why);
    };
    let write = brings(1, "write", "data/one.txt", b"x");
    outage();
    let busy = runner.call(Callback::Storage, &write).await.refused();
    assert_eq!(busy, ("unavailable".to_owned(), "{}".to_owned()));
    runner.call(Callback::Storage, &write).await.ok();
    for (ask_no, action) in [(2, "read"), (3, "exists")] {
        outage();
        let asked = act(ask_no, action, "data/one.txt");
        let failed = runner.call(Callback::Storage, &asked).await.refused();
        let why = r#"{"message":"Not just now."}"#.to_owned();
        assert_eq!(failed, ("failed".to_owned(), why), "{action}");
    }
    assert_eq!(home.run(run).await.unwrap().uncertain_posts, []);
}

/// Does `spoils` to each file below `folder`, and says how many.
fn each(folder: &Path, spoils: fn(&Path)) -> usize {
    let items = std::fs::read_dir(folder).unwrap().map(Result::unwrap);
    let spoilt = items.map(|item| {
        if item.file_type().unwrap().is_dir() {
            return each(&item.path(), spoils);
        }
        spoils(&item.path());
        1
    });
    spoilt.sum()
}

const GONE: fn(&Path) = |file| std::fs::remove_file(file).unwrap();
/// It is there, and no read of it comes to anything.
const UNREADABLE: fn(&Path) = |file| {
    GONE(file);
    std::fs::create_dir(file).unwrap();
};

/// What takes the place of a file whose bytes do not come is asked about, and says
/// that they did not. Its person's yes has it written.
#[tokio::test]
async fn a_file_that_cannot_be_read_is_written_over_by_whoever_is_allowed() {
    for spoils in [GONE, UNREADABLE] {
        let folder = Folder::new();
        let path = "data/one.txt";
        let (home, mut worker, browser) = live_keeper(&folder).await;
        let (run, mut runner) = begins(&home, &mut worker, &browser).await;
        puts(&home, &browser, path, "one").await;
        assert!(each(&folder.join("blobs"), spoils) > 0);
        let over = brings(1, "write", path, b"two");
        let card = asks(&home, run, &mut runner, &over).await;
        let says = "The file that is there now couldn't be read, so it isn't shown. \
                    There is no line break at its end.";
        let shown = json!({ "beside": says, "parts": [part("new", "two")] });
        assert_eq!(leaves(&home, &browser, card).await, shown);
        allows(&home, &browser, card, "allow_once").await;
        runner.call(Callback::Storage, &over).await.ok();
    }
}

/// A file whose bytes are gone from the disk, or cannot be read from it, is no
/// store that is busy: what reads it, an append behind it too, was begun and
/// failed, and is not told as one to make again. What reads no bytes goes on.
#[tokio::test]
async fn what_reads_bytes_that_do_not_come_has_failed_and_was_not_refused() {
    for (spoils, told) in [
        (
            GONE,
            "What was stored couldn't be read. Tell an administrator of this CYFR.",
        ),
        (
            UNREADABLE,
            "This CYFR couldn't read that right now. Try again in a moment.",
        ),
    ] {
        let folder = Folder::new();
        let path = "data/one.txt";
        let (home, mut worker, browser) = live_keeper(&folder).await;
        let (run, mut runner) = begins(&home, &mut worker, &browser).await;
        for (ask_no, action) in [(1, "write"), (2, "read")] {
            let first = match action {
                "write" => brings(ask_no, action, path, b"one"),
                _ => act(ask_no, action, path),
            };
            let card = asks(&home, run, &mut runner, &first).await;
            allows(&home, &browser, card, "allow_always").await;
            runner.call(Callback::Storage, &first).await.ok();
        }
        assert!(each(&folder.join("blobs"), spoils) > 0);
        for reads in [act(3, "read", path), brings(4, "append", path, b"!")] {
            let (error, fields) = runner.call(Callback::Storage, &reads).await.refused();
            let message = json!({ "message": told }).to_string();
            assert_eq!((error.as_str(), fields), ("failed", message), "{reads}");
        }
        // An append that was not made is in no doubt.
        assert_eq!(home.run(run).await.unwrap().uncertain_posts, []);
        let whole = brings(5, "write", path, b"two");
        runner.call(Callback::Storage, &whole).await.ok();
        let read = runner
            .call(Callback::Storage, &act(6, "read", path))
            .await
            .ok();
        assert_eq!(read.get("content").unwrap().as_text(), Some("dHdv"));
    }
}

/// What was read is handed over once it is written down where it came from.
/// Where that cannot be, its person's yes is used up all the same: it has
/// failed, and nothing of it is told.
#[tokio::test]
async fn a_read_whose_sources_cannot_be_written_down_has_failed() {
    let folder = Folder::new();
    let mut worker = Worker::serve();
    let (hosts, custody) = (Hosts::default(), FakeCustody::default());
    let (home, browser) = Home::within(&folder, &worker.runtime, hosts, custody).await;
    holds_keeper(&home, &ALL).await;
    let (path, studio) = ("data/one.txt", SharedThreadId::mint(1, [1; 10]));
    let drew_on = ScopeSet::from_iter([ScopeId::Shared(studio)]);
    home.papers.has(home.athanor, path, b"theirs", drew_on);
    let (run, mut runner) = begins(&home, &mut worker, &browser).await;
    by_hand(
        &folder,
        "CREATE TRIGGER outage BEFORE UPDATE OF read_scopes ON opus_runs
         BEGIN INSERT INTO nowhere VALUES (1); END",
    );
    let read = act(1, "read", path);
    let card = asks(&home, run, &mut runner, &read).await;
    allows(&home, &browser, card, "allow_once").await;
    let failed = runner.call(Callback::Storage, &read).await.refused();
    let told = json!({ "message": prima::FAULT }).to_string();
    assert_eq!(failed, ("failed".to_owned(), told));
    // They are asked anew before it is read again.
    by_hand(&folder, "DROP TRIGGER outage");
    let again = runner.call(Callback::Storage, &read).await.refused();
    assert_eq!(again.0, "spent");
    asks(&home, run, &mut runner, &act(2, "read", path)).await;
}

/// Whoever wrote a file had read something: whoever reads it has too, before
/// its bytes are handed over.
#[tokio::test]
async fn a_file_s_reader_has_read_what_its_writer_had() {
    let (home, mut worker) = keeper(vec![LineAnswer::Allow; 4], &ALL).await;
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
    let (home, mut worker) = keeper(vec![LineAnswer::Allow; 24], &ALL).await;
    let own = ScopeId::Athanor(home.athanor);
    let studio = ScopeId::Shared(SharedThreadId::mint(1, [1; 10]));
    let (run, started, mut writer) = attached(&home, &mut worker, KEEPER, "api#go").await;
    let from = "data/notes/from.md";
    home.papers
        .has(home.athanor, from, b"it", ScopeSet::from_iter([studio]));
    let read = act(9, "read", from);
    writer.call(Callback::Storage, &read).await.ok();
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

    // That something is in the way of what a run writes is told of it too.
    let there = brings(5, "write", "data/notes/there.md", b"it says");
    writer.call(Callback::Storage, &there).await.ok();
    let (run, _, mut next) = attached(&home, &mut worker, KEEPER, "api#go").await;
    let below = brings(1, "write", "data/notes/there.md/below.md", b"x");
    let refused = next.call(Callback::Storage, &below).await;
    assert_eq!(guest(refused), "storage_conflict");
    let read = home.run(run).await.unwrap().read_scopes;
    assert_eq!(read, ScopeSet::from_iter([own, studio]));

    // And how large what it adds to is, by there being no room behind it.
    // What it writes over is charged for by itself.
    let room = Room::of(&home).await;
    let home = home.held_to(room.clone());
    room.is(20);
    for (act, bytes, read) in [
        ("write", &[7; 21][..], &[own][..]),
        ("append", b"x", &[own, studio]),
    ] {
        let (run, _, mut next) = attached(&home, &mut worker, KEEPER, "api#go").await;
        let adds = brings(1, act, "data/one.txt", bytes);
        let full = next.call(Callback::Storage, &adds).await;
        assert_eq!(guest(full), "storage_quota_exceeded", "{act}");
        let has = home.run(run).await.unwrap().read_scopes;
        assert_eq!(has, read.iter().copied().collect(), "{act}");
    }
}

/// What a run puts behind a file keeps the bytes there are, and those are from
/// all that they are from as it is written: also from what somebody had read who
/// wrote the very same while room was found.
#[tokio::test]
async fn what_a_run_puts_behind_a_file_keeps_what_that_is_from_as_it_is_written() {
    let (home, mut worker) = keeper(vec![LineAnswer::Allow; 3], &ALL).await;
    let home = home.on_its_own_files();
    let (path, me) = ("data/one.txt", sanctum::testing::people().seated[0]);
    let opus = home.opus.clone();
    let studio = ScopeId::Shared(SharedThreadId::mint(1, [1; 10]));
    let puts = async |text: &str, from: &[ScopeId]| {
        let from = from.iter().copied().collect();
        opus::testkit::writes_from(&opus, me, path, text.as_bytes(), from).await;
    };
    puts("1234", &[]).await;
    let room = Room::of(&home).await;
    room.is(1 << 20);
    let asked = [(); 2].map(|()| {
        let ((came, comes), (go, goes)) = (oneshot::channel(), oneshot::channel());
        room.slow.lock().unwrap().push_back((came, goes));
        (comes, go)
    });
    let held = home.held_to(room.clone());
    let (_, _, mut runner) = attached(&held, &mut worker, KEEPER, "api#go").await;
    let [(looks, looked), (writes, written)] = asked;
    let meanwhile = async {
        // It is longer by then, so there is room to be found once more.
        looks.await.unwrap();
        puts("123456789", &[]).await;
        looked.send(()).unwrap();
        writes.await.unwrap();
        puts("123456789", &[studio]).await;
        written.send(()).unwrap();
    };
    let adds = brings(1, "append", path, b"!");
    let (told, ()) = tokio::join!(runner.call(Callback::Storage, &adds), meanwhile);
    told.ok();

    let (run, _, mut reader) = attached(&held, &mut worker, KEEPER, "api#go").await;
    let read = reader
        .call(Callback::Storage, &act(1, "read", path))
        .await
        .ok();
    let expected = json!({ "content": b64::encode(b"123456789!"), "encoding": "base64", "path": path, "size": 10 });
    assert_eq!(read, json_of(expected));
    let read = held.run(run).await.unwrap().read_scopes;
    assert!(read.contains(&studio), "{read:?}");
}

/// A home in `folder` that decides by its own rows, and whose person holds
/// the same reagent, which reaches the files the home keeps.
async fn live_keeper(folder: &Path) -> (Home, Worker, Caller) {
    let worker = Worker::serve();
    let (hosts, custody) = (Hosts::default(), FakeCustody::default());
    let (home, browser) = Home::within(folder, &worker.runtime, hosts, custody).await;
    let is_new = read_by_hand(folder, "SELECT 1 FROM opus_runs").is_empty();
    if is_new {
        holds_keeper(&home, &ALL).await;
    }
    (home.on_its_own_files(), worker, browser)
}

/// A run of it that its person began, attached.
async fn begins(home: &Home, worker: &mut Worker, browser: &Caller) -> (RunId, Runner) {
    let run = home.start_as(browser, None, KEEPER, "api#go", json!({}));
    let run = run.await.unwrap();
    (run, attaches(home, worker).await)
}

/// The runner of the run that was just begun.
async fn attaches(home: &Home, worker: &mut Worker) -> Runner {
    let started = worker.started.recv().await.unwrap();
    let mut runner = Runner::of(&home.opus, &started, "run_one");
    assert_eq!(runner.attach(&started).await, Reply::Ok(value("{}")));
    runner
}

/// `browser` answers a card that waits, or is told why not.
async fn says(home: &Home, browser: &Caller, card: CardId, verdict: &str) -> Result<(), String> {
    let args = json!({ "card": card, "revision": 0, "verdict": verdict });
    let sanctum = home.sanctum.clone();
    let settled = home.sanctum.gate().answer::<SystemSettle>(
        browser,
        RawCall::new(to_raw_value(&args).unwrap().into()),
        |call| Box::pin(async move { SystemHandlers::settle(&*sanctum, call).await }),
        sanctum::unrepeatable,
    );
    let refused = settled.await.map(drop);
    refused.map_err(|why| why.refusal().reason.as_str().to_owned())
}

/// The card that `run` waits at once `args` were asked for.
async fn asks(home: &Home, run: RunId, runner: &mut Runner, args: &str) -> CardId {
    let asked = runner.call(Callback::Storage, args).await;
    assert_eq!(asked.refused().0, "asked", "{args}");
    match home.run(run).await.unwrap().state {
        RunState::Parked(card) => card,
        state => panic!("{state:?}: nobody was asked"),
    }
}

/// It says yes to `card`, and Opus hears of it.
async fn allows(home: &Home, browser: &Caller, card: CardId, verdict: &str) {
    says(home, browser, card, verdict).await.unwrap();
    home.settle(card, true).await;
}

/// What a reagent deletes is gone, so its person is asked each time, also
/// where they allowed it everything else there. An answer that lets it
/// delete for good, however one came to stand, lets nothing on.
#[tokio::test]
async fn a_delete_is_asked_about_each_time_whatever_stands() {
    let folder = Folder::new();
    let path = "data/notes/a.md";
    let (home, mut worker, browser) = live_keeper(&folder).await;
    let (run, mut runner) = begins(&home, &mut worker, &browser).await;
    let card = asks(&home, run, &mut runner, &brings(1, "write", path, b"one")).await;
    allows(&home, &browser, card, "allow_always").await;
    for write in [
        brings(1, "write", path, b"one"),
        brings(2, "append", path, b"!"),
    ] {
        runner.call(Callback::Storage, &write).await.ok();
    }
    let card = asks(&home, run, &mut runner, &act(3, "delete", path)).await;
    let for_good = says(&home, &browser, card, "allow_always").await;
    assert_eq!(for_good, Err("asked_each_time".to_owned()));
    allows(&home, &browser, card, "allow_once").await;
    let deleted = json!({ "deleted": true, "path": path });
    let done = runner
        .call(Callback::Storage, &act(3, "delete", path))
        .await;
    assert_eq!(done.ok(), json_of(deleted.clone()));
    let again = brings(4, "write", path, b"two");
    runner.call(Callback::Storage, &again).await.ok();
    let card = asks(&home, run, &mut runner, &act(5, "delete", path)).await;
    says(&home, &browser, card, "deny").await.unwrap();
    home.settle(card, false).await;
    let denied = runner
        .call(Callback::Storage, &act(5, "delete", path))
        .await;
    assert_eq!(denied.refused().0, "line_denied");

    home.closes().await;
    by_hand(
        &folder,
        "INSERT INTO sanctum_answers (answer_id, athanor_id, caller, line, kind, named, about)
         SELECT answer_id || 'd', athanor_id, caller, replace(line, ':write:', ':delete:'), kind,
             named, about FROM sanctum_answers",
    );
    let stand = "SELECT line FROM sanctum_answers ORDER BY line";
    let stand = || -> Vec<String> {
        let lines = read_by_hand(&folder, stand).into_iter().flatten();
        lines.map(|(_, line)| line).collect()
    };
    let written = "storage:write:data/notes/";
    assert_eq!(stand(), ["storage:delete:data/notes/", written]);
    let (home, mut worker, browser) = live_keeper(&folder).await;
    let (run, mut runner) = begins(&home, &mut worker, &browser).await;
    let write = brings(1, "write", "data/notes/b.md", b"b");
    runner.call(Callback::Storage, &write).await.ok();
    let card = asks(&home, run, &mut runner, &act(2, "delete", path)).await;
    allows(&home, &browser, card, "allow_once").await;
    let done = runner
        .call(Callback::Storage, &act(2, "delete", path))
        .await;
    assert_eq!(done.ok(), json_of(deleted));
    home.closes().await;
    assert_eq!(stand(), [written]);
}

/// A home whose reagents start one another: `outer` starts `middle`, which starts
/// what reads and writes, and either starts that by itself.
async fn live_family(folder: &Path) -> (Home, Worker, Caller) {
    let (home, worker, browser) = live_keeper(folder).await;
    for (name, starts) in [
        ("middle", vec![KEPT]),
        ("outer", vec!["r:local.middle:1.0.0", KEPT]),
    ] {
        let storage = json!({ "paths": ["data/notes/"], "actions": ["read", "write"] });
        let held = json!({
            "caps": { "storage": storage },
            "dependencies": { "static": starts },
        });
        home.holds_reagent(name, held).await;
    }
    (home, worker, browser)
}

/// A run of the first of `named`, each of which starts the next: the runner of the
/// last, and its run. The others have to be held, or they end.
async fn through(
    home: &Home,
    worker: &mut Worker,
    browser: &Caller,
    named: &[&str],
) -> (Vec<Runner>, RunId, Runner) {
    let began = home.start_as(browser, None, named[0], "api#go", json!({}));
    let mut run = began.await.unwrap();
    let mut asks = attaches(home, worker).await;
    let mut above = Vec::new();
    for named in &named[1..] {
        let (id, _, next) = super::children::child(&mut asks, "ck_1", named).await;
        above.push(std::mem::replace(&mut asks, next));
        run = id;
    }
    (above, run, asks)
}

const KEPT: &str = "r:local.keeper:1.0.0";
const MIDDLE: &str = "r:local.middle:1.0.0";
const OUTER: &str = "r:local.outer:1.0.0";

/// What its person always allows a reagent holds for no other that starts it: each is
/// asked about with all that it was started by, its card names them, and what is always
/// allowed then is allowed to just these.
#[tokio::test]
async fn a_reagent_that_starts_another_may_not_what_that_one_may() {
    let folder = Folder::new();
    let path = "data/notes/a.md";
    let (home, mut worker, browser) = live_family(&folder).await;
    let (run, mut itself) = begins(&home, &mut worker, &browser).await;
    let write = brings(1, "write", path, b"one");
    for act in [&write, &act(2, "read", path)] {
        let card = asks(&home, run, &mut itself, act).await;
        allows(&home, &browser, card, "allow_always").await;
        itself.call(Callback::Storage, act).await.ok();
    }

    let read = act(1, "read", path);
    for chain in [&[MIDDLE, KEPT][..], &[OUTER, KEPT], &[OUTER, MIDDLE, KEPT]] {
        let (_held, run, mut last) = through(&home, &mut worker, &browser, chain).await;
        let card = asks(&home, run, &mut last, &read).await;
        let facts = raised(&home.sanctum, &browser, card).await.facts;
        let said = |label: &str| facts.iter().find(|it| it.label == label);
        assert_eq!(said("Asked by").unwrap().value, chain[0]);
        assert_eq!(said("Through").unwrap().value, chain[1..].join(", "));
        // Waiting, it has been told nothing, and goes on by the answer.
        allows(&home, &browser, card, "allow_always").await;
        last.call(Callback::Storage, &read).await.ok();

        let (_held, _, mut again) = through(&home, &mut worker, &browser, chain).await;
        again.call(Callback::Storage, &read).await.ok();
    }
    // None of it is for what they would do themselves, and by itself it is as it was.
    let (_held, run, mut outer) = through(&home, &mut worker, &browser, &[OUTER]).await;
    asks(&home, run, &mut outer, &read).await;
    let (_, mut itself) = begins(&home, &mut worker, &browser).await;
    itself.call(Callback::Storage, &read).await.ok();
}

/// A version that nobody chose is allowed nothing for good, whatever it starts, though
/// that was chosen, and though the one before it may always do the same through it. A
/// run goes by what is so as it asks: once the version is chosen, and once what it was
/// started by is switched off while it goes on.
#[tokio::test]
async fn what_an_unchosen_reagent_starts_is_allowed_nothing_for_good() {
    const NEXT: &str = "r:local.middle:2.0.0";
    let folder = Folder::new();
    let path = "data/notes/a.md";
    let (home, mut worker, browser) = live_family(&folder).await;
    puts(&home, &browser, path, "one").await;
    let starts = json!({ "dependencies": { "static": [KEPT] } });
    home.holds_version("middle", "2.0.0", starts).await;
    let (_held, run, mut last) = through(&home, &mut worker, &browser, &[MIDDLE, KEPT]).await;
    let card = asks(&home, run, &mut last, &act(1, "read", path)).await;
    allows(&home, &browser, card, "allow_always").await;
    for read in [act(1, "read", path), act(2, "read", path)] {
        last.call(Callback::Storage, &read).await.ok();
    }

    let (_next, run, mut next) = through(&home, &mut worker, &browser, &[NEXT, KEPT]).await;
    let card = asks(&home, run, &mut next, &act(1, "read", path)).await;
    let refused = says(&home, &browser, card, "allow_always").await;
    assert_eq!(refused, Err("version_not_chosen".to_owned()));
    allows(&home, &browser, card, "allow_once").await;
    next.call(Callback::Storage, &act(1, "read", path))
        .await
        .ok();

    // As it is chosen it is the tool that was always allowed this.
    let (gate, entries) = (home.sanctum.gate(), home.compendium.entries());
    let call = RawCall::new(to_raw_value(&json!({ "entry": NEXT })).unwrap().into());
    let call = gate.admit::<EntryActivate>(&browser, call).await.unwrap();
    assert!(matches!(entries.activate(call).await, Ok(Acted::Done(_))));
    next.call(Callback::Storage, &act(2, "read", path))
        .await
        .ok();

    // And once it is switched off, what it started asks again.
    let call = json!({ "entry": "r:local.middle" });
    let call = RawCall::new(to_raw_value(&call).unwrap().into());
    let call = gate.admit::<EntryDeactivate>(&browser, call).await.unwrap();
    assert!(matches!(entries.deactivate(call).await, Ok(Acted::Done(_))));
    asks(&home, run, &mut next, &act(3, "read", path)).await;
}

/// What started a run was removed while that goes on, and another maker's version has
/// its name since, and its very manifest. What is always allowed for that one is not for
/// the run of before: it asks for nothing any more.
#[tokio::test]
async fn what_was_started_by_code_that_is_gone_goes_by_no_yes_to_what_has_its_name() {
    let folder = Folder::new();
    let path = "data/notes/a.md";
    let (home, mut worker, browser) = live_family(&folder).await;
    puts(&home, &browser, path, "one").await;
    let chain = [MIDDLE, KEPT];
    let (_held, _, mut old) = through(&home, &mut worker, &browser, &chain).await;
    let (gate, entries) = (home.sanctum.gate(), home.compendium.entries());
    let call = json!({ "entry": "r:local.middle" });
    let call = RawCall::new(to_raw_value(&call).unwrap().into());
    let call = gate.admit::<EntryRemove>(&browser, call).await.unwrap();
    assert!(matches!(entries.remove(call).await, Ok(Acted::Done(_))));
    let storage = json!({ "paths": ["data/notes/"], "actions": ["read", "write"] });
    let declares = json!({
        "caps": { "storage": storage },
        "dependencies": { "static": [KEPT] },
    });
    // Its bytes have a section more.
    let bytes = b"\0asm\x0d\0\x01\0\0\x02\x01x";
    let made = shipped("middle", "1.0.0", declares, bytes);
    let from = compendium::Provenance::Pulled {
        registry: "https://registry.example".to_owned(),
        repository: "local/r/middle".to_owned(),
        digest: Digest::of(b"an image"),
        signature: None,
        signer: None,
    };
    let kept = compendium::testkit::keeps(&home.compendium, home.athanor, made, from);
    kept.await.unwrap();
    let call = RawCall::new(to_raw_value(&json!({ "entry": MIDDLE })).unwrap().into());
    let call = gate.admit::<EntryActivate>(&browser, call).await.unwrap();
    assert!(matches!(entries.activate(call).await, Ok(Acted::Done(_))));

    let (_new, run, mut new) = through(&home, &mut worker, &browser, &chain).await;
    let read = act(1, "read", path);
    let refused = old.call(Callback::Storage, &read).await.refused().0;
    assert_eq!(refused, "unavailable", "nobody is asked either");
    let card = asks(&home, run, &mut new, &read).await;
    allows(&home, &browser, card, "allow_always").await;
    new.call(Callback::Storage, &read).await.ok();
    let refused = old
        .call(Callback::Storage, &act(2, "read", path))
        .await
        .refused()
        .0;
    assert_eq!(refused, "unavailable");
}

/// A yes to a delete is to the file there was. One that was written over, or
/// that went and came back as it was, is asked about anew, and stays until
/// somebody allowed that. The run waits on, under the same number.
#[tokio::test]
async fn a_delete_is_of_the_file_its_person_was_asked_about() {
    let folder = Folder::new();
    let (home, mut worker, browser) = live_keeper(&folder).await;
    let (run, mut runner) = begins(&home, &mut worker, &browser).await;
    let path = "data/notes/a.md";
    let there = || read_by_hand(&folder, "SELECT 1 FROM opus_files").len();
    puts(&home, &browser, path, "one").await;
    let delete = act(1, "delete", path);
    let first = asks(&home, run, &mut runner, &delete).await;
    puts(&home, &browser, path, "another").await;
    // While it waits it is the card it was.
    let waits = runner.call(Callback::Storage, &delete).await;
    assert_eq!(waits.refused().0, "asked");
    allows(&home, &browser, first, "allow_once").await;
    let second = asks(&home, run, &mut runner, &delete).await;
    assert_ne!(second, first);
    removes(&home, &browser, path).await;
    puts(&home, &browser, path, "another").await;
    allows(&home, &browser, second, "allow_once").await;
    let third = asks(&home, run, &mut runner, &delete).await;
    assert!(![first, second].contains(&third));
    assert_eq!(there(), 1);
    allows(&home, &browser, third, "allow_once").await;
    let deleted = json!({ "deleted": true, "path": path });
    let done = runner.call(Callback::Storage, &delete).await;
    assert_eq!(done.ok(), json_of(deleted));
    assert_eq!(there(), 0);
    let spent = runner.call(Callback::Storage, &delete).await;
    assert_eq!(spent.refused().0, "spent");
}

/// So is a yes to a write, and to one where there was no file: what its person
/// wrote meanwhile stays until they allowed that it goes. What is added takes
/// nothing of theirs away, and goes behind whatever is there.
#[tokio::test]
async fn a_write_is_over_the_file_its_person_was_asked_about() {
    let folder = Folder::new();
    let (home, mut worker, browser) = live_keeper(&folder).await;
    let (run, mut runner) = begins(&home, &mut worker, &browser).await;
    let size = || {
        let rows = read_by_hand(&folder, "SELECT size FROM opus_files");
        rows[0][0].1.clone()
    };
    let path = "data/notes/a.md";
    let writes = brings(1, "write", path, b"its");
    let first = asks(&home, run, &mut runner, &writes).await;
    puts(&home, &browser, path, "theirs").await;
    allows(&home, &browser, first, "allow_once").await;
    let second = asks(&home, run, &mut runner, &writes).await;
    puts(&home, &browser, path, "theirs, longer").await;
    allows(&home, &browser, second, "allow_once").await;
    let third = asks(&home, run, &mut runner, &writes).await;
    assert!(first != second && ![first, second].contains(&third));
    assert_eq!(size(), "14");
    allows(&home, &browser, third, "allow_once").await;
    runner.call(Callback::Storage, &writes).await.ok();
    assert_eq!(size(), "3");
    let spent = runner.call(Callback::Storage, &writes).await;
    assert_eq!(spent.refused().0, "spent");

    let adds = brings(2, "append", path, b"!");
    let card = asks(&home, run, &mut runner, &adds).await;
    puts(&home, &browser, path, "theirs").await;
    allows(&home, &browser, card, "allow_once").await;
    runner.call(Callback::Storage, &adds).await.ok();
    assert_eq!(size(), "7");
}

/// What `card` shows its person that a run would leave in a file.
async fn leaves(home: &Home, browser: &Caller, card: CardId) -> serde_json::Value {
    json!(raised(&home.sanctum, browser, card).await.writes)
}

fn part(is: &str, text: &str) -> serde_json::Value {
    json!({ "is": is, "text": text })
}

/// What a run writes is read on its card, whichever way it writes, beside what is
/// there as it is asked. It is there for as long as that waits. The run is told
/// nothing of what is there, and has not read it.
#[tokio::test]
async fn what_a_run_writes_is_read_on_its_card_while_that_waits() {
    let folder = Folder::new();
    let (home, mut worker, browser) = live_keeper(&folder).await;
    let (run, mut runner) = begins(&home, &mut worker, &browser).await;
    let path = "data/notes/a.md";
    let studio = ScopeId::Shared(SharedThreadId::mint(1, [1; 10]));
    puts(&home, &browser, path, "call Tomas\npay\n").await;
    let drew = format!("UPDATE opus_files SET source_scopes = '[\"{studio}\"]'");
    by_hand(&folder, &drew);

    let over = |ask_no: u64| brings(ask_no, "write", path, b"call Ann\npay\n");
    let card = asks(&home, run, &mut runner, &over(1)).await;
    let changes = |was: &str| json!({ "parts": [part("gone", was), part("new", "call Ann"), part("same", "pay")] });
    let shown = leaves(&home, &browser, card).await;
    assert_eq!(shown, changes("call Tomas"));
    says(&home, &browser, card, "deny").await.unwrap();
    home.settle(card, false).await;
    let denied = runner.call(Callback::Storage, &over(1)).await;
    assert_eq!(denied.refused().0, "line_denied");
    let read = home.run(run).await.unwrap().read_scopes;
    assert!(!read.contains(&studio), "{read:?}");

    let adds = brings(2, "append", path, b"and then rest\n");
    let card = asks(&home, run, &mut runner, &adds).await;
    // Of what is added nothing is read that stands before it.
    let beside = "Added at the end of the file, whatever it holds by then.";
    let behind = json!({ "beside": beside, "parts": [part("new", "and then rest")] });
    assert_eq!(leaves(&home, &browser, card).await, behind);
    says(&home, &browser, card, "deny").await.unwrap();
    home.settle(card, false).await;
    let denied = runner.call(Callback::Storage, &adds).await;
    assert_eq!(denied.refused().0, "line_denied");

    // Another that was saved meanwhile is another question, which shows that.
    let card = asks(&home, run, &mut runner, &over(3)).await;
    puts(&home, &browser, path, "call Sam\npay\n").await;
    allows(&home, &browser, card, "allow_once").await;
    let again = asks(&home, run, &mut runner, &over(3)).await;
    assert_ne!(again, card);
    let shown = leaves(&home, &browser, again).await;
    assert_eq!(shown, changes("call Sam"));
    says(&home, &browser, again, "deny").await.unwrap();
    home.settle(again, false).await;
    let denied = runner.call(Callback::Storage, &over(3)).await;
    assert_eq!(denied.refused().0, "line_denied");

    reads(&home, &browser, (run, &mut runner), path).await;
    let its = replaces(4, path, b"call Sam\npay\n", b"call Ann\npay\n");
    let card = asks(&home, run, &mut runner, &its).await;
    let shown = leaves(&home, &browser, card).await;
    assert_eq!(shown, changes("call Sam"));
    says(&home, &browser, card, "deny").await.unwrap();
    home.settle(card, false).await;
    home.closes().await;
    for written in ["call Ann", "and then rest"] {
        assert_eq!(super::cards::has(&folder, written), Vec::<String>::new());
    }
}

/// What is compared is the very file that its person is asked about: where another is
/// saved between the two, that is read and compared.
#[tokio::test]
async fn a_file_saved_while_it_is_compared_is_compared_as_it_was_saved() {
    let folder = Folder::new();
    let mut worker = Worker::serve();
    let (hosts, custody) = (Hosts::default(), FakeCustody::default());
    let (home, browser) = Home::within(&folder, &worker.runtime, hosts, custody).await;
    holds_keeper(&home, &ALL).await;
    let (path, papers) = ("data/notes/a.md", &home.papers);
    papers.has(home.athanor, path, b"call Tomas\n", ScopeSet::new());
    papers.has_once_shown(home.athanor, path, b"call Sam\n");
    let (run, mut runner) = begins(&home, &mut worker, &browser).await;
    let over = brings(1, "write", path, b"call Ann\n");
    let card = asks(&home, run, &mut runner, &over).await;
    let changes = json!({ "parts": [part("gone", "call Sam"), part("new", "call Ann")] });
    assert_eq!(leaves(&home, &browser, card).await, changes);
}

/// What is there is read for a card that is raised and for nothing else. While that
/// waits it is the card it was, a yes to it is used and nothing is read, and where its
/// person always allows it nobody has to be shown anything, however often the file is
/// another meanwhile.
#[tokio::test]
async fn what_is_there_is_read_for_a_card_and_for_nothing_else() {
    let folder = Folder::new();
    let mut worker = Worker::serve();
    let (hosts, custody) = (Hosts::default(), FakeCustody::default());
    let (home, browser) = Home::within(&folder, &worker.runtime, hosts, custody).await;
    holds_keeper(&home, &ALL).await;
    let (path, papers) = ("data/notes/a.md", &home.papers);
    papers.has(home.athanor, path, b"theirs\n", ScopeSet::new());
    let (run, mut runner) = begins(&home, &mut worker, &browser).await;
    let over = |ask_no| brings(ask_no, "write", path, b"its own\n");
    let card = asks(&home, run, &mut runner, &over(1)).await;
    assert_eq!(papers.shown(), 1);
    let waits = runner.call(Callback::Storage, &over(1)).await;
    assert_eq!((waits.refused().0.as_str(), papers.shown()), ("asked", 1));
    allows(&home, &browser, card, "allow_once").await;
    runner.call(Callback::Storage, &over(1)).await.ok();
    assert_eq!(papers.shown(), 1);

    let card = asks(&home, run, &mut runner, &over(2)).await;
    assert_eq!(papers.shown(), 2);
    allows(&home, &browser, card, "allow_always").await;
    papers.keeps_changing();
    for write in [over(2), over(3), brings(4, "append", path, b"more\n")] {
        runner.call(Callback::Storage, &write).await.ok();
        assert_eq!(papers.shown(), 2);
    }
    // What is only added is asked about with nothing of what is there.
    let adds = brings(5, "append", "data/one.txt", b"more\n");
    asks(&home, run, &mut runner, &adds).await;
    assert_eq!(papers.shown(), 2);
}

/// A write that is allowed is made over a file that somebody saves all the while.
#[tokio::test]
async fn an_allowed_write_is_made_whatever_is_saved_meanwhile() {
    let folder = Folder::new();
    let (home, mut worker, browser) = live_keeper(&folder).await;
    let path = "data/notes/a.md";
    puts(&home, &browser, path, "theirs").await;
    let room = Room::of(&home).await;
    room.is(1 << 20);
    let home = home.held_to(room.clone());
    let (run, mut runner) = begins(&home, &mut worker, &browser).await;
    let over = |ask_no| brings(ask_no, "write", path, b"its own\n");
    let card = asks(&home, run, &mut runner, &over(1)).await;
    allows(&home, &browser, card, "allow_always").await;
    let ((looks, looked), (go, goes)) = (oneshot::channel(), oneshot::channel());
    room.slow.lock().unwrap().push_back((looks, goes));
    let meanwhile = async {
        looked.await.unwrap();
        puts(&home, &browser, path, "theirs, longer").await;
        go.send(()).unwrap();
    };
    let over = over(1);
    let (told, ()) = tokio::join!(runner.call(Callback::Storage, &over), meanwhile);
    let written = json!({ "path": path, "size": 8, "written": true });
    assert_eq!(told.ok(), json_of(written));
}

/// A run that may only write is told the same of a file that is there, of none, and of
/// one that somebody saves each time it is looked at, and has read none of them. Its
/// person is asked in each case, and is told what is so.
#[tokio::test]
async fn a_run_that_may_only_write_learns_nothing_of_what_is_there() {
    let studio = ScopeId::Shared(SharedThreadId::mint(1, [1; 10]));
    let path = "data/notes/a.md";
    let over = brings(1, "write", path, b"its own\n");
    let changing = "The file that is there now keeps changing, so it isn't shown.";
    let mut told = Vec::new();
    for (is_there, changes) in [(true, false), (false, false), (true, true)] {
        let folder = Folder::new();
        let mut worker = Worker::serve();
        let (hosts, custody) = (Hosts::default(), FakeCustody::default());
        let (home, browser) = Home::within(&folder, &worker.runtime, hosts, custody).await;
        holds_keeper(&home, &["write"]).await;
        if is_there {
            let drew_on = ScopeSet::from_iter([studio]);
            home.papers.has(home.athanor, path, b"theirs\n", drew_on);
        }
        if changes {
            home.papers.keeps_changing();
        }
        let (run, mut runner) = begins(&home, &mut worker, &browser).await;
        let asked = runner.call(Callback::Storage, &over).await.refused();
        let RunState::Parked(card) = home.run(run).await.unwrap().state else {
            panic!("nobody was asked")
        };
        let shown = leaves(&home, &browser, card).await;
        let parts = match (is_there, changes) {
            (true, false) => json!([part("gone", "theirs"), part("new", "its own")]),
            _ => json!([part("new", "its own")]),
        };
        assert_eq!(shown["parts"], parts);
        assert_eq!(shown.get("beside"), changes.then_some(&json!(changing)));
        allows(&home, &browser, card, "allow_always").await;
        let written = runner.call(Callback::Storage, &over).await.ok();
        told.push((asked, written));
        let read = home.run(run).await.unwrap().read_scopes;
        assert!(!read.contains(&studio), "{read:?}");
    }
    assert!(told[0] == told[1] && told[1] == told[2], "{told:?}");
}

/// A run that nobody watches is over as it asks. What it was to write is kept
/// nowhere, and the next one, which writes something else there, is asked about on
/// the card that waits.
#[tokio::test]
async fn what_a_run_nobody_watches_was_to_write_is_kept_nowhere() {
    let folder = Folder::new();
    let (home, mut worker, browser) = live_keeper(&folder).await;
    for written in ["Tomas at nine", "Ann and Tomas at nine"] {
        let who = (home.me, home.athanor);
        let run = starts(&home.opus, who, Origin::Schedule, (KEEPER, "api#go"));
        let run = run.await.unwrap();
        let mut runner = attaches(&home, &mut worker).await;
        let write = brings(1, "write", "data/notes/a.md", written.as_bytes());
        let asked = runner.call(Callback::Storage, &write).await;
        assert_eq!(asked.refused().0, "asked");
        let lapsed = RunState::Ended(RunEnd::Lapsed);
        assert_eq!(home.run(run).await.unwrap().state, lapsed);
    }
    let card = left(&home, &browser).await;
    assert_eq!(json!(card.writes), json!(null));
    let cards = read_by_hand(&folder, "SELECT 1 FROM sanctum_cards");
    assert_eq!(cards.len(), 1);
    home.closes().await;
    assert_eq!(
        super::cards::has(&folder, "Tomas at nine"),
        Vec::<String>::new()
    );
}

/// Its person lets it read what is under the same folder as `path`, now and
/// from now on, and it reads that.
async fn reads(home: &Home, browser: &Caller, (run, runner): (RunId, &mut Runner), path: &str) {
    let read = act(100, "read", path);
    let card = asks(home, run, runner, &read).await;
    allows(home, browser, card, "allow_always").await;
    runner.call(Callback::Storage, &read).await.ok();
}

/// What a replace of `path` is answered that left it as it is.
fn left_at(path: &str) -> prima::json::Value {
    json_of(json!({ "path": path, "written": false }))
}

/// What is to go over a file that holds what was read of it is held to that
/// when its person has answered too. What they saved meanwhile stays, and
/// nobody is asked about it: neither again, nor where it was so before.
#[tokio::test]
async fn a_file_saved_while_the_card_waits_stays_as_it_was_saved() {
    let folder = Folder::new();
    let (home, mut worker, browser) = live_keeper(&folder).await;
    let (run, mut runner) = begins(&home, &mut worker, &browser).await;
    let size = || {
        let rows = read_by_hand(&folder, "SELECT size FROM opus_files");
        rows.first().map(|row| row[0].1.clone())
    };
    let cards = || read_by_hand(&folder, "SELECT 1 FROM sanctum_cards").len();
    let path = "data/notes/a.md";
    let left = left_at(path);

    puts(&home, &browser, path, "one").await;
    reads(&home, &browser, (run, &mut runner), path).await;
    let its = replaces(1, path, b"one", b"its own");
    let card = asks(&home, run, &mut runner, &its).await;
    puts(&home, &browser, path, "theirs").await;
    // While it waits it is the card it was.
    let waits = runner.call(Callback::Storage, &its).await;
    assert_eq!(waits.refused().0, "asked");
    allows(&home, &browser, card, "allow_once").await;
    let told = runner.call(Callback::Storage, &its).await;
    assert_eq!(
        (told.ok(), size(), cards()),
        (left.clone(), Some("6".into()), 2)
    );
    let spent = runner.call(Callback::Storage, &its).await;
    assert_eq!(spent.refused().0, "spent");

    // It is another before anybody is asked, and gone while they are.
    let its = replaces(2, path, b"one", b"its own");
    let told = runner.call(Callback::Storage, &its).await;
    assert_eq!((told.ok(), cards()), (left.clone(), 2));
    let its = replaces(3, path, b"theirs", b"its own");
    let card = asks(&home, run, &mut runner, &its).await;
    removes(&home, &browser, path).await;
    allows(&home, &browser, card, "allow_once").await;
    let told = runner.call(Callback::Storage, &its).await;
    assert_eq!((told.ok(), size(), cards()), (left, None, 3));

    // The same saved once more is no other, and a no is a no.
    puts(&home, &browser, path, "one").await;
    let its = replaces(4, path, b"one", b"its own");
    let card = asks(&home, run, &mut runner, &its).await;
    puts(&home, &browser, path, "two").await;
    puts(&home, &browser, path, "one").await;
    allows(&home, &browser, card, "allow_once").await;
    let written = json!({ "path": path, "size": 7, "written": true });
    let told = runner.call(Callback::Storage, &its).await;
    assert_eq!((told.ok(), size()), (json_of(written), Some("7".into())));
    let its = replaces(5, path, b"its own", b"");
    let card = asks(&home, run, &mut runner, &its).await;
    puts(&home, &browser, path, "theirs").await;
    says(&home, &browser, card, "deny").await.unwrap();
    home.settle(card, false).await;
    let denied = runner.call(Callback::Storage, &its).await;
    assert_eq!(denied.refused().0, "line_denied");
    assert_eq!((size(), cards()), (Some("6".into()), 5));
}

/// Its card is the write's own: whoever always allows writes there is asked
/// about neither.
#[tokio::test]
async fn whoever_always_allows_a_write_allows_one_over_what_was_read() {
    let folder = Folder::new();
    let (home, mut worker, browser) = live_keeper(&folder).await;
    let (run, mut runner) = begins(&home, &mut worker, &browser).await;
    let path = "data/notes/a.md";
    let card = asks(&home, run, &mut runner, &brings(1, "write", path, b"one")).await;
    allows(&home, &browser, card, "allow_always").await;
    runner
        .call(Callback::Storage, &brings(1, "write", path, b"one"))
        .await
        .ok();
    reads(&home, &browser, (run, &mut runner), path).await;
    let its = replaces(2, path, b"one", b"two");
    let told = runner.call(Callback::Storage, &its).await.ok();
    assert_eq!(
        told,
        json_of(json!({ "path": path, "size": 3, "written": true }))
    );
    // It was read, saved by its person, and is written after that.
    puts(&home, &browser, path, "theirs").await;
    let its = replaces(3, path, b"two", b"three");
    let told = runner.call(Callback::Storage, &its).await.ok();
    assert_eq!(told, json_of(json!({ "path": path, "written": false })));
    let sizes = read_by_hand(&folder, "SELECT size FROM opus_files");
    assert_eq!(sizes[0][0].1, "6");
}

/// The transaction that writes finds what the file holds itself: one that is
/// saved after everything was looked at, while room is found, stays too.
#[tokio::test]
async fn a_file_saved_as_it_is_about_to_be_replaced_stays_as_it_was_saved() {
    let (home, mut worker) = keeper(vec![LineAnswer::Allow; 5], &ALL).await;
    let home = home.on_its_own_files();
    let (path, me) = ("data/one.txt", sanctum::testing::people().seated[0]);
    let opus = home.opus.clone();
    let puts = async |text: &str| {
        opus::testkit::writes_from(&opus, me, path, text.as_bytes(), ScopeSet::new()).await;
    };
    puts("one").await;
    let room = Room::of(&home).await;
    room.is(1 << 20);
    let ((looks, looked), (go, goes)) = (oneshot::channel(), oneshot::channel());
    room.slow.lock().unwrap().push_back((looks, goes));
    let held = home.held_to(room.clone());
    let (_, _, mut runner) = attached(&held, &mut worker, KEEPER, "api#go").await;
    let meanwhile = async {
        looked.await.unwrap();
        puts("theirs").await;
        go.send(()).unwrap();
    };
    let read = runner.call(Callback::Storage, &act(1, "read", path)).await;
    read.ok();
    let its = replaces(2, path, b"one", b"its own");
    let (told, ()) = tokio::join!(runner.call(Callback::Storage, &its), meanwhile);
    assert_eq!(
        told.ok(),
        json_of(json!({ "path": path, "written": false }))
    );
    let read = runner.call(Callback::Storage, &act(3, "read", path)).await;
    let there =
        json!({ "content": b64::encode(b"theirs"), "encoding": "base64", "path": path, "size": 6 });
    assert_eq!(read.ok(), json_of(there));
}

/// Whether a file is another by now is a thing one learns by reading it. So a
/// run that may only write there is refused, and nobody is asked.
#[tokio::test]
async fn a_replace_takes_leave_to_read_as_well_as_to_write() {
    for (actions, lacks) in [
        (&["write", "append", "delete"][..], "reading files"),
        (&["read", "append"], "writing files"),
    ] {
        let (home, mut worker) = keeper(vec![], actions).await;
        let bytes = b"it was".to_vec();
        home.papers
            .has(home.athanor, "data/one.txt", &bytes, ScopeSet::new());
        let (run, _, mut runner) = attached(&home, &mut worker, KEEPER, "api#go").await;
        for was in [&b"it was"[..], b"another"] {
            let its = replaces(1, "data/one.txt", was, b"its own");
            let refused = runner.call(Callback::Storage, &its).await;
            let (_, told) = refused.refused();
            let says = format!("The manifest doesn't allow {lacks}.");
            assert!(
                told.contains("storage_denied") && told.contains(&says),
                "{told}"
            );
        }
        let there = home.papers.at(home.athanor, "data/one.txt").unwrap().0;
        assert_eq!(there, bytes);
        assert!(home.papers.asked().is_empty());
        let denied = value(r#"{"denied":"storage_denied"}"#);
        assert_eq!(home.events(run).await, [denied.clone(), denied]);
    }
}

/// Nor may a run try what a file holds that it was not let read: it is told
/// nothing of it, whatever it guesses, and nobody is asked. So it is where its
/// person refused a read of it, also with writes always allowed there, until
/// they let it read that.
#[tokio::test]
async fn a_run_that_was_not_let_read_a_file_is_not_told_what_it_holds() {
    let folder = Folder::new();
    let (home, mut worker, browser) = live_keeper(&folder).await;
    let (run, mut runner) = begins(&home, &mut worker, &browser).await;
    let cards = || read_by_hand(&folder, "SELECT 1 FROM sanctum_cards").len();
    let path = "data/notes/pin.txt";
    let first = brings(1, "write", path, b"4071");
    let card = asks(&home, run, &mut runner, &first).await;
    allows(&home, &browser, card, "allow_always").await;
    runner.call(Callback::Storage, &first).await.ok();
    let mut ask_no = 1;
    let mut tries = async |runner: &mut Runner| {
        let mut told = Vec::new();
        for was in [&b"4071"[..], b"0000"] {
            ask_no += 1;
            let its = replaces(ask_no, path, was, b"4071");
            told.push(runner.call(Callback::Storage, &its).await);
        }
        told
    };
    let refuses = |told: Vec<Reply>| {
        let told: Vec<_> = told.into_iter().map(Reply::refused).collect();
        assert_eq!(told[0], told[1]);
        let (error, said) = &told[0];
        assert_eq!(error, "guest_error");
        assert!(said.contains("storage_denied") && said.contains("Read this file first"));
    };
    // It wrote the file, and has not read it.
    refuses(tries(&mut runner).await);
    assert_eq!(cards(), 1);

    let read = act(100, "read", path);
    let card = asks(&home, run, &mut runner, &read).await;
    refuses(tries(&mut runner).await);
    says(&home, &browser, card, "deny").await.unwrap();
    home.settle(card, false).await;
    let denied = runner.call(Callback::Storage, &read).await;
    assert_eq!(denied.refused().0, "line_denied");
    refuses(tries(&mut runner).await);
    // Another file that it was let read is another.
    let other = "data/notes/other.txt";
    puts(&home, &browser, other, "4071").await;
    let read = act(101, "read", other);
    let card = asks(&home, run, &mut runner, &read).await;
    allows(&home, &browser, card, "allow_once").await;
    runner.call(Callback::Storage, &read).await.ok();
    refuses(tries(&mut runner).await);

    // Their yes alone is no read yet.
    let read = act(102, "read", path);
    let card = asks(&home, run, &mut runner, &read).await;
    allows(&home, &browser, card, "allow_once").await;
    refuses(tries(&mut runner).await);
    runner.call(Callback::Storage, &read).await.ok();
    let told = tries(&mut runner).await.into_iter().map(Reply::ok);
    let written = json!({ "path": path, "size": 4, "written": true });
    let told: Vec<_> = told.collect();
    assert_eq!(told, [json_of(written), left_at(path)]);

    // And the next no ends it.
    let read = act(103, "read", path);
    let card = asks(&home, run, &mut runner, &read).await;
    says(&home, &browser, card, "deny").await.unwrap();
    home.settle(card, false).await;
    refuses(tries(&mut runner).await);
    assert_eq!(cards(), 5);
}

/// Whoever is told whether a file holds something has read what that is from,
/// also where it does not, and where it does and is not written for another
/// reason. What is written over it is from that as well.
#[tokio::test]
async fn a_replace_reads_what_the_file_drew_on_whatever_it_comes_to() {
    let (home, mut worker) = keeper(vec![LineAnswer::Allow; 20], &ALL).await;
    let home = home.on_its_own_files();
    let (path, me) = ("data/one.txt", sanctum::testing::people().seated[0]);
    let studio = ScopeId::Shared(SharedThreadId::mint(1, [1; 10]));
    let from = |scopes: &[ScopeId]| scopes.iter().copied().collect::<ScopeSet>();
    let room = Room::of(&home).await;
    let held = home.held_to(room.clone());
    for (was, more, comes_to) in [
        (&b"another"[..], 1 << 20, "none"),
        (b"it was", 0, "storage_quota_exceeded"),
        (b"it was", 1 << 20, "written"),
    ] {
        room.is(1 << 20);
        opus::testkit::writes_from(&held.opus, me, path, b"before", from(&[])).await;
        let (run, _, mut runner) = attached(&held, &mut worker, KEEPER, "api#go").await;
        let read = runner.call(Callback::Storage, &act(1, "read", path)).await;
        read.ok();
        opus::testkit::writes_from(&held.opus, me, path, b"it was", from(&[studio])).await;
        let read = async || held.run(run).await.unwrap().read_scopes;
        assert!(!read().await.contains(&studio));
        room.is(more);
        let its = replaces(2, path, was, b"its very own words");
        let told = runner.call(Callback::Storage, &its).await;
        match comes_to {
            "none" => assert_eq!(told.ok(), left_at(path)),
            "written" => {
                let written = json!({ "path": path, "size": 18, "written": true });
                assert_eq!(told.ok(), json_of(written));
            }
            why => assert_eq!(guest(told), why),
        }
        assert!(read().await.contains(&studio), "{comes_to}");
    }
    let (run, _, mut reader) = attached(&held, &mut worker, KEEPER, "api#go").await;
    let read = reader.call(Callback::Storage, &act(1, "read", path)).await;
    read.ok();
    let read = held.run(run).await.unwrap().read_scopes;
    assert!(read.contains(&studio), "{read:?}");
}

/// The same where nothing can be stored: its transaction is undone, and what
/// the run was told of the file by that is not.
#[tokio::test]
async fn a_replace_that_an_outage_undid_has_read_what_the_file_drew_on() {
    let (home, mut worker) = keeper(vec![LineAnswer::Allow; 8], &ALL).await;
    let path = "data/one.txt";
    let studio = ScopeId::Shared(SharedThreadId::mint(1, [1; 10]));
    let has = |bytes: &[u8], from: ScopeSet| home.papers.has(home.athanor, path, bytes, from);
    has(b"before", ScopeSet::new());
    let (run, _, mut runner) = attached(&home, &mut worker, KEEPER, "api#go").await;
    let read = runner.call(Callback::Storage, &act(1, "read", path)).await;
    read.ok();
    has(b"it was", ScopeSet::from_iter([studio]));
    let why = Reason::new("store_unavailable");
    let why = Refusal::new(Class::Unavailable, why, "Not just now.");
    home.papers.refuses(why);
    let its = replaces(2, path, b"it was", b"its own");
    let told = runner.call(Callback::Storage, &its).await;
    assert_eq!(told.refused().0, "unavailable");
    let read = home.run(run).await.unwrap().read_scopes;
    assert!(read.contains(&studio), "{read:?}");
}

/// A file that is another by now is that, before a folder is found in its
/// place, and before there is no room for what was to go over it.
#[tokio::test]
async fn a_file_that_is_another_is_that_before_there_is_no_place_for_it() {
    let folder = Folder::new();
    let (home, mut worker, browser) = live_keeper(&folder).await;
    let (run, mut runner) = begins(&home, &mut worker, &browser).await;
    let path = "data/notes/a.md";
    puts(&home, &browser, path, "one").await;
    reads(&home, &browser, (run, &mut runner), path).await;
    let its = replaces(1, path, b"one", b"its own");
    let card = asks(&home, run, &mut runner, &its).await;
    removes(&home, &browser, path).await;
    puts(&home, &browser, "data/notes/a.md/file", "theirs").await;
    allows(&home, &browser, card, "allow_once").await;
    let told = runner.call(Callback::Storage, &its).await;
    assert_eq!(told.ok(), left_at(path));

    let (home, mut worker) = keeper(vec![LineAnswer::Allow; 8], &ALL).await;
    let home = home.on_its_own_files();
    let (path, me) = ("data/one.txt", sanctum::testing::people().seated[0]);
    let room = Room::of(&home).await;
    let full = home.held_to(room.clone());
    let puts = async |text: &str| {
        room.is(1 << 20);
        opus::testkit::writes_from(&full.opus, me, path, text.as_bytes(), ScopeSet::new()).await;
        room.is(0);
    };
    puts("one").await;
    let (_, _, mut runner) = attached(&full, &mut worker, KEEPER, "api#go").await;
    let read = runner.call(Callback::Storage, &act(1, "read", path)).await;
    read.ok();
    puts("theirs").await;
    let its = replaces(2, path, b"one", b"its very own words");
    let told = runner.call(Callback::Storage, &its).await;
    assert_eq!(told.ok(), left_at(path));
    // The one it is has no room for that either, which is said of it.
    let its = replaces(3, path, b"theirs", b"its very own words");
    let told = runner.call(Callback::Storage, &its).await;
    assert_eq!(guest(told), "storage_quota_exceeded");
}

/// Whoever deleted the file themselves while they were asked has nothing left
/// to be asked. Their yes is to nothing, and says so.
#[tokio::test]
async fn a_delete_of_what_its_person_deleted_meanwhile_is_not_asked_about_again() {
    let folder = Folder::new();
    let (home, mut worker, browser) = live_keeper(&folder).await;
    let (run, mut runner) = begins(&home, &mut worker, &browser).await;
    let path = "data/notes/a.md";
    puts(&home, &browser, path, "one").await;
    let delete = act(1, "delete", path);
    let card = asks(&home, run, &mut runner, &delete).await;
    removes(&home, &browser, path).await;
    allows(&home, &browser, card, "allow_once").await;
    let done = runner.call(Callback::Storage, &delete).await;
    let nothing = json!({ "deleted": false, "path": path });
    assert_eq!(done.ok(), json_of(nothing));
    let spent = runner.call(Callback::Storage, &delete).await;
    assert_eq!(spent.refused().0, "spent");
    // One that was denied is still that.
    puts(&home, &browser, path, "two").await;
    let delete = act(2, "delete", path);
    let card = asks(&home, run, &mut runner, &delete).await;
    removes(&home, &browser, path).await;
    says(&home, &browser, card, "deny").await.unwrap();
    home.settle(card, false).await;
    let denied = runner.call(Callback::Storage, &delete).await;
    assert_eq!(denied.refused().0, "line_denied");
    let cards = "SELECT 1 FROM sanctum_cards";
    assert_eq!(read_by_hand(&folder, cards).len(), 2);
}

/// A delete that nobody is there to answer for is left for its person, and
/// ends the run that asked. What they say of it later deletes nothing.
#[tokio::test]
async fn a_delete_of_a_run_nobody_watches_is_left_and_ends_it() {
    let folder = Folder::new();
    let path = "data/notes/a.md";
    let (home, mut worker, browser) = live_keeper(&folder).await;
    puts(&home, &browser, path, "kept").await;
    let run = starts(
        &home.opus,
        (home.me, home.athanor),
        Origin::Schedule,
        (KEEPER, "api#go"),
    );
    let run = run.await.unwrap();
    let mut runner = attaches(&home, &mut worker).await;
    let delete = act(1, "delete", path);
    let asked = runner.call(Callback::Storage, &delete).await;
    assert_eq!(asked.refused().0, "asked");
    let lapsed = RunState::Ended(RunEnd::Lapsed);
    assert_eq!(home.run(run).await.unwrap().state, lapsed);
    let card = left(&home, &browser).await;
    assert_eq!(card_state(&home.sanctum, card.card).await, "left");
    // It is asked each time, and there is nobody left to allow it to.
    let may: Vec<_> = card.verdicts.iter().map(|it| json!(it)).collect();
    assert_eq!(may, [json!("deny")]);
    answers(&home, &browser, (card.card, card.revision), "deny").await;
    assert_eq!(
        runner.call(Callback::Storage, &delete).await.refused().0,
        "ended"
    );
    // It is there still, and the next run asks for itself.
    let (run, mut next) = begins(&home, &mut worker, &browser).await;
    let another = asks(&home, run, &mut next, &delete).await;
    assert_ne!(another, card.card);
    assert!(!read_by_hand(&folder, "SELECT 1 FROM opus_files").is_empty());
}

/// How much there is room for beside what a home's person stores as it is
/// made, and how often it was asked for.
#[derive(Default)]
struct Room {
    has: AtomicU64,
    more: AtomicU64,
    asked: AtomicU32,
    /// Of these the next who ask say so, each one, and wait to be let go.
    slow: Mutex<VecDeque<Slow>>,
}

/// Whoever asks tells the first, and waits for the second.
type Slow = (oneshot::Sender<()>, oneshot::Receiver<()>);

impl Room {
    /// None is left in `home`.
    async fn of(home: &Home) -> Arc<Self> {
        const ALL: u64 = 1 << 40;
        let room = Arc::new(Self::default());
        room.is(ALL);
        let (mut fits, mut over) = (0, ALL + 1);
        while over - fits > 1 {
            let tried = (fits + over) / 2;
            match room.fits(home, tried).await {
                true => fits = tried,
                false => over = tried,
            }
        }
        room.has.store(ALL - fits, Ordering::Relaxed);
        room.is(0);
        room
    }

    fn is(&self, more: u64) {
        self.more.store(more, Ordering::Relaxed);
    }

    async fn fits(self: &Arc<Self>, home: &Home, bytes: u64) -> bool {
        let blobs = home.sanctum.store().blobs(self.clone());
        blobs.charge(home.athanor, bytes).await.is_ok()
    }

    fn asked(&self) -> u32 {
        self.asked.load(Ordering::Relaxed)
    }
}

impl Quota for Room {
    fn ceiling(&self, _: AthanorId) -> BoxFuture<'_, Result<StorageCeiling, Refusal>> {
        self.asked.fetch_add(1, Ordering::Relaxed);
        let slow = self.slow.lock().unwrap().pop_front();
        Box::pin(async move {
            if let Some((came, go)) = slow {
                came.send(()).unwrap();
                go.await.unwrap();
            }
            let most = self.has.load(Ordering::Relaxed) + self.more.load(Ordering::Relaxed);
            Ok(CapacityCeiling::At(most).into())
        })
    }
}

/// Its person writes a file of theirs.
pub(super) async fn puts(home: &Home, browser: &Caller, path: &str, text: &str) {
    let args = json!({ "path": path, "content": { "text": text } });
    let opus = home.opus.clone();
    let wrote = home.sanctum.gate().answer::<FileWrite>(
        browser,
        RawCall::new(to_raw_value(&args).unwrap().into()),
        |call| Box::pin(async move { FileHandlers::write(&*opus, call).await }),
        sanctum::unrepeatable,
    );
    assert!(wrote.await.unwrap().get().contains("written"));
}

/// And deletes one.
async fn removes(home: &Home, browser: &Caller, path: &str) {
    let opus = home.opus.clone();
    let gone = home.sanctum.gate().answer::<FileDelete>(
        browser,
        RawCall::new(to_raw_value(&json!({ "path": path })).unwrap().into()),
        |call| Box::pin(async move { FileHandlers::delete(&*opus, call).await }),
        sanctum::unrepeatable,
    );
    assert!(gone.await.unwrap().get().contains("deleted"));
}

/// Nobody is asked about what there is no room for, so that nobody says yes
/// to it. The guest is told so, and its number is nobody's still: with less
/// it is another question, and with room it is the same.
#[tokio::test]
async fn what_there_is_no_room_for_is_asked_of_nobody_and_uses_no_yes_up() {
    let folder = Folder::new();
    let (home, mut worker, browser) = live_keeper(&folder).await;
    let room = Room::of(&home).await;
    let home = home.held_to(room.clone());
    let (run, mut runner) = begins(&home, &mut worker, &browser).await;
    let path = "data/one.txt";
    let full = async |runner: &mut Runner, more: u64, args: &str| {
        room.is(more);
        let refused = runner.call(Callback::Storage, args).await;
        assert_eq!(guest(refused), "storage_quota_exceeded", "{args}");
        assert_eq!(home.run(run).await.unwrap().state, RunState::Running);
    };
    // While a card waits all there is room for is anyone's.
    let is_free = async |bytes: u64| {
        assert!(room.fits(&home, bytes).await && !room.fits(&home, bytes + 1).await);
    };
    let writes = brings(1, "write", path, &[7; 64]);
    full(&mut runner, 63, &writes).await;
    full(&mut runner, 9, &brings(1, "write", path, &[7; 10])).await;
    full(&mut runner, 9, &brings(1, "append", path, &[7; 10])).await;
    let cards = || read_by_hand(&folder, "SELECT 1 FROM sanctum_cards").len();
    assert_eq!(cards(), 0);

    room.is(64);
    let card = asks(&home, run, &mut runner, &writes).await;
    is_free(64).await;
    // Its card waits, whatever room there is by now.
    room.is(63);
    let waits = runner.call(Callback::Storage, &writes).await;
    assert_eq!(waits.refused().0, "asked");
    allows(&home, &browser, card, "allow_once").await;
    for _ in 0..2 {
        full(&mut runner, 63, &writes).await;
    }
    room.is(64);
    let before = room.asked();
    runner.call(Callback::Storage, &writes).await.ok();
    assert_eq!(room.asked(), before + 1, "it is written in the room it had");
    room.is(0);
    let spent = runner.call(Callback::Storage, &writes).await;
    assert_eq!(spent.refused().0, "spent");

    // What goes behind a file is charged for with what the file has.
    let appends = brings(2, "append", path, &[8; 6]);
    full(&mut runner, 64 + 69, &appends).await;
    room.is(64 + 70);
    let card = asks(&home, run, &mut runner, &appends).await;
    is_free(70).await;
    allows(&home, &browser, card, "allow_once").await;
    runner.call(Callback::Storage, &appends).await.ok();
    assert_eq!(cards(), 2);
}

/// A file may grow while room is found to go behind it. What was allowed goes
/// behind the file as it is by then, and where there is no room for that
/// nobody's yes is used up by it.
#[tokio::test]
async fn an_append_finds_room_behind_the_file_there_is_or_uses_no_yes_up() {
    let folder = Folder::new();
    let (home, mut worker, browser) = live_keeper(&folder).await;
    let path = "data/one.txt";
    puts(&home, &browser, path, "1234").await;
    let room = Room::of(&home).await;
    let home = home.held_to(room.clone());
    let (run, mut runner) = begins(&home, &mut worker, &browser).await;
    let appends = brings(1, "append", path, b"56");
    room.is(6);
    let card = asks(&home, run, &mut runner, &appends).await;
    allows(&home, &browser, card, "allow_once").await;

    let (came, comes) = oneshot::channel();
    let (go, goes) = oneshot::channel();
    room.slow.lock().unwrap().push_back((came, goes));
    let grows = async {
        comes.await.unwrap();
        room.is(100);
        puts(&home, &browser, path, "123456789").await;
        // There is as much room as the append took while the file was short.
        room.is(5 + 6);
        go.send(()).unwrap();
    };
    let (told, ()) = tokio::join!(runner.call(Callback::Storage, &appends), grows);
    assert_eq!(guest(told), "storage_quota_exceeded");
    let cards = || read_by_hand(&folder, "SELECT state FROM sanctum_cards");
    assert_eq!(cards()[0][0].1, "settled", "the yes is there still");

    room.is(100);
    runner.call(Callback::Storage, &appends).await.ok();
    assert_eq!(cards().len(), 1);
    assert_eq!(cards()[0][0].1, "spent");
    let size = read_by_hand(&folder, "SELECT size FROM opus_files");
    assert_eq!(size[0][0].1, "11");
}

/// The room it was to have while the file was short is given back before it is
/// charged for what it takes by then: with just enough for that it is done.
/// The file may grow again as that is found, and it is charged anew. Where
/// there is no room for it by then, their yes is as it was.
#[tokio::test]
async fn an_append_is_charged_once_however_often_its_file_grows() {
    let folder = Folder::new();
    let (home, mut worker, browser) = live_keeper(&folder).await;
    let path = "data/one.txt";
    puts(&home, &browser, path, "1234").await;
    let room = Room::of(&home).await;
    let home = home.held_to(room.clone());
    let (run, mut runner) = begins(&home, &mut worker, &browser).await;
    let cards = || read_by_hand(&folder, "SELECT state FROM sanctum_cards ORDER BY seq");
    let size = || {
        read_by_hand(&folder, "SELECT size FROM opus_files")[0][0]
            .1
            .clone()
    };
    // Each time room is asked for, its person writes a longer text first, and
    // there is `more` room then. The text that was there takes 4 of it.
    let grows = async |texts: &[(&str, u64)]| {
        let mut waits = Vec::new();
        for _ in texts {
            let (came, comes) = oneshot::channel();
            let (go, goes) = oneshot::channel();
            waits.push(((came, goes), (comes, go)));
        }
        let (asked, let_go): (Vec<_>, Vec<_>) = waits.into_iter().unzip();
        room.slow.lock().unwrap().extend(asked);
        for ((text, more), (comes, go)) in texts.iter().zip(let_go) {
            comes.await.unwrap();
            let (rest, beside) = (room.slow.lock().unwrap().split_off(0), 1 << 20);
            room.is(beside);
            puts(&home, &browser, path, text).await;
            room.slow.lock().unwrap().extend(rest);
            room.is(*more);
            go.send(()).unwrap();
        }
    };
    let call = async |runner: &mut Runner, args: &str, texts: &[(&str, u64)]| {
        tokio::join!(runner.call(Callback::Storage, args), grows(texts)).0
    };

    let adds = brings(1, "append", path, b"56");
    room.is(6);
    let card = asks(&home, run, &mut runner, &adds).await;
    allows(&home, &browser, card, "allow_once").await;
    let grown = [("123456789", (9 - 4) + 11)];
    call(&mut runner, &adds, &grown).await.ok();
    assert_eq!((size().as_str(), cards().len()), ("11", 1));

    let adds = brings(2, "append", path, b"!");
    room.is(1 << 20);
    let card = asks(&home, run, &mut runner, &adds).await;
    allows(&home, &browser, card, "allow_once").await;
    let twice = [
        ("thirteen long", 1 << 20),
        ("sixteen, by then", (16 - 4) + 16),
    ];
    let told = call(&mut runner, &adds, &twice).await;
    assert_eq!(guest(told), "storage_quota_exceeded");
    assert_eq!(cards()[1][0].1, "settled", "the yes is there still");
    assert_eq!(size(), "16");
    room.is((16 - 4) + 17);
    runner.call(Callback::Storage, &adds).await.ok();
    assert_eq!((size().as_str(), cards().len()), ("17", 2));
    assert_eq!(cards()[1][0].1, "spent");
}

/// The last folder there may be is asked about, and the next is refused with
/// nobody asked, with its slash or without.
#[tokio::test]
async fn a_folder_is_asked_about_to_the_last_byte_of_its_path() {
    let folder = Folder::new();
    let (home, mut worker, browser) = live_keeper(&folder).await;
    let (run, mut runner) = begins(&home, &mut worker, &browser).await;
    let long = |bytes: usize| {
        let path = format!("data/notes{}", format!("/{}", "n".repeat(168)).repeat(6));
        path[..bytes].to_owned()
    };
    let denied = [
        (1, "list", long(1_024)),
        (2, "exists", format!("{}/", long(1_024))),
    ];
    for (ask_no, does, path) in denied {
        let refused = runner
            .call(Callback::Storage, &act(ask_no, does, &path))
            .await;
        assert_eq!(refused.refused().0, "guest_error", "{does}");
        assert_eq!(home.run(run).await.unwrap().state, RunState::Running);
    }
    let lists = act(3, "list", &long(1_023));
    let card = asks(&home, run, &mut runner, &lists).await;
    allows(&home, &browser, card, "allow_once").await;
}

/// Whatever a person may call a file of theirs, a run can ask about, and does
/// once they allow it: the longest path, and names with something in them that
/// nobody sees.
#[tokio::test]
async fn a_run_is_let_at_whatever_its_person_may_call_a_file() {
    let folder = Folder::new();
    let (home, mut worker, browser) = live_keeper(&folder).await;
    let (run, mut runner) = begins(&home, &mut worker, &browser).await;
    let long = format!("data/notes{}", format!("/{}", "n".repeat(168)).repeat(6));
    assert_eq!(long.len(), 1_024);
    let paths = [
        &*long,
        "data/notes/👩\u{200d}🚀.md",
        "data/notes/❤\u{fe0f}\u{3164}.md",
    ];
    for (ask_no, path) in (1..).zip(paths) {
        puts(&home, &browser, path, "theirs").await;
        let writes = brings(ask_no, "write", path, b"its");
        let card = asks(&home, run, &mut runner, &writes).await;
        allows(&home, &browser, card, "allow_once").await;
        let wrote = runner.call(Callback::Storage, &writes).await.ok();
        assert_eq!(wrote.get("path").unwrap().as_text(), Some(path));
    }
}

/// What could not be written wherever anyone allowed it is told as that, and
/// nobody is asked.
#[tokio::test]
async fn what_cannot_be_written_is_asked_of_nobody() {
    let folder = Folder::new();
    let (home, mut worker, browser) = live_keeper(&folder).await;
    puts(&home, &browser, "data/one.txt/in", "a folder").await;
    puts(&home, &browser, "data/notes/a.md", "a file").await;
    let (run, mut runner) = begins(&home, &mut worker, &browser).await;
    let long = format!("data/notes/{}", "n".repeat(300));
    for (path, kind) in [
        ("data/one.txt", "storage_conflict"),
        ("data/notes/a.md/b.md", "storage_conflict"),
        (long.as_str(), "storage_denied"),
    ] {
        for act in ["write", "append"] {
            let refused = runner
                .call(Callback::Storage, &brings(1, act, path, b"x"))
                .await;
            assert_eq!(guest(refused), kind, "{path}");
        }
    }
    assert_eq!(home.run(run).await.unwrap().state, RunState::Running);
    assert!(read_by_hand(&folder, "SELECT 1 FROM sanctum_cards").is_empty());
}
