// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A run of each shipped reagent as its two ends of a Locus see it: the
//! worker service the home starts it on, and the runner that calls back.

mod support;

use std::net::IpAddr;

use opus::testkit::Hosts;
use opus::{RunEnd, RunState};
use prima::dest::{HostPattern, Method, Scheme};
use prima::locus::host_api::{Callback, Frame};
use prima::teller::{Answer, Job, Placement};
use prima::{CardId, Class};
use sanctum::testing::{FakeCustody, LineAnswer};
use serde_json::json;
use support::{BOOT, Home, Reply, Runner, SERVICE, Started, Worker, public, report, value};

const HTTP: &str = "r:local.http";
const OPENAI: &str = "r:local.openai";
const NOWHERE: &str = "http://127.0.0.1:1";

fn card() -> CardId {
    CardId::mint(1, [9; 10])
}

/// A home whose guarded calls go as `lines` say, with the hosts a test
/// names, and the worker service it starts runs on.
async fn home(lines: Vec<LineAnswer>, custody: FakeCustody) -> (Home, Worker) {
    let worker = Worker::serve().await;
    let hosts = Hosts::default()
        .at("page.test", "10.1.2.3".parse().unwrap())
        .at("unlisted.test", "10.1.2.4".parse().unwrap())
        .at("metadata.test", "169.254.169.254".parse().unwrap())
        .at("loopback.test", "127.0.0.1".parse().unwrap())
        .at("api.openai.com", public())
        .at("example.com", public());
    let private = ["page.test", "loopback.test", "metadata.test"];
    let home = Home::open(&worker.url, NOWHERE, lines, hosts, &private, custody).await;
    (home, worker)
}

/// A run of `entry`, started and attached by a runner.
async fn attached(
    home: &Home,
    worker: &mut Worker,
    entry: &str,
    function: &str,
) -> (prima::RunId, Started, Runner) {
    let run = home.start(entry, function, json!({})).await;
    let started = worker.started.recv().await.unwrap();
    let mut runner = Runner::of(&home.opus, &started, "run_one");
    assert_eq!(runner.attach(&started).await, Reply::Ok(value("{}")));
    (run, started, runner)
}

fn pin(ask_no: u64, url: &str) -> String {
    format!(r#"{{"ask_no":{ask_no},"purpose":"fetch","url":"{url}"}}"#)
}

#[tokio::test]
async fn a_run_is_given_to_the_worker_service_as_one_attempt_of_one_reagent() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    let input = json!({ "url": "https://example.com/" });
    let run = home.start(HTTP, "api#fetch", input).await;
    let started = worker.started.recv().await.unwrap();
    let assignment = &started.assignment;
    let store = home.sanctum.store();
    let home_id = store.home();

    // Every id is this home's, and the attempt is the run's first.
    assert_eq!(assignment.attempt.execution_id, format!("{home_id}/{run}"));
    assert_eq!(assignment.attempt.attempt, format!("{home_id}/{run}.1"));
    assert_eq!(assignment.attempt.fence, 1);
    assert_eq!(assignment.attempt.generation, store.generation().get());
    assert_eq!(assignment.attempt.service, SERVICE);
    assert_eq!(assignment.boot, BOOT);
    assert_eq!(assignment.member, store.activation().to_string());
    assert_eq!(assignment.host_url.as_deref(), Some(NOWHERE));
    assert_eq!(
        assignment.root_execution_id,
        assignment.attempt.execution_id
    );
    assert_eq!(assignment.timeout_ms, 30_000);
    assert_eq!(assignment.reagent.reference, "r:local.http:2.0.4");
    assert!(assignment.reagent.declared_needs.is_empty());
    // The call document is what its digest is of.
    assert_eq!(
        started.input,
        r#"{"args":{"url":"https://example.com/"},"function":"api#fetch"}"#
    );
    // It is held to its manifest's own limits and egress.
    let authority = prima::locus::authority::Authority::read(&assignment.authority).unwrap();
    assert_eq!(authority.node.as_deref(), Some("r:local.http"));
    assert_eq!(authority.limits.rate_requests, 60);
    assert_eq!(authority.egress.domains, ["*"]);

    // It is its person's, running, and nobody else's.
    let view = home.run(run).await.unwrap();
    assert_eq!(view.state, RunState::Running);
    assert_eq!(view.entry.to_string(), "r:local.http:2.0.4");
    assert_eq!(view.function, "api#fetch");
    let other = sanctum::testing::people().seated[1];
    assert_eq!(home.run_of(other, run).await, None);
    assert!(home.holds(run).await);
}

#[tokio::test]
async fn a_run_asked_for_again_under_its_key_is_the_one_that_was_started() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    let start = |key| home.start_keyed(Some(key), HTTP, "api#fetch", json!({}));
    let first = start("k1").await.unwrap();
    assert_eq!(start("k1").await.unwrap(), first);
    assert_ne!(start("k2").await.unwrap(), first);
    // Two were started, and the worker service was given two.
    for _ in 0..2 {
        worker.started.recv().await.unwrap();
    }
    assert!(worker.started.try_recv().is_err());

    // What is no object is no function's arguments, and an entry nobody
    // holds starts nothing.
    for (entry, input) in [(HTTP, json!([1])), ("r:local.gone", json!({}))] {
        let refused = home.start_keyed(None, entry, "api#fetch", input).await;
        let class = refused.unwrap_err().class();
        assert!(matches!(class, Class::InvalidArgument | Class::NotFound));
    }
    assert!(worker.started.try_recv().is_err());
}

#[tokio::test]
async fn a_home_without_a_locus_refuses_to_run_and_one_whose_locus_is_gone_ends_the_run() {
    // Nothing listens where its worker service should be.
    let hosts = Hosts::default();
    let gone = Home::open(NOWHERE, NOWHERE, vec![], hosts, &[], FakeCustody::default()).await;
    let run = gone.start(HTTP, "api#fetch", json!({})).await;
    let ended = gone.run(run).await.unwrap().state;
    assert!(
        matches!(ended, RunState::Ended(RunEnd::Failed(why)) if why.class == Class::Unavailable)
    );
    assert!(!gone.holds(run).await);
}

#[tokio::test]
async fn the_web_reagent_s_request_waits_at_its_address_card_and_is_pinned_once_allowed() {
    let lines = vec![LineAnswer::Ask(card()), LineAnswer::Allow];
    let (home, mut worker) = home(lines, FakeCustody::default()).await;
    let (run, started, mut runner) = attached(&home, &mut worker, HTTP, "api#fetch").await;

    // The runner renews its lease and takes the bytes it was assigned.
    let renewed = runner
        .call(
            Callback::Renew,
            &format!(r#"{{"attempts":["{}","other"]}}"#, runner.attempt.attempt),
        )
        .await
        .ok();
    assert!(
        renewed
            .get(&runner.attempt.attempt)
            .unwrap()
            .get("lease_until")
            .is_some()
    );
    assert_eq!(renewed.get("other").unwrap().as_text(), Some("lost"));
    let digest = started.assignment.reagent.digest;
    let bytes = runner
        .call(
            Callback::FetchArtifact,
            &format!(r#"{{"digest":"{digest}"}}"#),
        )
        .await
        .ok();
    let bytes = prima::b64::decode(bytes.as_text().unwrap()).unwrap();
    let shipped = std::fs::read(support::seed().join("entries/local/r/http/2.0.4/reagent.wasm"));
    assert_eq!(bytes, shipped.unwrap());
    let rate = r#"{"bucket":"http:r:local.http:2.0.4"}"#;
    assert_eq!(
        runner.call(Callback::TakeRate, rate).await.ok(),
        value("true")
    );

    // Its request carries no credential: the card is of the address.
    let url = "http://page.test:8080/weather?city=Paris";
    let asked = runner
        .call(Callback::EgressPin, &pin(1, url))
        .await
        .refused();
    assert_eq!(asked, ("asked".to_owned(), r#"{"ask_no":1}"#.to_owned()));
    assert_eq!(home.run(run).await.unwrap().state, RunState::Parked(card()));
    // Asked again while the card waits, it is asked nothing new.
    let again = runner
        .call(Callback::EgressPin, &pin(1, url))
        .await
        .refused();
    assert_eq!(again.0, "asked");
    let wait = |ms: u64| format!(r#"{{"ask_no":1,"max_wait_ms":{ms}}}"#);
    let waited = runner.call(Callback::QuestionWait, &wait(20)).await.ok();
    assert_eq!(waited, value(r#"{"pending":true}"#));

    // The person allows it while the runner waits.
    let long = wait(20_000);
    let (waited, ()) = tokio::join!(
        runner.call(Callback::QuestionWait, &long),
        home.settle(card(), true)
    );
    assert_eq!(waited.ok(), value(r#"{"answer":"allowed"}"#));
    assert_eq!(home.run(run).await.unwrap().state, RunState::Running);

    // The call made again is pinned to the address the operator listed.
    let pinned = runner.call(Callback::EgressPin, &pin(1, url)).await.ok();
    let member = |name: &str| pinned.get(name).unwrap().clone();
    assert_eq!(member("ip"), value(r#""10.1.2.3""#));
    assert_eq!(
        (member("port"), member("family")),
        (value("8080"), value("4"))
    );
    assert_eq!(
        (member("scheme"), member("host")),
        (value(r#""http""#), value(r#""page.test""#))
    );
    assert_eq!(member("ask_no"), value("1"));
    // A lost answer asked again is the same pin, and another URL is not
    // this number's.
    assert_eq!(
        runner.call(Callback::EgressPin, &pin(1, url)).await.ok(),
        pinned
    );
    let other = runner
        .call(Callback::EgressPin, &pin(1, "http://page.test:8080/other"))
        .await;
    assert_eq!(other.refused().0, "call_mismatch");
    // The keeper asks once more as it connects, which spends the number.
    let recheck = format!(r#"{{"ask_no":1,"purpose":"fetch","recheck":true,"url":"{url}"}}"#);
    let rechecked = runner.call(Callback::EgressPin, &recheck).await.ok();
    assert_eq!(rechecked.get("ip"), pinned.get("ip"));
    assert_ne!(rechecked.get("id"), pinned.get("id"));
    assert_eq!(
        runner.call(Callback::EgressPin, &recheck).await.refused().0,
        "spent"
    );

    // A redirect stays where its request went.
    let from = rechecked.get("id").unwrap().as_text().unwrap();
    let hop =
        |url: &str| format!(r#"{{"ask_no":2,"from":"{from}","purpose":"redirect","url":"{url}"}}"#);
    let elsewhere = runner
        .call(Callback::EgressPin, &hop("http://example.com/"))
        .await;
    assert_eq!(elsewhere.refused().0, "redirect_credentials");

    // What it says is its events, in order, and what it returns is its end.
    let deltas = format!(
        r#"{{"deltas":[{{"attempt":"{0}","event":"{{\"n\":1}}","execution_id":"{1}","fence":1}},
        {{"attempt":"{0}","event":"not json","execution_id":"{1}","fence":1}}]}}"#,
        runner.attempt.attempt, runner.attempt.execution_id
    );
    let replies = runner.call(Callback::PushDeltas, &deltas).await.ok();
    let replies: Vec<_> = replies
        .as_list()
        .unwrap()
        .iter()
        .map(|reply| reply.as_text().unwrap())
        .collect();
    assert_eq!(replies[0], r#"{"ok":true}"#);
    assert_eq!(
        replies[1],
        r#"{"error":{"message":"The event is not JSON.","type":"dispatch_error"}}"#
    );
    assert_eq!(home.events(run).await, [value(r#"{"n":1}"#)]);

    assert!(home.holds(run).await);
    let outcome = format!(
        r#"{{"outcome":{{"attempt":"{}","execution_id":"{}","fence":1,"output":{{"ok":{{"status":200}}}},
        "status":"completed","uncertain":[]}}}}"#,
        runner.attempt.attempt, runner.attempt.execution_id
    );
    let output = value(r#"{"ok":{"status":200}}"#);
    assert_eq!(runner.call(Callback::Complete, &outcome).await.ok(), output);
    let ended = home.run(run).await.unwrap().state;
    assert_eq!(ended, RunState::Ended(RunEnd::Completed(output)));
    // Nothing more is its attempt's, and no caller is believed to be it.
    assert!(!home.holds(run).await);
    assert_eq!(
        runner.call(Callback::TakeRate, rate).await.refused().0,
        "ended"
    );
}

#[tokio::test]
async fn an_address_no_request_may_reach_is_refused_whatever_anyone_allowed() {
    let (home, mut worker) = home(vec![LineAnswer::Allow; 8], FakeCustody::default()).await;
    let (_, _, mut runner) = attached(&home, &mut worker, HTTP, "api#fetch").await;
    for (ask_no, url, refused) in [
        // The operator listed these two, and it changes nothing.
        (1, "http://loopback.test/", "denied"),
        (2, "http://metadata.test/latest", "metadata"),
        (3, "http://169.254.169.254/latest", "metadata"),
        // A private address of a host the operator did not list.
        (4, "http://unlisted.test/", "denied"),
        (5, "http://10.0.0.5/admin", "denied"),
        (6, "http://[::1]:8080/", "denied"),
        (7, "https://nothing.invalid/", "resolution"),
    ] {
        let answer = runner.call(Callback::EgressPin, &pin(ask_no, url)).await;
        assert_eq!(answer.refused().0, refused, "{url}");
    }
    // A public address needs nobody's list.
    let pinned = runner
        .call(Callback::EgressPin, &pin(8, "https://example.com/"))
        .await
        .ok();
    assert_eq!(
        pinned.get("ip").unwrap().as_text(),
        Some(public().to_string().as_str())
    );
    assert_eq!(pinned.get("port").unwrap(), &value("443"));
    let unread = runner.call(
        Callback::EgressPin,
        r#"{"ask_no":9,"purpose":"fetch","url":"ftp://x/"}"#,
    );
    assert_eq!(unread.await.refused().0, "malformed");
}

#[tokio::test]
async fn a_request_its_person_denies_is_not_pinned() {
    let lines = vec![
        LineAnswer::Ask(card()),
        LineAnswer::Refuse(prima::Refusal::new(
            Class::Forbidden,
            prima::Reason::new("line_denied"),
            "No.",
        )),
    ];
    let (home, mut worker) = home(lines, FakeCustody::default()).await;
    let (_, _, mut runner) = attached(&home, &mut worker, HTTP, "api#fetch").await;
    let url = "https://example.com/";
    assert_eq!(
        runner
            .call(Callback::EgressPin, &pin(1, url))
            .await
            .refused()
            .0,
        "asked"
    );
    home.settle(card(), false).await;
    let wait = r#"{"ask_no":1,"max_wait_ms":20000}"#;
    let waited = runner.call(Callback::QuestionWait, wait).await.ok();
    assert_eq!(waited, value(r#"{"answer":"denied"}"#));
    for _ in 0..2 {
        let denied = runner
            .call(Callback::EgressPin, &pin(1, url))
            .await
            .refused();
        assert_eq!(
            denied,
            ("line_denied".to_owned(), r#"{"ask_no":1}"#.to_owned())
        );
    }
}

fn models(ask_no: u64, call_id: &str, more: &str) -> String {
    format!(
        r#"{{"ask_no":{ask_no},"call_id":"{call_id}","connection":"api_key",
        "headers":[["content-type","application/json"]{more}],"method":"GET","purpose":"fetch",
        "url":"https://api.openai.com/v1/models"}}"#
    )
}

const CALL_ONE: &str = "ICEiIyQlJicoKSorLC0uLw";
const CALL_TWO: &str = "MDEyMzQ1Njc4OTo7PD0-Pw";

#[tokio::test]
async fn the_model_reagent_s_request_waits_at_its_credential_card_and_is_sent_with_the_key_attached()
 {
    let listing = br#"{"data":[{"id":"gpt-5.2"}]}"#.to_vec();
    let head = Answer::Head {
        status: 200,
        headers: vec![("content-type".to_owned(), "application/json".to_owned())],
    };
    let custody = FakeCustody::default().answers_with(Ok(head), vec![listing.clone()]);
    let lines = vec![LineAnswer::Ask(card()), LineAnswer::Allow];
    let (home, mut worker) = home(lines, custody).await;
    let function = "model:chat/chat@1.0.0#models";
    let (run, started, mut runner) = attached(&home, &mut worker, OPENAI, function).await;
    assert_eq!(started.assignment.reagent.declared_needs, ["api_key"]);
    assert_eq!(started.assignment.timeout_ms, 180_000);

    // What is refused by its shape is refused before anyone is asked.
    let with_key = models(1, CALL_ONE, r#",["Authorization","Bearer mine"]"#);
    let (error, fields) = runner
        .call(Callback::AttachedFetch, &with_key)
        .await
        .refused();
    assert_eq!(error, "guest_error");
    assert!(fields.contains("credential_header_refused") && fields.contains(CALL_ONE));
    let elsewhere = models(1, CALL_ONE, "").replace("api.openai.com", "example.com");
    let (_, fields) = runner
        .call(Callback::AttachedFetch, &elsewhere)
        .await
        .refused();
    assert!(fields.contains("domain_blocked"));
    let undeclared = models(1, CALL_ONE, "").replace("api_key", "other_key");
    let (_, fields) = runner
        .call(Callback::AttachedFetch, &undeclared)
        .await
        .refused();
    assert!(fields.contains("connection_not_granted"));
    assert!(home.custody.asked().is_empty());

    // The card is of the credential at its address, and names the call.
    let asked = runner
        .call(Callback::AttachedFetch, &models(1, CALL_ONE, ""))
        .await;
    let asked = asked.refused();
    assert_eq!(asked.0, "asked");
    assert_eq!(asked.1, format!(r#"{{"ask_no":1,"call_id":"{CALL_ONE}"}}"#));
    assert_eq!(home.run(run).await.unwrap().state, RunState::Parked(card()));
    home.settle(card(), true).await;
    let wait = r#"{"ask_no":1,"max_wait_ms":20000}"#;
    let waited = runner.call(Callback::QuestionWait, wait).await.ok();
    assert_eq!(waited, value(r#"{"answer":"allowed"}"#));

    // Made again under a new call id, it is sent and answered in frames.
    let answered = runner
        .call(Callback::AttachedFetch, &models(1, CALL_TWO, ""))
        .await;
    let Reply::Frames(frames) = answered else {
        panic!("answered {answered:?}")
    };
    let head = Frame::Head {
        status: 200,
        headers: vec![("content-type".to_owned(), "application/json".to_owned())],
    };
    assert_eq!(frames, [head, Frame::Chunk(listing), Frame::End]);

    // The teller was handed the request, the pinned address and where the
    // key goes: the home never held the key.
    let asked: [(Job, Vec<u8>); 1] = home.custody.asked().try_into().ok().unwrap();
    let [
        (
            Job::Send {
                binding,
                head,
                address,
                placement,
                limits,
                ..
            },
            body,
        ),
    ] = asked
    else {
        panic!("one request is sent")
    };
    assert_eq!(head.method, Method::Get);
    assert_eq!(head.url, "https://api.openai.com/v1/models");
    assert_eq!(
        head.headers,
        [("content-type".to_owned(), "application/json".to_owned())]
    );
    assert!(body.is_empty());
    assert_eq!(address, std::net::SocketAddr::new(public(), 443));
    let Placement::Header { name, template } = placement else {
        panic!("placed in a header")
    };
    assert_eq!(
        (name.as_str(), template.halves()),
        ("Authorization", ("Bearer ", ""))
    );
    assert_eq!(limits.timeout_ms, 180_000);
    assert_eq!(limits.response_bytes, 5 * 1024 * 1024);
    let destination = &binding.destination;
    assert_eq!(
        destination.hosts,
        [HostPattern::Exact("api.openai.com".to_owned())]
    );
    assert_eq!((destination.scheme, destination.port), (Scheme::Https, 443));
    assert_eq!(destination.methods, [Method::Get, Method::Post]);

    // The permission was for that one request.
    let spent = runner
        .call(Callback::AttachedFetch, &models(1, CALL_ONE, ""))
        .await;
    assert_eq!(spent.refused().0, "spent");
    // The key is attached and never read.
    let secret = runner.call(
        Callback::SecretGet,
        r#"{"ask_no":2,"field":"OPENAI_API_KEY"}"#,
    );
    assert!(secret.await.refused().1.contains("disclosure_refused"));
    assert_eq!(home.custody.asked().len(), 1);
}

#[tokio::test]
async fn a_request_the_teller_does_not_send_is_answered_as_one_error_frame() {
    // No answer is scripted: the teller cannot be reached.
    let (home, mut worker) = home(vec![LineAnswer::Allow], FakeCustody::default()).await;
    let function = "model:chat/chat@1.0.0#models";
    let (_, _, mut runner) = attached(&home, &mut worker, OPENAI, function).await;
    let answered = runner
        .call(Callback::AttachedFetch, &models(1, CALL_ONE, ""))
        .await;
    let Reply::Frames(frames) = answered else {
        panic!("answered {answered:?}")
    };
    let [Frame::Error { kind, .. }] = frames.as_slice() else {
        panic!("one error frame: {frames:?}")
    };
    assert_eq!(kind, "request_failed");
}

#[tokio::test]
async fn a_call_is_its_attempt_s_only_under_its_keys_its_opening_and_its_runner() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    let run = home.start(HTTP, "api#fetch", json!({})).await;
    let started = worker.started.recv().await.unwrap();
    let mut runner = Runner::of(&home.opus, &started, "run_one");
    let rate = r#"{"bucket":"b"}"#;

    // Before it has attached, nothing is its runner's.
    assert_eq!(
        runner.call(Callback::TakeRate, rate).await.refused().0,
        "lost"
    );
    // An assignment of another attempt claims nothing.
    let forged = format!(r#"{{"assignment":"{}x"}}"#, started.token);
    assert_eq!(
        runner.call(Callback::Attach, &forged).await.refused().0,
        "malformed"
    );
    assert_eq!(runner.attach(&started).await, Reply::Ok(value("{}")));
    assert_eq!(runner.attach(&started).await, Reply::Ok(value("{}")));
    // Another runner with the same keys does not take it over.
    let mut second = Runner::of(&home.opus, &started, "run_two");
    assert_eq!(second.attach(&started).await.refused().0, "replayed");
    assert_eq!(
        second.call(Callback::TakeRate, rate).await.refused().0,
        "lost"
    );

    // Each refusal before the body is read is said in the clear, and ends
    // the connection it came on.
    let fields = |runner: &Runner, nonce: &str| prima::locus::host_api::CallFields {
        attempt: runner.attempt.clone(),
        boot: runner.boot.clone(),
        runner: runner.runner.clone(),
        member: runner.member.clone(),
        ts: support::now_ms(),
        nonce: nonce.to_owned(),
    };
    let plain = |error: &str| Reply::Plain(401, format!(r#"{{"v":4,"error":"{error}"}}"#));
    let mut other_member = fields(&runner, "n1");
    other_member.member = "another-opening".to_owned();
    let mut other_generation = fields(&runner, "n2");
    other_generation.attempt.generation += 1;
    let mut late = fields(&runner, "n3");
    late.ts -= 31_000;
    for (spoiled, error) in [
        (other_member, "member_mismatch"),
        // Its keys are another attempt's: the header does not verify.
        (other_generation, "bad_mac"),
        (late, "outside_window"),
    ] {
        let mut runner = Runner::of(&home.opus, &started, "run_one");
        let answered = runner.call_as(Callback::TakeRate, rate, spoiled, |_| {});
        assert_eq!(answered.await, plain(error));
    }
    let mut again = Runner::of(&home.opus, &started, "run_one");
    let once = fields(&again, "n4");
    let answered = again
        .call_as(Callback::TakeRate, rate, once.clone(), |_| {})
        .await;
    assert_eq!(answered.ok(), value("true"));
    let answered = again.call_as(Callback::TakeRate, rate, once, |_| {});
    assert_eq!(answered.await, plain("replayed"));
    let mut changed = Runner::of(&home.opus, &started, "run_one");
    let spoil = |sealed: &mut String| sealed.push('A');
    let answered = changed.call_as(Callback::TakeRate, rate, fields(&changed, "n5"), spoil);
    assert_eq!(answered.await, plain("bad_mac"));

    // A body that names another operation than its route is refused under
    // its own keys.
    let mut runner = Runner::of(&home.opus, &started, "run_one");
    let storage = runner.call(
        Callback::Storage,
        r#"{"action":"read","ask_no":1,"path":"a"}"#,
    );
    assert!(storage.await.refused().1.contains("storage_denied"));

    // Its worker service reports that the runner is gone: the run ends.
    let exited = format!(
        r#"{{"attempts":["{}"],"member":"{}","runner":"run_one"}}"#,
        runner.attempt.attempt, runner.member
    );
    let answered = report(&home.opus, Callback::RunnerExited, &exited).await;
    assert_eq!(answered, (200, r#"{"v":4,"ok":true}"#.to_owned()));
    let ended = home.run(run).await.unwrap().state;
    assert!(
        matches!(ended, RunState::Ended(RunEnd::Failed(why)) if why.reason.as_str() == "runner_exited")
    );
    assert_eq!(
        runner.call(Callback::TakeRate, rate).await.refused().0,
        "ended"
    );
    // A report for another opening is refused.
    let elsewhere = exited.replace(&runner.member, "another-opening");
    let answered = report(&home.opus, Callback::RunnerExited, &elsewhere).await;
    assert_eq!(answered.1, r#"{"v":4,"error":"member_mismatch"}"#);
}

#[tokio::test]
async fn a_run_s_rate_is_its_manifest_s() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    let (_, _, mut runner) = attached(&home, &mut worker, HTTP, "api#fetch").await;
    let rate = r#"{"bucket":"http"}"#;
    for _ in 0..60 {
        assert_eq!(
            runner.call(Callback::TakeRate, rate).await.ok(),
            value("true")
        );
    }
    let spent = runner.call(Callback::TakeRate, rate).await.refused();
    assert!(spent.1.contains("rate_limited"));
    // Another bucket is another count.
    let other = runner
        .call(Callback::TakeRate, r#"{"bucket":"other"}"#)
        .await;
    assert_eq!(other.ok(), value("true"));
    let _: IpAddr = public();
}
