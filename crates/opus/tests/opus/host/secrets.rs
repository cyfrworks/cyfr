// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a run is shown of a credential, and what it may do and say once it
//! was.

use prima::dest::Destination;
use prima::json::{self, Value};
use prima::locus::recipient::Disclosed;
use prima::placement::Placement;
use prima::teller::{CredentialKind, Recipient};
use prima::{EntryId, Reason, Refusal, RunId};
use sanctum::testing::{card_state, disclosed, renews, sealed as sealed_for, settle, store};
use sanctum::{Reader, VaultEntry};

use super::children::{asks_for, guest};
use super::events::deltas;
use super::*;
use crate::teller::{KEY_FILE, SECRET, Teller};

const SIGNER: &str = "r:local.signer";

/// A reagent with a key it reads, an account it reads, and one it never
/// does, which may start another and call a tool.
async fn holds_signer(home: &Home) {
    let attach = json!({ "in": "header", "name": "Authorization", "template": "Bearer {value}" });
    let declares = json!({
        "asks": ["send_it"],
        "caps": {
            "egress": { "domains": ["*.service.test"] },
            "storage": {
                "paths": ["data/"], "actions": ["read", "write", "append", "list", "delete"],
            },
        },
        "dependencies": { "static": ["r:local.http:2.0.4"] },
        "needs": {
            "key": { "type": "api_key:service.test", "reason": "to sign", "fields": ["value"] },
            "account": { "type": "oauth:github.com", "reason": "to read", "fields": [] },
            "bearer": {
                "type": "oauth:gitlab.com", "reason": "to send", "fields": ["token"],
                "hosts": ["*.service.test"], "attach": attach,
            },
        },
    });
    home.holds_reagent("signer", declares).await;
}

fn get(ask_no: u64, field: &str) -> String {
    format!(r#"{{"ask_no":{ask_no},"field":"{field}"}}"#)
}

fn token(ask_no: u64, provider: &str) -> String {
    format!(r#"{{"ask_no":{ask_no},"provider":"{provider}"}}"#)
}

fn closes(runner: &Runner, output: &serde_json::Value) -> String {
    json!({ "outcome": {
        "attempt": runner.attempt.attempt, "execution_id": runner.attempt.execution_id,
        "fence": 1, "output": output, "status": "completed", "uncertain": [],
    }})
    .to_string()
}

/// What a teller sealed, as far as whoever carries it can tell.
fn sealed(text: &str) -> Result<Answer, prima::Refusal> {
    Ok(Answer::Disclosed(Disclosed {
        enc: format!("the-key-of-{text}"),
        ciphertext: text.to_owned(),
    }))
}

/// How its runner is told of it.
fn carried(text: &str) -> Reply {
    Reply::Ok(json_of(json!({
        "ciphertext": text, "enc": format!("the-key-of-{text}"),
    })))
}

/// A teller that is asked to look at `texts` before a card shows them, and
/// finds nothing: it has each by itself, and all of them run together.
pub(super) fn finds_nothing(custody: FakeCustody, texts: &[&str]) -> FakeCustody {
    let looked = format!("{}\n{}", texts.join("\n"), texts.concat());
    custody.answers_with(Ok(Answer::Masking), vec![looked.into_bytes()])
}

#[tokio::test]
async fn a_secret_is_sealed_for_the_one_call_that_asked_and_passed_on_unopened() {
    let lines = vec![
        LineAnswer::Ask(card()),
        LineAnswer::Allow,
        LineAnswer::Allow,
    ];
    let custody = FakeCustody::default().answers(sealed("what-only-its-runner-opens"));
    let another = [
        "github.com",
        "access_token",
        "Credential it asks for",
        "account",
        "GitHub.com",
    ];
    let custody = finds_nothing(custody, &another).answers(sealed("another"));
    let (home, mut worker) = home(lines, custody).await;
    holds_signer(&home).await;
    let (run, _, mut runner) = attached(&home, &mut worker, SIGNER, "api#go").await;

    // Every get waits for its own answer.
    let asked = runner.call(Callback::SecretGet, &get(1, "value")).await;
    assert_eq!(
        asked.refused(),
        ("asked".to_owned(), r#"{"ask_no":1}"#.to_owned())
    );
    assert_eq!(home.run(run).await.unwrap().state, RunState::Parked(card()));
    assert!(home.custody.asked().is_empty());
    home.settle(card(), true).await;

    let fields = runner.fields();
    let shown = runner
        .call_as(
            Callback::SecretGet,
            &get(1, "value"),
            fields.clone(),
            |_| {},
        )
        .await;
    assert_eq!(shown, carried("what-only-its-runner-opens"));
    let asked = home.custody.asked();
    let [(Job::Disclose { values, to, .. }, _)] = asked.as_slice() else {
        panic!("one value is asked for")
    };
    assert_eq!(values.len(), 1);
    assert_eq!(values[0].field, "value");
    // The teller is told whose call it answers, and of the key that whoever
    // made it named, with the word of its Locus.
    let Recipient::Runner { key, call } = to else {
        panic!("it is a runner's")
    };
    assert_eq!(**call, fields);
    let named = json!({ "public_key": key.public_key, "signature": key.signature });
    assert_eq!(runner.recipient(), json_of(named));

    // That number is used up, and the same field is asked for anew.
    let again = runner.call(Callback::SecretGet, &get(1, "value")).await;
    assert_eq!(again.refused().0, "spent");
    let other = runner.call(Callback::SecretGet, &get(1, "token")).await;
    assert_eq!(guest(other), "disclosure_refused");
    let another = runner
        .call(Callback::OauthToken, &token(2, "GitHub.com"))
        .await;
    assert_eq!(another, carried("another"));
    let asked = home.custody.asked();
    let [_, (Job::Mask { .. }, _), (Job::Disclose { values, .. }, _)] = asked.as_slice() else {
        panic!("another value is asked for")
    };
    assert_eq!(values[0].field, "access_token");
    assert_eq!(home.run(run).await.unwrap().uncertain_posts, []);
}

#[tokio::test]
async fn what_no_need_has_or_a_need_only_attaches_is_shown_to_nobody() {
    let (home, mut worker) = home(vec![LineAnswer::Allow; 9], FakeCustody::default()).await;
    holds_signer(&home).await;
    let (run, _, mut runner) = attached(&home, &mut worker, SIGNER, "api#go").await;
    for (callback, args, kind, message) in [
        (
            Callback::SecretGet,
            get(1, "other"),
            "secret_denied",
            "other",
        ),
        (
            Callback::SecretGet,
            get(2, "token"),
            "disclosure_refused",
            "token",
        ),
        (
            Callback::OauthToken,
            token(3, "gitlab.com"),
            "disclosure_refused",
            "gitlab.com",
        ),
        (
            Callback::OauthToken,
            token(4, "elsewhere.test"),
            "denied",
            "It doesn't ask for a credential named elsewhere.test.",
        ),
        // A key is no account, whoever's it is at.
        (
            Callback::OauthToken,
            token(5, "service.test"),
            "denied",
            "It doesn't ask for a credential named service.test.",
        ),
    ] {
        let (error, fields) = runner.call(callback, &args).await.refused();
        assert_eq!(error, "guest_error");
        assert_eq!(
            value(&fields),
            json_of(json!({ "message": message, "type": kind }))
        );
    }
    // Each refusal is told, and nothing was asked of its person or of the
    // teller: the run still starts what it may.
    let told = home.events(run).await.len();
    assert_eq!(told, 5);
    assert!(home.custody.asked().is_empty());
    let started = asks_for("ck_1", "r:local.http:2.0.4");
    runner.call(Callback::AdmitChild, &started).await.ok();
    for unread in [
        r#"{"ask_no":1}"#,
        r#"{"ask_no":0,"field":"value"}"#,
        r#"{"ask_no":1,"field":""}"#,
        // Whoever reads it is a key and the word for that, and nothing else.
        r#"{"ask_no":1,"field":"value","recipient":null}"#,
        r#"{"ask_no":1,"field":"value","recipient":{"public_key":"k"}}"#,
        r#"{"ask_no":1,"field":"value","recipient":{"public_key":"k","signature":1}}"#,
        r#"{"ask_no":1,"field":"value","recipient":{"home":"h","public_key":"k","signature":"s"}}"#,
    ] {
        assert_eq!(
            runner.call(Callback::SecretGet, unread).await.refused().0,
            "lost"
        );
    }
}

fn json_of(json: serde_json::Value) -> Value {
    value(&json.to_string())
}

/// Where the home cannot come to decide whether a credential is shown, nothing
/// was begun and nothing used up: that is a refusal, and the same number is
/// as it was. Once it is used up the same outage has failed.
#[tokio::test]
async fn an_outage_is_refused_until_a_yes_is_used_up() {
    // The teller cannot be reached at all, and at first there is no place left
    // to ask it from.
    let (home, mut worker) = home(vec![LineAnswer::Allow], FakeCustody::default()).await;
    holds_signer(&home).await;
    let (_, started, mut runner) = attached(&home, &mut worker, SIGNER, "api#go").await;
    let crowded = std::sync::Arc::new(opus::testkit::with_places(&home.opus, 0, 0));
    let mut waits = Runner::of(&crowded, &started, "run_one");
    tokio::time::pause();
    let busy = waits.call(Callback::SecretGet, &get(1, "value")).await;
    tokio::time::resume();
    assert_eq!(busy.refused().0, "unavailable");
    let mut told = Vec::new();
    for _ in 0..2 {
        let answered = runner.call(Callback::SecretGet, &get(1, "value")).await;
        told.push(answered.refused().0);
    }
    assert_eq!(told, ["failed", "spent"]);
}

/// Once its person's yes is used up nothing is a refusal any more, whoever says
/// no and why: a provider that renews the account no longer or was cut off as
/// it did, and a teller that will not show what it keeps. Its guest is told
/// where the account has to be connected again. A request that carries the
/// account is answered as any that did not go out.
#[tokio::test]
async fn whatever_comes_to_nothing_after_a_yes_has_failed() {
    let refusal = |class, reason, message| Err(Refusal::new(class, Reason::new(reason), message));
    let cut_off = || refusal(Class::Uncertain, "teller_lost", "It isn't known.");
    let sends = json!({
        "ask_no": 1, "call_id": CALL_ONE, "connection": "bearer", "headers": [],
        "method": "GET", "purpose": "fetch", "url": "https://api.service.test/items",
    });
    let (key, account, request) = (
        (Callback::SecretGet, get(1, "value")),
        (Callback::OauthToken, token(1, "github.com")),
        (Callback::AttachedFetch, sends.to_string()),
    );
    let again = "The account no longer allows this. Connect it again.";
    let absent = "This credential has no such field, or a field has to be named.";
    let unshown = "What asked for this credential isn't allowed to read it.";
    for ((callback, args), answers_so, told) in [
        (
            &account,
            vec![refusal(Class::SetupRequired, "grant_refused", again)],
            again,
        ),
        (
            &request,
            vec![refusal(Class::SetupRequired, "grant_refused", again)],
            again,
        ),
        // It is asked once more what that came to.
        (
            &account,
            vec![cut_off(), cut_off()],
            "The provider didn't finish the sign-in. Connect the account again.",
        ),
        (
            &key,
            vec![refusal(Class::InvalidArgument, "field_absent", absent)],
            absent,
        ),
        (
            &key,
            vec![refusal(Class::Forbidden, "recipient_refused", unshown)],
            unshown,
        ),
    ] {
        let mut worker = Worker::serve();
        let (hosts, custody) = (Hosts::default(), FakeCustody::default());
        let custody = answers_so.into_iter().fold(custody, FakeCustody::answers);
        let teller = custody.unkept();
        let (home, browser) =
            Home::open_with(&worker.runtime, hosts, listed(&[]), custody, teller).await;
        holds_signer(&home).await;
        let soon = home.sanctum.store().now().0 + 1_000;
        for (n, kind, name, expires_at) in [
            (5, CredentialKind::ApiKey, "service.test", None),
            (2, CredentialKind::OauthClient, "client", None),
            (7, CredentialKind::Oauth, "github.com", Some(soon)),
            (8, CredentialKind::Oauth, "gitlab.com", Some(soon)),
        ] {
            let entry = kept(EntryId::mint(1, [n; 10]), name, expires_at);
            store(&home.sanctum, home.me, kind, entry).await;
        }
        let run = home.start_as(&browser, None, SIGNER, "api#go", json!({}));
        let run = run.await.unwrap();
        let started = worker.started.recv().await.unwrap();
        let mut runner = Runner::of(&home.opus, &started, "run_one");
        runner.attach(&started).await.ok();
        assert_eq!(runner.call(*callback, args).await.refused().0, "asked");
        let RunState::Parked(card) = home.run(run).await.unwrap().state else {
            panic!("it waits at a card")
        };
        answers(&home, &browser, (card, 0), "allow_once").await;
        home.settle(card, true).await;
        match runner.call(*callback, args).await {
            Reply::Frames(frames) => {
                let (kind, message) = ("setup_required".to_owned(), told.to_owned());
                assert_eq!(frames, [Frame::Error { kind, message }]);
            }
            failed => {
                let message = json!({ "message": told }).to_string();
                assert_eq!(failed.refused(), ("failed".to_owned(), message));
            }
        }
        assert_eq!(runner.call(*callback, args).await.refused().0, "spent");
        assert_eq!(home.run(run).await.unwrap().uncertain_posts, []);
    }
}

#[tokio::test]
async fn a_run_that_was_shown_a_credential_starts_nothing_and_calls_nothing() {
    let call = r#"{"action":"call","args":{"arguments":{},"server":"notes","tool":"add"},"name":"toolserver"}"#;
    // The teller shows it, and the teller cannot be reached: from the moment
    // it was about to be shown one, the run is one that was.
    for shown in [true, false] {
        let custody = FakeCustody::default();
        let custody = if shown {
            custody.answers(sealed("it"))
        } else {
            custody
        };
        let (home, mut worker) = home(vec![LineAnswer::Allow; 4], custody).await;
        holds_signer(&home).await;
        let (_, _, mut runner) = attached(&home, &mut worker, SIGNER, "api#go").await;
        let started = asks_for("ck_1", "r:local.http:2.0.4");
        runner.call(Callback::AdmitChild, &started).await.ok();
        let answered = runner.call(Callback::SecretGet, &get(1, "value")).await;
        match answered {
            Reply::Ok(_) => assert!(shown),
            // What its person allowed is used up by then.
            answered => assert_eq!((answered.refused().0.as_str(), shown), ("failed", false)),
        }

        let another = asks_for("ck_2", "r:local.http:2.0.4");
        let child = runner.call(Callback::AdmitChild, &another).await;
        assert_eq!(guest(child), "credential_holder");
        let tool = runner.call(Callback::ToolCall, call).await;
        assert_eq!(guest(tool), "credential_holder");
        assert!(home.servers.asked().is_empty());
        // The one it had started is handed over again under its key: it was
        // asked for before anything was shown.
        runner.call(Callback::AdmitChild, &started).await.ok();
    }
}

/// A home whose Gate decides by its own rows, with a teller at its socket,
/// one credential code may see, and a run of the reagent that reads it.
pub(super) struct Shown {
    pub home: Home,
    pub teller: Teller,
    pub run: RunId,
    pub runner: Runner,
    pub browser: sanctum::Caller,
    worker: Worker,
}

/// The one credential there is.
fn key() -> EntryId {
    EntryId::mint(1, [5; 10])
}

/// A credential code may see, for the one host there is.
fn kept(entry: EntryId, name: &str, expires_at: Option<u64>) -> VaultEntry {
    VaultEntry {
        entry,
        revision: 1,
        name: name.to_owned(),
        destination: Destination {
            hosts: vec![HostPattern::parse("api.service.test").unwrap()],
            scheme: Scheme::Https,
            port: 443,
            methods: vec![Method::Get],
            paths: Vec::new(),
        },
        placement: Some(Placement::declared("authorization: Bearer {}")),
        disclosable: true,
        live: true,
        entered: 1,
        expires_at,
    }
}

/// A run of the reagent that its person lets read it.
async fn reads(
    home: &Home,
    worker: &mut Worker,
    browser: &sanctum::Caller,
    named: &str,
) -> (RunId, Runner) {
    let run = home.start_as(browser, None, SIGNER, "api#go", json!({}));
    let run = run.await.unwrap();
    let started = worker.started.recv().await.unwrap();
    let mut runner = Runner::of(&home.opus, &started, named);
    runner.attach(&started).await.ok();
    lets_read(home, browser, run, &mut runner, 1).await;
    let (fields, get) = (runner.fields(), get(1, "value"));
    let shown = runner.call_as(Callback::SecretGet, &get, fields.clone(), |_| {});
    let shown = shown.await.ok();
    assert_eq!(runner.opens(&fields, &shown).as_deref(), Some(SECRET));
    (run, runner)
}

/// Has the person of `run` let it read the credential once, as it asks to
/// at `ask_no`.
async fn lets_read(
    home: &Home,
    browser: &sanctum::Caller,
    run: RunId,
    runner: &mut Runner,
    ask_no: u64,
) {
    let card = waits(home, run, runner, ask_no).await;
    answers(home, browser, (card, 0), "allow_once").await;
    home.settle(card, true).await;
}

/// The card `run` waits at, once it asks for the credential.
async fn waits(home: &Home, run: RunId, runner: &mut Runner, ask_no: u64) -> CardId {
    let asked = runner
        .call(Callback::SecretGet, &get(ask_no, "value"))
        .await;
    assert_eq!(asked.refused().0, "asked");
    let RunState::Parked(card) = home.run(run).await.unwrap().state else {
        panic!("it waits at a card")
    };
    card
}

impl Shown {
    async fn new() -> Self {
        let (worker, teller) = (Worker::serve(), Teller::serve());
        let (hosts, custody) = (Hosts::default(), FakeCustody::default());
        let (home, browser) = Home::open_with(
            &worker.runtime,
            hosts,
            listed(&[]),
            custody,
            teller.custody(),
        )
        .await;
        Self::of(home, browser, worker, teller).await
    }

    /// The same of a home in `folder`, whose runs reach the files it keeps
    /// there.
    pub async fn within(folder: &std::path::Path) -> Self {
        let (worker, teller) = (Worker::serve(), Teller::serve());
        let (hosts, custody) = (Hosts::default(), FakeCustody::default());
        let home = Home::within_with(folder, &worker.runtime, hosts, custody, teller.custody());
        let (home, browser) = home.await;
        Self::of(home.on_its_own_files(), browser, worker, teller).await
    }

    async fn of(home: Home, browser: sanctum::Caller, mut worker: Worker, teller: Teller) -> Self {
        holds_signer(&home).await;
        let entry = kept(key(), "service.test", None);
        store(&home.sanctum, home.me, CredentialKind::ApiKey, entry).await;
        let (run, runner) = reads(&home, &mut worker, &browser, "run_one").await;
        Self {
            home,
            teller,
            run,
            runner,
            worker,
            browser,
        }
    }

    async fn says(&mut self, events: &[&str]) -> Reply {
        let args = deltas(&self.runner.attempt, events);
        self.runner.call(Callback::PushDeltas, &args).await
    }

    /// What has been written down of what it said.
    async fn said(&self) -> Vec<String> {
        let events = self.home.events(self.run).await;
        events.iter().map(json::write).collect()
    }
}

#[tokio::test]
async fn a_shown_secret_is_written_down_as_shown_and_masked_in_all_the_run_says() {
    let mut shown = Shown::new().await;
    let reader = Reader::Attempt {
        run: shown.run,
        attempt: prima::Generation::FIRST,
    };
    assert_eq!(disclosed(&shown.home.sanctum, reader).await.len(), 1);

    let ok = value(r#"["{\"ok\":true}","{\"ok\":true}"]"#);
    let inside = format!(r#"{{"text":"it is {SECRET}, keep it"}}"#);
    let said = shown.says(&[r#"{"text":"hello"}"#, &inside]).await;
    assert_eq!(said.ok(), ok);
    let written = [
        r#"{"text":"hello"}"#,
        r#"{"text":"it is [REDACTED], keep it"}"#,
    ];
    assert_eq!(shown.said().await, written);

    // In base64 too, and in what it returns.
    let encoded = prima::b64::encode(SECRET.as_bytes());
    let output = json!({ "ok": [SECRET, encoded, "the rest"] });
    let masked = json_of(json!({ "ok": ["[REDACTED]", "[REDACTED]", "the rest"] }));
    let close = closes(&shown.runner, &output);
    // What its parent's guest would be handed is what is kept.
    let closed = shown.runner.call(Callback::Complete, &close).await;
    assert_eq!(closed.ok(), masked);
    let state = shown.home.run(shown.run).await.unwrap().state;
    assert_eq!(state, RunState::Ended(RunEnd::Completed(masked)));
    // The same close again is not answered with what was posted.
    let again = shown.runner.call(Callback::Complete, &close).await;
    assert_eq!(again.refused().0, "ended");
}

/// A credential is answered once it is written down that it was shown. A run
/// that ended while the teller sealed one is answered that it ended, and is
/// handed nothing of it.
#[tokio::test]
async fn a_credential_is_answered_only_once_it_is_written_down_that_it_was_shown() {
    let mut shown = Shown::new().await;
    let (home, teller) = (&shown.home, &shown.teller);
    lets_read(home, &shown.browser, shown.run, &mut shown.runner, 2).await;
    let disclosures = || {
        teller
            .asked()
            .iter()
            .filter(|job| **job == "disclose")
            .count()
    };
    let sealed = disclosures();
    teller.keeps_back(true);
    let ends = async {
        while disclosures() == sealed {
            tokio::task::yield_now().await;
        }
        home.stop(shown.run).await;
        teller.keeps_back(false);
    };
    let value = get(2, "value");
    let asks = shown.runner.call(Callback::SecretGet, &value);
    let (answered, ()) = tokio::join!(asks, ends);
    assert_eq!(answered.refused().0, "ended");
}

/// In a home as it opens: once a run has ended, the card it waits at is
/// withdrawn and what it was shown is forgotten, with the envelope that only
/// it could still read. A run that goes on keeps all of its own.
#[tokio::test]
async fn what_a_run_that_ended_was_shown_is_forgotten() {
    let mut shown = Shown::new().await;
    let (home, browser) = (&shown.home, &shown.browser);
    let (other, mut goes_on) = reads(home, &mut shown.worker, browser, "run_two").await;
    // They were both shown what the credential was until now.
    renews(&home.sanctum, key()).await;
    let ended = waits(home, shown.run, &mut shown.runner, 2).await;
    let open = waits(home, other, &mut goes_on, 2).await;
    let kept = async || sealed_for(&home.sanctum, home.me).await;
    let both = vec![(key(), 1), (key(), 2)];
    let (envelopes, readers) = kept().await;
    assert_eq!((&envelopes, readers.len()), (&both, 2));

    home.sanctum.start();
    let (stop, hears) = home.tasks.take("sanctum.run").expect("a home hears of it");
    let hears = tokio::spawn(hears);
    let forgets = async |left: usize| {
        let patience = std::time::Duration::from_secs(10);
        let forgotten = async {
            while kept().await.1.len() != left {
                tokio::time::sleep(std::time::Duration::from_millis(2)).await;
            }
        };
        let forgotten = tokio::time::timeout(patience, forgotten).await;
        forgotten.expect("it is forgotten");
    };
    home.stop(shown.run).await;
    forgets(1).await;
    assert_eq!(card_state(&home.sanctum, ended).await, "withdrawn");
    assert_eq!(card_state(&home.sanctum, open).await, "open");
    let reader = |run| Reader::Attempt {
        run,
        attempt: prima::Generation::FIRST,
    };
    assert_eq!(disclosed(&home.sanctum, reader(shown.run)).await.len(), 0);
    assert_eq!(disclosed(&home.sanctum, reader(other)).await.len(), 1);
    assert_eq!(kept().await.0, both, "the other still reads the first");

    home.stop(other).await;
    forgets(0).await;
    assert_eq!(card_state(&home.sanctum, open).await, "withdrawn");
    assert_eq!(kept().await.0, [(key(), 2)]);
    stop.cancel();
    hears.await.unwrap();
    assert_eq!(home.sanctum.store().parked().await.unwrap(), []);
}

/// Cut anywhere, its two halves said in two calls: neither half is ever read
/// by anyone, and what was said around them is.
#[tokio::test]
async fn a_secret_cut_in_two_by_two_events_is_in_neither() {
    let mut shown = Shown::new().await;
    let mut expected = Vec::new();
    for at in [1, 7, SECRET.len() - 1] {
        let (one, other) = SECRET.split_at(at);
        let delta = |text: &str| format!(r#"{{"text":"{text}","type":"text.delta"}}"#);
        shown.says(&[&delta("so: "), &delta(one)]).await.ok();
        expected.push(delta("so: "));
        // What could be the beginning of it waits, with what follows it.
        assert_eq!(shown.said().await, expected, "cut at {at}");
        shown.says(&[r#"{"n":1}"#]).await.ok();
        assert_eq!(shown.said().await, expected, "cut at {at}");
        shown.says(&[&delta(other), &delta(". done")]).await.ok();
        let masked = delta("[REDACTED]");
        expected.extend([
            masked.clone(),
            r#"{"n":1}"#.to_owned(),
            masked.clone(),
            masked,
        ]);
        assert_eq!(shown.said().await, expected, "cut at {at}");
    }
    // What only began like it is what was said, once it is known.
    let (one, _) = SECRET.split_at(5);
    let begun = format!(r#"{{"text":"{one}"}}"#);
    shown.says(&[&begun]).await.ok();
    assert_eq!(shown.said().await, expected);
    shown.says(&[r#"{"text":"!"}"#]).await.ok();
    expected.extend([begun.clone(), r#"{"text":"!"}"#.to_owned()]);
    assert_eq!(shown.said().await, expected);

    // And so is what waits as the run closes, before its end is told.
    shown.says(&[&begun]).await.ok();
    let close = closes(&shown.runner, &json!({ "ok": null }));
    shown.runner.call(Callback::Complete, &close).await.ok();
    expected.push(begun);
    assert_eq!(shown.said().await, expected);
}

#[tokio::test]
async fn where_the_mask_cannot_be_had_nothing_is_kept() {
    let mut shown = Shown::new().await;
    shown.says(&[r#"{"text":"before"}"#]).await.ok();
    shown.teller.goes_away(true);
    let said = shown.says(&[r#"{"text":"nothing of note"}"#]).await;
    assert_eq!(said.refused().0, "unavailable");
    assert_eq!(shown.said().await, [r#"{"text":"before"}"#]);
    // What it returned is not kept either, and the run says why it ended.
    let close = closes(&shown.runner, &json!({ "ok": SECRET }));
    for _ in 0..2 {
        let (error, fields) = shown
            .runner
            .call(Callback::Complete, &close)
            .await
            .refused();
        assert_eq!(error, "failed");
        assert!(!fields.contains(SECRET));
    }
    let view = shown.home.run(shown.run).await.unwrap();
    assert!(
        matches!(&view.state, RunState::Ended(RunEnd::Failed(why)) if why.reason.as_str() == "output_unmasked"),
        "{:?}",
        view.state
    );
    assert_eq!(shown.said().await, [r#"{"text":"before"}"#]);
}

/// It is masked as it came and as it is shown: neither what nobody sees in a
/// credential, nor what was put into one, lets any of it by.
#[tokio::test]
async fn why_a_holder_failed_is_masked_as_what_it_returns_is() {
    let (one, other) = SECRET.split_at(4);
    for (away, error) in [
        (false, format!("no {SECRET}")),
        (false, format!("no {KEY_FILE}")),
        (false, format!("no {one}\u{7}{other}")),
        (false, format!("no {one}\u{1b}[0m{other}")),
        (false, format!("no {one}\u{200b}{other}")),
        (true, format!("no {SECRET}")),
    ] {
        let mut shown = Shown::new().await;
        shown.teller.goes_away(away);
        let failed = fails(&shown.runner, &error);
        let told = shown.runner.call(Callback::Fail, &failed).await.ok();
        let (answered, kept) = if away {
            ("It didn't finish.", "It didn't finish.")
        } else {
            (
                "no [REDACTED]",
                r#"It didn't finish. It reported: "no [REDACTED]""#,
            )
        };
        assert_eq!(told.as_text(), Some(answered), "{error:?}");
        let state = shown.home.run(shown.run).await.unwrap().state;
        let RunState::Ended(RunEnd::Failed(why)) = state else {
            panic!("{error:?}: {state:?}")
        };
        assert_eq!(why.message, kept, "{error:?}");
    }
    // That it ran out of time is the home's own to say, with no teller there.
    let mut shown = Shown::new().await;
    shown.teller.goes_away(true);
    let late = fails(&shown.runner, "Execution timeout after 30000ms");
    shown.runner.call(Callback::Fail, &late).await.ok();
    let state = shown.home.run(shown.run).await.unwrap().state;
    assert!(
        matches!(&state, RunState::Ended(RunEnd::Failed(why))
            if why.reason.as_str() == "run_timed_out" && why.message == "It ran out of time."),
        "{state:?}"
    );
}

/// The teller looks once at what a holder asks its person, and what it finds
/// nothing in goes to a card as it is.
#[tokio::test]
async fn what_a_holder_asks_leave_for_is_looked_at_first() {
    let mut shown = Shown::new().await;
    let masks = |shown: &Shown| {
        let asked = shown.teller.asked();
        asked.iter().filter(|it| **it == "mask").count()
    };
    // What it asked for before it held anything was looked at by nobody.
    assert_eq!(masks(&shown), 0);
    let ask = json!({
        "action": "send_it", "ask_no": 2, "operation": "PUT /k",
        "summary": "send the key",
    });
    let ask = ask.to_string();
    for looked in [1, 1] {
        // Asked again, it waits at the card it has.
        let asked = shown.runner.call(Callback::QuestionAsk, &ask).await;
        assert_eq!(asked.ok(), value(r#"{"pending":true}"#));
        assert_eq!(masks(&shown), looked);
    }
    let state = shown.home.run(shown.run).await.unwrap().state;
    assert!(matches!(state, RunState::Parked(_)));
}

/// What waits of a run goes with it, whichever way it ends.
#[tokio::test]
async fn what_waits_of_a_run_that_ended_is_said_by_nobody() {
    let mut shown = Shown::new().await;
    let (one, other) = SECRET.split_at(4);
    shown.says(&[&format!(r#"{{"text":"{one}"}}"#)]).await.ok();
    shown.home.stop(shown.run).await;
    let late = shown.says(&[&format!(r#"{{"text":"{other}"}}"#)]).await;
    assert_eq!(late.refused().0, "ended");
    assert_eq!(shown.said().await, Vec::<String>::new());
}

/// A card that a scripted line raised is settled by the record a home owes.
#[tokio::test]
async fn a_secret_its_person_denies_is_not_shown() {
    let denied = prima::Refusal::new(Class::Forbidden, prima::Reason::new("line_denied"), "No.");
    let lines = vec![
        LineAnswer::Ask(card()),
        LineAnswer::Refuse(denied),
        LineAnswer::Allow,
    ];
    let (home, mut worker) = home(lines, FakeCustody::default()).await;
    holds_signer(&home).await;
    let (_, _, mut runner) = attached(&home, &mut worker, SIGNER, "api#go").await;
    runner
        .call(Callback::SecretGet, &get(1, "value"))
        .await
        .refused();
    settle(&home.sanctum, home.me, card(), false).await;
    home.settle(card(), false).await;
    for _ in 0..2 {
        let no = runner.call(Callback::SecretGet, &get(1, "value")).await;
        assert_eq!(no.refused().0, "line_denied");
    }
    // It holds nothing, and says and does what any run does.
    assert!(home.custody.asked().is_empty());
    let started = asks_for("ck_1", "r:local.http:2.0.4");
    runner.call(Callback::AdmitChild, &started).await.ok();
}
