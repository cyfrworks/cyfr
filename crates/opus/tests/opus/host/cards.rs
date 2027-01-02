// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a run that was shown a credential brings to a card or to a file:
//! nothing the teller would mask, whatever it asks for and whatever its
//! person allowed before.

use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use arca::testkit::by_hand;
use opus::{Aloud, Spoken};
use prima::digest::Digest;
use prima::{Generation, SharedThreadId};
use sanctum::cards::{Fact, FactKind};
use sanctum::testing::sits;

use super::children::guest;
use super::secrets::Shown;
use super::*;
use crate::support::{Folder, raised};
use crate::teller::SECRET;

/// Every file of the home in `folder` that has `text` anywhere in it.
pub(super) fn has(folder: &Path, text: &str) -> Vec<String> {
    let mut found = Vec::new();
    for file in std::fs::read_dir(folder).unwrap() {
        let path = file.unwrap().path();
        if path.is_dir() {
            found.extend(has(&path, text));
        } else if let Ok(bytes) = std::fs::read(&path)
            && bytes.windows(text.len()).any(|it| it == text.as_bytes())
        {
            found.push(path.display().to_string());
        }
    }
    found
}

fn file(ask_no: u64, action: &str, path: &str) -> (Callback, String) {
    let mut args = json!({ "action": action, "ask_no": ask_no, "path": path });
    if action == "write" {
        args["content"] = json!("aGk=");
    }
    (Callback::Storage, args.to_string())
}

fn sends(ask_no: u64, url: &str) -> (Callback, String) {
    let request = json!({
        "ask_no": ask_no, "call_id": call_id(1), "connection": "bearer", "headers": [],
        "method": "GET", "purpose": "fetch", "url": url,
    });
    (Callback::AttachedFetch, request.to_string())
}

fn asks(ask_no: u64, summary: &str, operation: &str) -> (Callback, String) {
    let asked = json!({
        "action": "send_it", "ask_no": ask_no, "operation": operation, "summary": summary,
    });
    (Callback::QuestionAsk, asked.to_string())
}

/// Every call that asks a person, each with the credential in a text that its
/// card would show, as it is or as it is often written.
fn telling() -> Vec<(Callback, String)> {
    let (one, other) = SECRET.split_at(6);
    let encoded = prima::b64::encode(SECRET.as_bytes());
    vec![
        (
            Callback::EgressPin,
            pin(7, &format!("https://{SECRET}.service.test/")),
        ),
        file(7, "write", &format!("data/{SECRET}.txt")),
        file(7, "read", &format!("data/{SECRET}/notes.txt")),
        file(7, "delete", &format!("data/of-{SECRET}")),
        file(7, "list", &format!("data/{SECRET}/")),
        file(7, "write", &format!("data/{encoded}")),
        sends(7, &format!("https://{SECRET}.service.test/v1")),
        sends(7, &format!("https://api.service.test/v1/{SECRET}/me")),
        asks(7, &format!("Send {SECRET}"), "PUT /k"),
        asks(7, "Send the key", &format!("PUT /k {SECRET}")),
        // Told in two halves, one after the other.
        asks(7, &format!("Send {one}"), &format!("{other} is the rest")),
    ]
}

#[tokio::test]
async fn no_card_shows_a_credential_and_nothing_of_the_call_is_kept() {
    let folder = Folder::new();
    let mut shown = Shown::within(&folder).await;
    let events = shown.home.events(shown.run).await;
    for (callback, args) in telling() {
        let said = told(shown.runner.call(callback, &args).await);
        assert!(!said.contains(SECRET), "{args}");
        let expected = match callback {
            Callback::QuestionAsk => r#"{"answer":{"none":"invalid"}}"#.to_owned(),
            Callback::AttachedFetch => {
                format!(r#"line_denied {{"ask_no":7,"call_id":"{}"}}"#, call_id(1))
            }
            _ => r#"line_denied {"ask_no":7}"#.to_owned(),
        };
        assert_eq!(said, expected, "{args}");
        let state = shown.home.run(shown.run).await.unwrap().state;
        assert_eq!(state, RunState::Running, "{args}");
    }
    assert_eq!(shown.home.events(shown.run).await, events);
    // The number is still nobody's, and what tells nothing goes to a card.
    let (callback, args) = file(7, "write", "data/notes/a.txt");
    let asked = shown.runner.call(callback, &args).await;
    assert_eq!(asked.refused().0, "asked");
    shown.home.closes().await;
    assert_eq!(has(&folder, SECRET), Vec::<String>::new());
    assert!(!has(&folder, "data/notes/a.txt").is_empty());
}

/// How an answer reads.
fn told(reply: Reply) -> String {
    match reply {
        Reply::Ok(answer) => prima::json::write(&answer),
        other => {
            let (error, fields) = other.refused();
            format!("{error} {fields}")
        }
    }
}

/// A path that spells what the run was shown is on no card, and that the file
/// there is what the run says is known by it: what the file drew on was read.
#[tokio::test]
async fn a_replace_whose_card_would_tell_has_read_what_its_file_drew_on() {
    let folder = Folder::new();
    let mut shown = Shown::within(&folder).await;
    let studio = prima::ScopeId::Shared(SharedThreadId::mint(1, [1; 10]));
    let path = format!("data/{SECRET}.txt");
    super::storage::puts(&shown.home, &shown.browser, &path, "it was").await;
    let drew = format!("UPDATE opus_files SET source_scopes = '[\"{studio}\"]'");
    by_hand(&folder, &drew);
    // It read the file before it was shown the credential.
    let read = Digest::of(format!("storage\nread\n{path}\n").as_bytes());
    let (athanor, run) = (shown.home.athanor, shown.run);
    let read = format!(
        "INSERT INTO opus_lines (athanor_id, run_id, ask_no, digest, state)
         VALUES ('{athanor}', '{run}', 100, '{read}', 'spent')"
    );
    by_hand(&folder, &read);
    let its = json!({ "action": "replace", "ask_no": 7, "path": path, "content": "aGk=",
        "was": Digest::of(b"it was").to_string() });
    let said = shown.runner.call(Callback::Storage, &its.to_string()).await;
    assert_eq!(told(said), r#"line_denied {"ask_no":7}"#);
    let read = shown.home.run(run).await.unwrap().read_scopes;
    assert!(read.contains(&studio), "{read:?}");
}

/// The card of a request says which page of its host is asked for, to the last
/// letter, and that something stands behind the `?` of one, never what. A page
/// that holds what the run was shown is asked about still, and says that.
#[tokio::test]
async fn the_card_of_a_request_says_which_page_it_is_for() {
    let behind = "Path (the part after ? is not shown)";
    let long = format!("/{}", "a".repeat(600));
    let hidden = "Not shown: it holds a credential.".to_owned();
    for (target, label, said) in [
        ("/".to_owned(), "Path", vec!["/".to_owned()]),
        (":443/a".to_owned(), "Path", vec!["/a".to_owned()]),
        (":8443/a".to_owned(), "Path", vec!["/a".to_owned()]),
        ("/a/b?".to_owned(), "Path", vec!["/a/b".to_owned()]),
        (
            "/a/b?city=Paris".to_owned(),
            behind,
            vec!["/a/b".to_owned()],
        ),
        ("?city=Paris".to_owned(), behind, vec!["/".to_owned()]),
        (
            long.clone(),
            "Path",
            vec![long[..512].to_owned(), long[512..].to_owned()],
        ),
        (format!("/bot{SECRET}/send"), "Path", vec![hidden.clone()]),
        (format!("/bot{SECRET}/send?a=b"), behind, vec![hidden]),
    ] {
        let folder = Folder::new();
        let mut shown = Shown::within(&folder).await;
        let args = pin(2, &format!("https://api.service.test{target}"));
        let asked = shown.runner.call(Callback::EgressPin, &args).await;
        assert_eq!(asked.refused().0, "asked", "{target}");
        let RunState::Parked(card) = shown.home.run(shown.run).await.unwrap().state else {
            panic!("it waits at a card")
        };
        let facts = raised(&shown.home.sanctum, &shown.browser, card)
            .await
            .facts;
        let host = facts.iter().position(|it| it.label == "Address").unwrap();
        let elsewhere = "https://api.service.test:8443";
        let named = if target.starts_with(":8443") {
            elsewhere
        } else {
            "api.service.test"
        };
        assert_eq!(facts[host].value, named);
        let page = facts[host + 1..].iter();
        let page = page.take_while(|it| it.label != "Always allow covers");
        let page: Vec<_> = page
            .map(|it| (it.label.clone(), it.value.clone()))
            .collect();
        let labels = [label.to_owned(), format!("{label}, continued")];
        assert_eq!(page, labels.into_iter().zip(said).collect::<Vec<_>>());
        shown.home.closes().await;
        assert_eq!(has(&folder, SECRET), Vec::<String>::new());
        assert_eq!(has(&folder, "Paris"), Vec::<String>::new());
    }
}

/// The card of a request that a credential goes with says its page too, and what
/// kind of request it is, which such a call names.
#[tokio::test]
async fn the_card_of_a_credential_says_the_page_and_the_kind_of_request() {
    let folder = Folder::new();
    let mut shown = Shown::within(&folder).await;
    let (callback, args) = sends(2, "https://api.service.test/v1/me?city=Paris");
    let asked = shown.runner.call(callback, &args).await;
    assert_eq!(asked.refused().0, "asked");
    let RunState::Parked(card) = shown.home.run(shown.run).await.unwrap().state else {
        panic!("it waits at a card")
    };
    let raised = raised(&shown.home.sanctum, &shown.browser, card).await;
    let facts = &raised.facts;
    let says = |label: &str| {
        let said = facts.iter().find(|it| it.label == label);
        said.map(|it| it.value.clone())
    };
    let page = says("Path (the part after ? is not shown)");
    assert_eq!(page.as_deref(), Some("/v1/me"));
    assert_eq!(says("Request method").as_deref(), Some("GET"));
    // First what happens, and last, where nobody has to judge it, how.
    let so = "CYFR adds this credential to a request to the address below. The reagent that asks \
              isn't shown it.";
    assert_eq!(raised.sentence.as_deref(), Some(so));
    assert_eq!(says("Address").as_deref(), Some("api.service.test"));
    let (last, others) = facts.split_last().unwrap();
    assert_eq!((&*last.label, last.aside), ("Sent as", Some(true)));
    assert!(others.iter().all(|it| it.aside.is_none()));
}

/// What its person allowed for good is matched before anyone is asked: it
/// lets nothing through that no card would show.
#[tokio::test]
async fn a_standing_answer_lets_no_credential_through() {
    let folder = Folder::new();
    let mut shown = Shown::within(&folder).await;
    let (callback, args) = file(2, "write", "data/notes.txt");
    let asked = shown.runner.call(callback, &args).await;
    assert_eq!(asked.refused().0, "asked");
    let RunState::Parked(card) = shown.home.run(shown.run).await.unwrap().state else {
        panic!("it waits at a card")
    };
    answers(&shown.home, &shown.browser, (card, 0), "allow_always").await;
    shown.home.settle(card, true).await;
    shown.runner.call(callback, &args).await.ok();
    // Allowed with nobody asked, and this one not.
    let (callback, args) = file(3, "write", "data/more.txt");
    shown.runner.call(callback, &args).await.ok();
    let (callback, args) = file(4, "write", &format!("data/{SECRET}.txt"));
    let refused = shown.runner.call(callback, &args).await;
    assert_eq!(
        refused.refused(),
        ("line_denied".into(), r#"{"ask_no":4}"#.into())
    );
    // Where the teller cannot be asked, nobody can say what a card would
    // show, and nothing is done.
    shown.teller.goes_away(true);
    for (callback, args) in [file(5, "write", "data/most.txt"), asks(5, "Send", "PUT /k")] {
        let refused = told(shown.runner.call(callback, &args).await);
        let expected = ["unavailable {}", r#"{"answer":{"none":"unavailable"}}"#];
        assert!(expected.contains(&&*refused), "{refused}");
    }
    shown.home.closes().await;
    assert_eq!(has(&folder, SECRET), Vec::<String>::new());
    for (path, is_there) in [("data/more.txt", true), ("data/most.txt", false)] {
        assert_eq!(!has(&folder, path).is_empty(), is_there, "{path}");
    }
}

/// A file's contents, written or added to what the file has.
fn brings(ask_no: u64, action: &str, path: &str, contents: &str) -> String {
    let content = prima::b64::encode(contents.as_bytes());
    json!({ "action": action, "ask_no": ask_no, "content": content, "path": path }).to_string()
}

/// What a run was shown is in no file it writes: not whole in one write, as
/// it is or as it is often written, and not in two halves of which one is
/// added to the other. What holds none of it is written, and added to.
#[tokio::test]
async fn a_credential_is_written_to_no_file() {
    let folder = Folder::new();
    let mut shown = Shown::within(&folder).await;
    // Nobody is asked whether it may be written: it is not, whatever they
    // would say, and they read why.
    let args = brings(2, "write", "data/key.txt", &format!("The key is {SECRET}."));
    let answer = shown.runner.call(Callback::Storage, &args).await;
    assert_eq!(guest(answer), "storage_denied");
    let state = shown.home.run(shown.run).await.unwrap().state;
    assert_eq!(state, RunState::Running);
    let told = shown.home.events(shown.run).await;
    let denied = value(r#"{"denied":"file_holds_credential"}"#);
    assert_eq!(told.last(), Some(&denied));

    // Its person lets it write for good.
    let plain = "plain enough to be found";
    let first = brings(3, "write", "data/notes.txt", plain);
    let asked = shown.runner.call(Callback::Storage, &first).await;
    assert_eq!(asked.refused().0, "asked");
    let RunState::Parked(card) = shown.home.run(shown.run).await.unwrap().state else {
        panic!("it waits at a card")
    };
    answers(&shown.home, &shown.browser, (card, 0), "allow_always").await;
    shown.home.settle(card, true).await;
    shown.runner.call(Callback::Storage, &first).await.ok();
    let events = shown.home.events(shown.run).await;

    let (one, other) = SECRET.split_at(6);
    let encoded = prima::b64::encode(SECRET.as_bytes());
    let halves = "data/halves.txt";
    let acts = [
        (
            "write",
            "data/key.txt",
            format!("The key is {SECRET}."),
            false,
        ),
        ("write", "data/key.txt", format!("key={encoded}"), false),
        ("write", halves, format!("It begins {one}"), true),
        ("append", halves, format!("{other} and ends."), false),
        ("append", halves, " and goes on.".to_owned(), true),
        // At the end of a file longer than any form of a credential is.
        (
            "write",
            "data/long.txt",
            format!("{}{one}", "x".repeat(60_000)),
            true,
        ),
    ];
    for (ask_no, (action, path, contents, is_kept)) in (4..).zip(acts) {
        let args = brings(ask_no, action, path, &contents);
        let answer = shown.runner.call(Callback::Storage, &args).await;
        if is_kept {
            let done = if action == "append" {
                "appended"
            } else {
                "written"
            };
            let expected = json!({ "path": path, "size": contents.len(), done: true });
            assert_eq!(answer.ok(), value(&expected.to_string()), "{contents}");
        } else {
            assert_eq!(guest(answer), "storage_denied", "{contents}");
        }
        let state = shown.home.run(shown.run).await.unwrap().state;
        assert_eq!(state, RunState::Running, "{contents}");
    }
    // Of what is added to that file the teller is handed what is new and,
    // where the two meet, no more before it than a form could begin in.
    let before = shown.teller.looked().len();
    let args = brings(10, "append", "data/long.txt", other);
    let answer = shown.runner.call(Callback::Storage, &args).await;
    assert_eq!(guest(answer), "storage_denied");
    let handed = shown.teller.looked().split_off(before);
    let most = prima::teller::MAX_FORM_BYTES - 1 + other.len();
    assert_eq!(handed.iter().max(), Some(&most), "{handed:?}");
    // Its person reads of each write that was not done.
    let told = shown.home.events(shown.run).await;
    assert_eq!(told, [events, vec![denied; 4]].concat());

    shown.home.closes().await;
    assert_eq!(has(&folder, SECRET), Vec::<String>::new());
    assert_eq!(has(&folder, &encoded), Vec::<String>::new());
    // What was written is there to be found, and what was added to it.
    assert!(!has(&folder, plain).is_empty());
    assert!(!has(&folder, &format!("It begins {one} and goes on.")).is_empty());
}

/// Where nobody but its person sits, a run says what it has read and nobody
/// is asked: a credential it was shown is not among that.
#[tokio::test]
async fn a_credential_is_not_said_where_others_read() {
    let shown = Shown::within(&Folder::new()).await;
    let thread = SharedThreadId::mint(1, [7; 10]);
    sits(&shown.home.sanctum, thread, &[shown.home.me]).await;
    let written = Arc::new(AtomicU64::new(0));
    let says = async |words: String| {
        let fact = |label: &str, value: String| Fact {
            label: label.to_owned(),
            value,
            untrusted: true,
            kind: FactKind::Plain,
        };
        let aloud = Aloud {
            run: shown.run,
            attempt: Generation::FIRST,
            thread,
            digest: Digest::of(words.as_bytes()),
            words: vec![fact("It says", words)],
        };
        let written = written.clone();
        let write = move |_: &arca::SharedTx<'_, '_>, _: sanctum::Cleared<'_>| {
            Ok(written.fetch_add(1, Ordering::Relaxed) + 1)
        };
        shown.home.opus.runs().say(aloud, write).await
    };
    let refused = says(format!("The key is {SECRET}.")).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "aloud_tells");
    assert_eq!(written.load(Ordering::Relaxed), 0);
    let said = says("The key works.".to_owned()).await;
    assert_eq!(said, Ok(Spoken::Said(1)));
}
