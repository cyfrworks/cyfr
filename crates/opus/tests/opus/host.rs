// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A run of each shipped reagent as its two ends of a Locus see it: the
//! runtime the home starts it on, and the runner that calls back.

#[path = "host/aloud.rs"]
mod aloud;
#[path = "host/attached_fetch.rs"]
mod attached_fetch;
#[path = "host/cards.rs"]
mod cards;
#[path = "host/children.rs"]
mod children;
#[path = "host/crash.rs"]
mod crash;
#[path = "host/defaults.rs"]
mod defaults;
#[path = "host/ends.rs"]
mod ends;
#[path = "host/events.rs"]
mod events;
#[path = "host/places.rs"]
mod places;
#[path = "host/questions.rs"]
mod questions;
#[path = "host/returned.rs"]
mod returned;
#[path = "host/secrets.rs"]
mod secrets;
#[path = "host/shares.rs"]
mod shares;
#[path = "host/storage.rs"]
mod storage;
#[path = "host/stream.rs"]
mod stream;
#[path = "host/tools.rs"]
mod tools;
#[path = "host/vectors.rs"]
mod vectors;

use std::net::IpAddr;

use opus::testkit::Hosts;
use opus::{RunEnd, RunState};
use prima::dest::{HostPattern, Method, Scheme};
use prima::json::MAX_DEPTH;
use prima::locus::host_api::{Callback, Frame};
use prima::placement::Placement;
use prima::teller::{Answer, Job};
use prima::{CardId, Class};
use sanctum::testing::{FakeCustody, LineAnswer};
use serde_json::json;

use crate::support::{
    BOOT, Home, Reply, Runner, Runtime, SERVICE, Started, Worker, asks, listed, public, report,
    value,
};

const HTTP: &str = "r:local.http";
const OPENAI: &str = "r:local.openai";

fn card() -> CardId {
    CardId::mint(1, [9; 10])
}

/// A home whose guarded calls go as `lines` say, with the hosts a test
/// names, and the worker service it starts runs on.
async fn home(lines: Vec<LineAnswer>, custody: FakeCustody) -> (Home, Worker) {
    let mut worker = Worker::serve();
    let home = beside(&mut worker, lines, custody).await;
    (home, worker)
}

/// Another opening on the same worker service, with the same hosts.
async fn beside(worker: &mut Worker, lines: Vec<LineAnswer>, custody: FakeCustody) -> Home {
    let hosts = Hosts::default()
        .at("page.test", "10.1.2.3".parse().unwrap())
        .at("unlisted.test", "10.1.2.4".parse().unwrap())
        .at("metadata.test", "169.254.169.254".parse().unwrap())
        .at("loopback.test", "127.0.0.1".parse().unwrap())
        .at("api.openai.com", public())
        .at("example.com", public());
    let private = ["page.test", "loopback.test", "metadata.test"];
    Home::open(&worker.runtime, lines, hosts, listed(&private), custody).await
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

    // It is its person's, given out, and nobody else's.
    let view = home.run(run).await.unwrap();
    assert_eq!(view.state, RunState::Admitted);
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

/// Its runner reads a document so deep and no deeper, and what a run is given
/// is one with its arguments in it.
#[tokio::test]
async fn a_run_is_given_nothing_deeper_than_its_runner_reads() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    let start = |levels: usize| {
        let input = (1..levels).fold(json!({}), |within, _| json!({ "a": within }));
        home.start_keyed(None, HTTP, "api#fetch", input)
    };
    let refused = start(MAX_DEPTH).await.unwrap_err();
    assert_eq!(refused.class(), Class::InvalidArgument);
    assert_eq!(refused.refusal().reason.as_str(), "input_too_large");
    assert!(worker.started.try_recv().is_err());

    start(MAX_DEPTH - 1).await.unwrap();
    let given = worker.started.recv().await.unwrap().input;
    let read = prima::json::read(given.as_bytes()).unwrap();
    assert_eq!(read.depth(), MAX_DEPTH);
}

#[tokio::test]
async fn a_run_ended_by_its_key_is_ended_whether_or_not_it_was_given_out() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    let ends = async |key: &'static str| {
        let (opus, me, athanor) = (home.opus.clone(), home.me, home.athanor);
        let ended = home.sanctum.store().write(arca::Lane::Normal, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            opus.runs().end_by_key(&tx.athanor(&grant), me, key)
        });
        ended.await.unwrap();
    };
    let mut told = home.sanctum.store().signal(opus::RUN_ENDED);
    let first = home.start_keyed(Some("k1"), HTTP, "api#fetch", json!({}));
    let first = first.await.unwrap();
    worker.started.recv().await.unwrap();
    ends("k2").await;
    assert_eq!(home.run(first).await.unwrap().state, RunState::Admitted);
    assert!(!told.has_changed().unwrap());
    ends("k1").await;
    let stopped = RunState::Ended(RunEnd::Stopped);
    assert_eq!(home.run(first).await.unwrap().state, stopped);
    assert!(told.has_changed().unwrap());
    told.mark_unchanged();

    // A text that begins as another does is another, whatever it goes on with.
    let mut others = Vec::new();
    for key in ["k3/7", "k30", "k3/7/x"] {
        let run = home.start_keyed(Some(key), HTTP, "api#fetch", json!({}));
        others.push(run.await.unwrap());
        worker.started.recv().await.unwrap();
    }
    ends("k3").await;
    for run in &others {
        assert_eq!(home.run(*run).await.unwrap().state, RunState::Admitted);
    }
    ends("k3/7").await;
    assert_eq!(home.run(others[0]).await.unwrap().state, stopped);
    assert_eq!(home.run(others[2]).await.unwrap().state, RunState::Admitted);
    told.mark_unchanged();

    // One whose start has committed, and which no worker service has yet: the
    // home is off its Locus for the while.
    worker.runtime.holds_dials();
    worker.runtime.hangs_up();
    worker.runtime.is_dialed().await;
    let mut starts = home.sanctum.store().signal(opus::RUN_STARTED);
    let starting = home.start_keyed(Some("k2"), HTTP, "api#fetch", json!({}));
    let mut starting = Box::pin(starting);
    tokio::select! {
        biased;
        _ = &mut starting => panic!("it was given out"),
        started = starts.changed() => started.unwrap(),
    }
    ends("k2").await;
    worker.runtime.lets_dials_go();
    let second = starting.await.unwrap();
    assert_eq!(home.run(second).await.unwrap().state, stopped);
    assert!(worker.started.try_recv().is_err());
}

#[tokio::test]
async fn a_home_without_a_locus_refuses_to_run_and_one_whose_locus_is_gone_ends_the_run() {
    // Nothing listens where its worker service should be.
    let hosts = Hosts::default();
    let gone = Home::open(
        &Runtime::nowhere(),
        vec![],
        hosts,
        listed(&[]),
        FakeCustody::default(),
    )
    .await;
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
    let shipped =
        std::fs::read(crate::support::seed().join("entries/local/r/http/2.0.4/reagent.wasm"));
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
    // It is the pin that was approved, and its host was looked up once.
    assert_eq!(rechecked, pinned);
    assert_eq!(home.hosts.looked_up(), ["page.test"]);
    let spent = runner.call(Callback::EgressPin, &recheck).await;
    assert_eq!(spent.refused().0, "spent");
    assert_eq!(home.hosts.looked_up(), ["page.test"]);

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
    let (run, _, mut runner) = attached(&home, &mut worker, HTTP, "api#fetch").await;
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
    // Whoever watches the run is told of each, also where its name led there.
    // One with no address at all was refused by nobody.
    let told = value(r#"{"denied":"private_ip_blocked"}"#);
    assert_eq!(home.events(run).await, vec![told; 6]);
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

/// Nobody is asked about a request that is refused all the same, where that is
/// known before anything is looked up. Of a name it is not, and its person is
/// asked first.
#[tokio::test]
async fn nobody_is_asked_about_an_address_that_is_refused_as_it_is_written() {
    let lines = vec![LineAnswer::Ask(card())];
    let (home, mut worker) = home(lines, FakeCustody::default()).await;
    let (run, _, mut runner) = attached(&home, &mut worker, HTTP, "api#fetch").await;
    for (ask_no, url, refused) in [
        (1, "http://localhost:11434/", "denied"),
        (2, "http://LOCALHOST./", "denied"),
        (3, "http://api.localhost/", "denied"),
        (4, "http://127.0.0.1/", "denied"),
        (5, "http://192.168.1.1/", "denied"),
        (6, "http://[::1]:8080/", "denied"),
        (7, "http://169.254.169.254/latest", "metadata"),
        (8, "http://127.1/", "denied"),
        (9, "http://2130706433/", "denied"),
        (10, "http://0x7f000001/", "denied"),
        (11, "http://192.168.257/", "denied"),
        (12, "http://unlisted.test/", "asked"),
    ] {
        let answer = runner.call(Callback::EgressPin, &pin(ask_no, url)).await;
        assert_eq!(answer.refused().0, refused, "{url}");
    }
    // Whoever watches the run is told of each, and each is one of its rate.
    let told = value(r#"{"denied":"private_ip_blocked"}"#);
    assert_eq!(home.events(run).await, vec![told; 11]);
    let rate = r#"{"bucket":"http:r:local.http:2.0.4"}"#;
    for _ in 11..60 {
        let taken = runner.call(Callback::TakeRate, rate).await;
        assert_eq!(taken.ok(), value("true"));
    }
    let spent = runner.call(Callback::TakeRate, rate).await.refused();
    assert!(spent.1.contains("rate_limited"));
}

/// A name the operator listed may be another machine's, also one below
/// `localhost`: it is looked up once its person has said yes.
#[tokio::test]
async fn a_listed_name_below_localhost_is_asked_about_and_looked_up() {
    let mut worker = Worker::serve();
    let name = "models.localhost";
    let hosts = Hosts::default().at(name, "10.9.9.9".parse().unwrap());
    let lines = vec![LineAnswer::Ask(card()), LineAnswer::Allow];
    let egress = listed(&[name]);
    let home = Home::open(
        &worker.runtime,
        lines,
        hosts,
        egress,
        FakeCustody::default(),
    )
    .await;
    let (_, _, mut runner) = attached(&home, &mut worker, HTTP, "api#fetch").await;
    let first = pin(1, "http://models.localhost:8080/");
    let asked = runner.call(Callback::EgressPin, &first).await.refused();
    assert_eq!(asked.0, "asked");
    assert!(home.hosts.looked_up().is_empty());
    home.settle(card(), true).await;
    let pinned = runner.call(Callback::EgressPin, &first).await.ok();
    assert_eq!(pinned.get("ip").unwrap().as_text(), Some("10.9.9.9"));
}

/// The same of a request that carries a credential, which is handed to nobody.
#[tokio::test]
async fn nobody_is_asked_about_a_credential_for_an_address_that_is_refused_as_it_is_written() {
    for (host, expected) in [
        ("192.168.1.1", "private_ip_blocked"),
        ("localhost", "private_ip_blocked"),
        ("api.localhost", "private_ip_blocked"),
        ("example.com", "asked"),
    ] {
        let (home, mut worker) = home(vec![LineAnswer::Ask(card())], FakeCustody::default()).await;
        let declares = json!({
            "caps": { "egress": { "domains": [host] } },
            "needs": { "said": {
                "type": "api_key:example.com", "reason": "to send", "fields": [], "hosts": [host],
                "attach": { "in": "header", "name": "X-Tenant", "template": "{value}" },
            } },
        });
        home.holds_reagent("sends", declares).await;
        let (run, _, mut runner) = attached(&home, &mut worker, "r:local.sends", "api#go").await;
        let request = json!({
            "ask_no": 1, "call_id": call_id(1), "connection": "said", "headers": [],
            "method": "GET", "purpose": "fetch", "url": format!("https://{host}/items"),
        })
        .to_string();
        let answer = runner.call(Callback::AttachedFetch, &request);
        let (error, fields) = answer.await.refused();
        assert!(error == expected || fields.contains(expected), "{host}");
        let told = match expected {
            "asked" => vec![],
            why => vec![value(&json!({ "denied": why }).to_string())],
        };
        assert_eq!(home.events(run).await, told, "{host}");
        assert!(home.custody.asked().is_empty() && home.hosts.looked_up().is_empty());
    }
}

/// However the Gate would decide of it by then: a no is its number's for good.
#[tokio::test]
async fn a_request_its_person_denies_is_not_pinned() {
    let lines = vec![
        LineAnswer::Ask(card()),
        LineAnswer::Allow,
        LineAnswer::Allow,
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
        panic!("answered {}", answered.kind())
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
    let placement = binding.placement.as_ref().map(Placement::as_str);
    assert_eq!(placement, Some("authorization: Bearer {}"));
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
    let read = runner.call(
        Callback::SecretGet,
        r#"{"ask_no":2,"field":"OPENAI_API_KEY"}"#,
    );
    assert!(read.await.refused().1.contains("disclosure_refused"));
    assert_eq!(home.custody.asked().len(), 1);
}

#[tokio::test]
async fn a_request_the_teller_does_not_send_is_answered_as_one_error_frame() {
    let reason = prima::Reason::new("send_timeout");
    let late = prima::Refusal::new(Class::Timeout, reason, "Too long.");
    for custody in [
        // No answer is scripted: the teller cannot be reached.
        FakeCustody::default(),
        // It ran out of time before any of the request went out.
        FakeCustody::default().answers(Err(late)),
    ] {
        let (home, mut worker) = home(vec![LineAnswer::Allow], custody).await;
        let function = "model:chat/chat@1.0.0#models";
        let (run, _, mut runner) = attached(&home, &mut worker, OPENAI, function).await;
        let answered = runner
            .call(Callback::AttachedFetch, &models(1, CALL_ONE, ""))
            .await;
        let Reply::Frames(frames) = answered else {
            panic!("answered {}", answered.kind())
        };
        let [Frame::Error { kind, .. }] = frames.as_slice() else {
            panic!("one error frame, of {}", frames.len())
        };
        assert_eq!(kind, "request_failed");
        assert_eq!(home.run(run).await.unwrap().uncertain_posts, []);
    }
}

#[tokio::test]
async fn a_request_is_let_go_of_once_its_runner_is_gone_however_silent_the_other_side_is() {
    let head = Answer::Head {
        status: 200,
        headers: Vec::new(),
    };
    // Before it has answered at all, and half way through what it answers.
    for (begun, unsure) in [(None, true), (Some((head, vec![b"half".to_vec()])), false)] {
        let (custody, let_go) = FakeCustody::default().stalls(begun);
        let (home, mut worker) = home(vec![LineAnswer::Allow], custody).await;
        let function = "model:chat/chat@1.0.0#models";
        let (run, _, mut runner) = attached(&home, &mut worker, OPENAI, function).await;
        let asked = models(1, CALL_ONE, "");
        let mut call = Box::pin(runner.call(Callback::AttachedFetch, &asked));
        let waits = tokio::time::timeout(std::time::Duration::from_millis(100), &mut call);
        assert!(waits.await.is_err(), "it is waited for");
        assert_eq!(home.custody.asked().len(), 1);
        assert!(!let_go.is_cancelled());

        // Its turn is stopped: the service ends the runner, and with it its
        // connections.
        drop(call);
        let let_go = tokio::time::timeout(std::time::Duration::from_secs(5), let_go.cancelled());
        let_go.await.expect("nobody waits for it any more");
        // Whether it was sent nobody knows, where nothing had come of it.
        let posts = async || home.run(run).await.unwrap().uncertain_posts;
        let expected = opus::UncertainPost {
            op: "fetch".to_owned(),
            key: CALL_ONE.to_owned(),
        };
        if unsure {
            let kept = async {
                while posts().await.is_empty() {
                    tokio::time::sleep(std::time::Duration::from_millis(5)).await;
                }
            };
            let kept = tokio::time::timeout(std::time::Duration::from_secs(5), kept);
            kept.await.expect("it is written down");
            assert_eq!(posts().await, [expected]);
        } else {
            assert_eq!(posts().await, []);
        }
    }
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

    // Each refusal before the body is read is said in the clear.
    let fields = |runner: &Runner, nonce: &str| prima::locus::host_api::CallFields {
        attempt: runner.attempt.clone(),
        boot: runner.boot.clone(),
        runner: runner.runner.clone(),
        member: runner.member.clone(),
        ts: crate::support::now_ms(),
        nonce: nonce.to_owned(),
    };
    let plain = |error: &str| Reply::Plain(401, format!(r#"{{"v":5,"error":"{error}"}}"#));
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

    // What its manifest does not declare is refused it under its own keys.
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
    assert_eq!(answered, (200, r#"{"v":5,"ok":true}"#.to_owned()));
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
    assert_eq!(answered.1, r#"{"v":5,"error":"lost"}"#);
}

/// It is told that nothing was done for the call, under its own keys, and
/// whoever else calls waits for none of its calls.
#[tokio::test]
async fn a_run_that_calls_without_end_holds_up_itself_and_no_other() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    let (_, _, mut busy) = attached(&home, &mut worker, HTTP, "api#fetch").await;
    let (_, _, mut other) = attached(&home, &mut worker, HTTP, "api#fetch").await;
    let rate = r#"{"bucket":"b"}"#;
    busy.has_called_without_end();
    let kept = busy.calls_kept();
    let refused = busy.call(Callback::TakeRate, rate).await.refused();
    assert_eq!(refused, ("unavailable".to_owned(), "{}".to_owned()));
    assert_eq!(busy.calls_kept(), kept);
    assert_eq!(
        other.call(Callback::TakeRate, rate).await.ok(),
        value("true")
    );
    // It keeps its lease all the same, and ends as it ended.
    let renew = format!(r#"{{"attempts":["{}"]}}"#, busy.attempt.attempt);
    busy.call(Callback::Renew, &renew).await.ok();
    let outcome = completed(&busy, 200);
    let output = value(r#"{"ok":{"status":200}}"#);
    assert_eq!(busy.call(Callback::Complete, &outcome).await.ok(), output);
}

/// Whoever still has the keys of a run that ended takes nothing of the home's
/// by calling, and hears again what its end was answered.
#[tokio::test]
async fn nothing_is_kept_of_the_calls_of_a_run_that_ended() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    let (_, _, mut runner) = attached(&home, &mut worker, HTTP, "api#fetch").await;
    let outcome = completed(&runner, 200);
    let output = value(r#"{"ok":{"status":200}}"#);
    assert_eq!(runner.call(Callback::Complete, &outcome).await.ok(), output);
    let kept = runner.calls_kept();
    let rate = r#"{"bucket":"b"}"#;
    for _ in 0..3 {
        let refused = runner.call(Callback::TakeRate, rate).await.refused();
        assert_eq!(refused.0, "ended");
    }
    let once = runner.fields();
    for _ in 0..2 {
        let again = runner.call_as(Callback::Complete, &outcome, once.clone(), |_| {});
        assert_eq!(again.await.ok(), output);
    }
    assert_eq!(runner.calls_kept(), kept);
}

/// A run whose runner the keeper refused, or that ended for memory, ends at once and
/// says so to whoever looks at it.
#[tokio::test]
async fn a_run_whose_runner_is_gone_says_why_its_service_says_it_is() {
    for (said, reason) in [
        (r#""refusal":"capacity","#, "locus_refused"),
        (r#""refusal":"memory_unavailable","#, "locus_refused"),
        (r#""memory":"cap","#, "run_memory_exceeded"),
        (r#""memory":"machine","#, "memory_ran_out"),
        (r#""memory":"either","#, "memory_limit_met"),
    ] {
        let (home, mut worker) = home(vec![], FakeCustody::default()).await;
        let (run, _, runner) = attached(&home, &mut worker, HTTP, "api#fetch").await;
        let exited = format!(
            r#"{{"attempts":["{}"],{said}"member":"{}","runner":"run_one"}}"#,
            runner.attempt.attempt, runner.member
        );
        let answered = report(&home.opus, Callback::RunnerExited, &exited).await;
        assert_eq!(answered, (200, r#"{"v":5,"ok":true}"#.to_owned()), "{said}");
        let RunState::Ended(RunEnd::Failed(why)) = home.run(run).await.unwrap().state else {
            panic!("{said}: the run goes on")
        };
        assert_eq!(why.reason.as_str(), reason, "{said}");
    }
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

fn completed(runner: &Runner, status: u16) -> String {
    format!(
        r#"{{"outcome":{{"attempt":"{}","execution_id":"{}","fence":1,"output":{{"ok":{{"status":{status}}}}},
        "status":"completed","uncertain":[]}}}}"#,
        runner.attempt.attempt, runner.attempt.execution_id
    )
}

/// The reagent of `runner` failed with `error`.
fn fails(runner: &Runner, error: &str) -> String {
    let outcome = json!({
        "abandoned": false, "attempt": runner.attempt.attempt, "error": error,
        "execution_id": runner.attempt.execution_id, "fence": 1, "status": "failed",
        "uncertain": [],
    });
    json!({ "outcome": outcome }).to_string()
}

#[tokio::test]
async fn a_run_is_its_own_opening_s_and_no_other_opening_reaches_it() {
    let lines = || vec![LineAnswer::Ask(card()), LineAnswer::Allow];
    let (first, mut worker) = home(lines(), FakeCustody::default()).await;
    // Another opening with the same people, the same ids and the same card.
    let second = beside(&mut worker, lines(), FakeCustody::default()).await;
    let (run, started, mut runner) = attached(&first, &mut worker, HTTP, "api#fetch").await;
    assert_eq!(second.run(run).await, None);

    // Each opening's Gate is told of its own runs and entries, and of no
    // other's, although every scope id is the same in both.
    assert!(first.holds(run).await);
    assert!(!second.holds(run).await);
    first.holds_also("only-first").await;
    assert!(first.knows("r:local.only-first").await);
    assert!(!second.knows("r:local.only-first").await);
    assert!(first.knows("r:local.http").await && second.knows("r:local.http").await);
    // And so is whoever starts a run there.
    let elsewhere = second.start_keyed(None, "r:local.only-first", "api#fetch", json!({}));
    assert_eq!(elsewhere.await.unwrap_err().class(), Class::NotFound);

    // A call that arrives at an opening that did not start the run finds
    // no attempt there, whatever its keys: it claims nothing, reads nothing
    // and pins nothing.
    let mut late = Runner::of(&second.opus, &started, "run_one");
    assert_eq!(late.attach(&started).await.refused().0, "lost");
    let digest = started.assignment.reagent.digest;
    let artifact = format!(r#"{{"digest":"{digest}"}}"#);
    for (callback, args) in [
        (
            Callback::Renew,
            format!(r#"{{"attempts":["{}"]}}"#, late.attempt.attempt),
        ),
        (Callback::FetchArtifact, artifact),
        (Callback::EgressPin, pin(1, "https://example.com/")),
        (Callback::Complete, completed(&late, 200)),
    ] {
        assert_eq!(
            late.call(callback, &args).await.refused().0,
            "lost",
            "{callback:?}"
        );
    }
    assert_eq!(first.run(run).await.unwrap().state, RunState::Running);

    // A card settled in one opening answers nothing in another.
    let url = "https://example.com/";
    assert_eq!(
        runner
            .call(Callback::EgressPin, &pin(1, url))
            .await
            .refused()
            .0,
        "asked"
    );
    second.settle(card(), true).await;
    let wait = |ms: u64| format!(r#"{{"ask_no":1,"max_wait_ms":{ms}}}"#);
    let waited = runner.call(Callback::QuestionWait, &wait(20)).await.ok();
    assert_eq!(waited, value(r#"{"pending":true}"#));
    first.settle(card(), true).await;
    let waited = runner.call(Callback::QuestionWait, &wait(20)).await.ok();
    assert_eq!(waited, value(r#"{"answer":"allowed"}"#));

    // Its worker service's report ends it in its own opening alone.
    let exited = format!(
        r#"{{"attempts":["{}"],"member":"{}","runner":"run_one"}}"#,
        runner.attempt.attempt, runner.member
    );
    report(&second.opus, Callback::RunnerExited, &exited).await;
    assert_eq!(first.run(run).await.unwrap().state, RunState::Running);
    report(&first.opus, Callback::RunnerExited, &exited).await;
    assert!(matches!(
        first.run(run).await.unwrap().state,
        RunState::Ended(_)
    ));
}

#[tokio::test]
async fn a_close_whose_answer_was_lost_is_answered_again_as_it_was() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    let (run, _, mut runner) = attached(&home, &mut worker, HTTP, "api#fetch").await;
    let outcome = completed(&runner, 200);
    let output = value(r#"{"ok":{"status":200}}"#);
    for _ in 0..3 {
        assert_eq!(runner.call(Callback::Complete, &outcome).await.ok(), output);
    }
    let ended = RunState::Ended(RunEnd::Completed(output));
    assert_eq!(home.run(run).await.unwrap().state, ended);
    // Another outcome is no repeat of it, and neither is another runner's.
    let other = runner
        .call(Callback::Complete, &completed(&runner, 500))
        .await;
    assert_eq!(other.refused().0, "ended");
    assert_eq!(home.run(run).await.unwrap().state, ended);

    let (run, started, mut runner) = attached(&home, &mut worker, HTTP, "api#fetch").await;
    let failed = format!(
        r#"{{"outcome":{{"abandoned":false,"attempt":"{}","error":"boom","execution_id":"{}","fence":1,
        "status":"failed","uncertain":[]}}}}"#,
        runner.attempt.attempt, runner.attempt.execution_id
    );
    for _ in 0..2 {
        assert_eq!(
            runner.call(Callback::Fail, &failed).await.ok(),
            value(r#""boom""#)
        );
    }
    let mut stranger = Runner::of(&home.opus, &started, "run_two");
    assert_eq!(
        stranger.call(Callback::Fail, &failed).await.refused().0,
        "ended"
    );
    assert!(matches!(
        home.run(run).await.unwrap().state,
        RunState::Ended(RunEnd::Failed(_))
    ));
}

#[tokio::test]
async fn whoever_waits_for_a_run_is_told_when_it_could_not_be_dispatched() {
    let hosts = Hosts::default();
    let gone = Home::open(
        &Runtime::nowhere(),
        vec![],
        hosts,
        listed(&[]),
        FakeCustody::default(),
    )
    .await;
    let ended = gone.sanctum.store().signal(opus::RUN_ENDED);
    assert!(!ended.has_changed().unwrap());
    let run = gone.start(HTTP, "api#fetch", json!({})).await;
    assert!(ended.has_changed().unwrap());
    assert!(matches!(
        gone.run(run).await.unwrap().state,
        RunState::Ended(_)
    ));
}

#[tokio::test]
async fn nothing_is_looked_up_for_a_credential_before_its_person_allows_it() {
    let denied = prima::Refusal::new(Class::Forbidden, prima::Reason::new("line_denied"), "No.");
    let lines = vec![LineAnswer::Ask(card()), LineAnswer::Refuse(denied)];
    let (home, mut worker) = home(lines, FakeCustody::default()).await;
    let function = "model:chat/chat@1.0.0#models";
    let (_, _, mut runner) = attached(&home, &mut worker, OPENAI, function).await;
    let asked = runner
        .call(Callback::AttachedFetch, &models(1, CALL_ONE, ""))
        .await;
    assert_eq!(asked.refused().0, "asked");
    assert!(home.hosts.looked_up().is_empty());
    home.settle(card(), false).await;
    let denied = runner
        .call(Callback::AttachedFetch, &models(1, CALL_TWO, ""))
        .await;
    assert_eq!(denied.refused().0, "line_denied");
    assert!(home.hosts.looked_up().is_empty());
    assert!(home.custody.asked().is_empty());
}

/// What another shares is used as often as its owner allows, and nobody said no
/// to one use more: the run is told so as often as it asks, and the same
/// number is decided anew once there is room.
#[tokio::test]
async fn a_share_that_is_used_up_is_said_to_be_so_and_is_nobodys_no() {
    const SAYS: &str = "This was already used as often as its owner allows per day.";
    let used_up = || {
        let why = prima::Refusal::new(Class::RateLimited, sanctum::SHARE_USED_UP, SAYS);
        LineAnswer::Refuse(why)
    };
    let head = Answer::Head {
        status: 200,
        headers: Vec::new(),
    };
    let custody = FakeCustody::default().answers(Ok(head));
    let lines = vec![used_up(), used_up(), LineAnswer::Allow];
    let (home, mut worker) = home(lines, custody).await;
    let function = "model:chat/chat@1.0.0#models";
    let (_, _, mut runner) = attached(&home, &mut worker, OPENAI, function).await;
    for call_id in [CALL_ONE, CALL_TWO] {
        let asked = models(1, call_id, "");
        let refused = runner.call(Callback::AttachedFetch, &asked).await;
        let (error, fields) = refused.refused();
        assert_eq!(error, "guest_error");
        let said = value(&fields);
        let said = |name: &str| said.get(name).unwrap().as_text().unwrap().to_owned();
        assert_eq!([said("type"), said("message")], ["rate_limited", SAYS]);
    }
    assert!(home.custody.asked().is_empty());
    let sent = models(1, &call_id(3), "");
    let sent = runner.call(Callback::AttachedFetch, &sent).await;
    assert!(matches!(sent, Reply::Frames(_)), "{sent:?}");
    assert_eq!(home.custody.asked().len(), 1);
}

#[tokio::test]
async fn a_credential_is_not_handed_over_for_a_run_that_ended_while_its_host_was_looked_up() {
    let head = Answer::Head {
        status: 200,
        headers: Vec::new(),
    };
    let custody = FakeCustody::default().answers(Ok(head));
    let mut worker = Worker::serve();
    // The lookup waits until the test lets it go.
    let hosts = Hosts::default()
        .at("api.openai.com", public())
        .holding("api.openai.com");
    let lines = vec![LineAnswer::Allow];
    let home = Home::open(&worker.runtime, lines, hosts, listed(&[]), custody).await;
    let function = "model:chat/chat@1.0.0#models";
    let (run, _, mut runner) = attached(&home, &mut worker, OPENAI, function).await;
    let request = models(1, CALL_ONE, "");
    let stopped_meanwhile = async {
        // Allowed, and its host being looked up.
        while home.hosts.looked_up().is_empty() {
            tokio::task::yield_now().await;
        }
        home.stop(run).await;
        home.hosts.release("api.openai.com");
    };
    let (answered, ()) = tokio::join!(
        runner.call(Callback::AttachedFetch, &request),
        stopped_meanwhile
    );
    let (error, fields) = answered.refused();
    assert_eq!(error, "ended");
    assert!(fields.contains(CALL_ONE));
    // The teller was asked nothing: the key went nowhere.
    assert!(home.custody.asked().is_empty());
    assert_eq!(
        home.run(run).await.unwrap().state,
        RunState::Ended(RunEnd::Stopped)
    );
}

#[tokio::test]
async fn a_request_the_teller_cannot_vouch_for_is_answered_lost_and_never_as_unsent() {
    let reason = prima::Reason::new("send_uncertain");
    let unsure = prima::Refusal::new(Class::Uncertain, reason, "Perhaps.");
    let custody = FakeCustody::default().answers(Err(unsure));
    let (home, mut worker) = home(vec![LineAnswer::Allow], custody).await;
    let function = "model:chat/chat@1.0.0#models";
    let (run, _, mut runner) = attached(&home, &mut worker, OPENAI, function).await;
    let answered = runner
        .call(Callback::AttachedFetch, &models(1, CALL_ONE, ""))
        .await;
    let (error, fields) = answered.refused();
    assert_eq!(error, "lost");
    assert!(fields.contains(CALL_ONE));
    // The teller was handed it, once.
    assert_eq!(home.custody.asked().len(), 1);
    assert_eq!(home.run(run).await.unwrap().state, RunState::Running);
}

#[tokio::test]
async fn a_call_whose_lookup_never_answers_is_answered_at_its_deadline() {
    let mut worker = Worker::serve();
    let hosts = Hosts::default()
        .at("api.openai.com", public())
        .at("example.com", public())
        .holding("api.openai.com")
        .holding("example.com");
    let lines = vec![LineAnswer::Allow; 2];
    let custody = FakeCustody::default();
    let home = Home::open(&worker.runtime, lines, hosts, listed(&[]), custody).await;
    let function = "model:chat/chat@1.0.0#models";
    let (run, _, mut runner) = attached(&home, &mut worker, OPENAI, function).await;
    // From here on nothing waits on a socket, and the clock is the test's.
    tokio::time::pause();
    let began = tokio::time::Instant::now();
    let answered = runner
        .call(Callback::AttachedFetch, &models(1, CALL_ONE, ""))
        .await;
    assert_eq!(answered.refused().0, "unavailable");
    assert_eq!(began.elapsed().as_secs(), 30);
    assert!(home.custody.asked().is_empty());
    // The run goes on: the call was given up, and nothing else.
    assert_eq!(home.run(run).await.unwrap().state, RunState::Running);
}

fn call_id(number: u8) -> String {
    prima::b64::encode_url(&[number; 16])
}

#[tokio::test]
async fn a_request_with_a_credential_is_one_of_the_run_s_rate() {
    // The model reagent's manifest allows a hundred requests a minute.
    let head = || Answer::Head {
        status: 200,
        headers: Vec::new(),
    };
    let custody = (0..99).fold(FakeCustody::default(), |custody, _| {
        custody.answers(Ok(head()))
    });
    let (home, mut worker) = home(vec![LineAnswer::Allow; 101], custody).await;
    let function = "model:chat/chat@1.0.0#models";
    let (_, _, mut runner) = attached(&home, &mut worker, OPENAI, function).await;
    // The keeper counts a request without a credential in the same bucket.
    let rate = r#"{"bucket":"http:r:local.openai:2.1.1"}"#;
    assert_eq!(
        runner.call(Callback::TakeRate, rate).await.ok(),
        value("true")
    );
    for number in 1..=99 {
        let request = models(number, &call_id(number as u8), "");
        let sent = runner.call(Callback::AttachedFetch, &request).await;
        assert!(matches!(sent, Reply::Frames(_)), "request {number}");
    }
    let spent = runner
        .call(Callback::AttachedFetch, &models(100, &call_id(100), ""))
        .await;
    assert!(spent.refused().1.contains("rate_limited"));
    assert_eq!(home.custody.asked().len(), 99);
    // Its lookup came after it was allowed, once for each request sent.
    assert_eq!(home.hosts.looked_up().len(), 99);
}

/// A home whose operator listed `private` and whose own network is `own`.
async fn reaching(
    hosts: Hosts,
    private: &[&str],
    own: &str,
    custody: FakeCustody,
) -> (Home, Worker) {
    let worker = Worker::serve();
    let egress = opus::EgressPolicy {
        own: vec![own.parse().unwrap()],
        ..listed(private)
    };
    let lines = vec![LineAnswer::Allow; 8];
    let home = Home::open(&worker.runtime, lines, hosts, egress, custody).await;
    (home, worker)
}

#[tokio::test]
async fn a_request_is_pinned_to_an_address_the_island_can_reach() {
    let six: IpAddr = "2606:4700::1111".parse().unwrap();
    let hosts = Hosts::default()
        // Its IPv6 address comes first, and the island's guard forwards
        // none.
        .at("dual.test", six)
        .at("dual.test", public())
        .at("six.test", six)
        .at("mixed.test", "10.7.7.7".parse().unwrap())
        .at("mixed.test", public())
        .at("ours.test", "10.1.2.9".parse().unwrap());
    let private = ["ours.test"];
    let (home, mut worker) = reaching(hosts, &private, "10.1.2.8/29", FakeCustody::default()).await;
    let (_, _, mut runner) = attached(&home, &mut worker, HTTP, "api#fetch").await;
    let mut pinned =
        async |ask_no, url: &str| runner.call(Callback::EgressPin, &pin(ask_no, url)).await;
    let dual = pinned(1, "https://dual.test/").await.ok();
    assert_eq!(
        dual.get("ip").unwrap().as_text(),
        Some(public().to_string().as_str())
    );
    assert_eq!(dual.get("family").unwrap(), &value("4"));
    // With no IPv4 address it is pinned to what it has.
    let only = pinned(2, "https://six.test/").await.ok();
    assert_eq!(only.get("ip").unwrap().as_text(), Some("2606:4700::1111"));
    assert_eq!(only.get("family").unwrap(), &value("6"));
    // An address it may not reach is passed over for one it may.
    let mixed = pinned(3, "https://mixed.test/").await.ok();
    assert_eq!(
        mixed.get("ip").unwrap().as_text(),
        Some(public().to_string().as_str())
    );
    // The home's own network is reached by nobody, listed or not.
    assert_eq!(pinned(4, "http://ours.test/").await.refused().0, "denied");
    assert_eq!(pinned(5, "http://10.1.2.9/").await.refused().0, "denied");
}

#[tokio::test]
async fn a_credential_goes_to_a_private_address_only_of_a_host_the_operator_listed() {
    let stand_in: IpAddr = "10.9.9.9".parse().unwrap();
    let hosts = || Hosts::default().at("api.openai.com", stand_in);
    let function = "model:chat/chat@1.0.0#models";
    let head = Answer::Head {
        status: 200,
        headers: Vec::new(),
    };

    // Listed, as an operator lists a stand-in on its own network.
    let custody = FakeCustody::default().answers(Ok(head));
    let (home, mut worker) = reaching(hosts(), &["api.openai.com"], "10.1.2.8/29", custody).await;
    let (_, _, mut runner) = attached(&home, &mut worker, OPENAI, function).await;
    let sent = runner
        .call(Callback::AttachedFetch, &models(1, CALL_ONE, ""))
        .await;
    assert!(matches!(sent, Reply::Frames(_)), "answered {}", sent.kind());
    let asked: [(Job, Vec<u8>); 1] = home.custody.asked().try_into().ok().unwrap();
    let [(Job::Send { address, .. }, _)] = asked else {
        panic!("one request is sent")
    };
    assert_eq!(address, std::net::SocketAddr::new(stand_in, 443));

    // Unlisted, the teller is handed nothing.
    let (home, mut worker) = reaching(hosts(), &[], "10.1.2.8/29", FakeCustody::default()).await;
    let (run, _, mut runner) = attached(&home, &mut worker, OPENAI, function).await;
    let refused = runner
        .call(Callback::AttachedFetch, &models(1, CALL_ONE, ""))
        .await;
    assert!(refused.refused().1.contains("private_ip_blocked"));
    assert!(home.custody.asked().is_empty());
    let told = value(r#"{"denied":"private_ip_blocked"}"#);
    assert_eq!(home.events(run).await, [told]);
    // And the home's own network is no stand-in's, listed or not.
    let (home, mut worker) = reaching(
        hosts(),
        &["api.openai.com"],
        "10.9.9.0/24",
        FakeCustody::default(),
    )
    .await;
    let (_, _, mut runner) = attached(&home, &mut worker, OPENAI, function).await;
    let refused = runner
        .call(Callback::AttachedFetch, &models(1, CALL_ONE, ""))
        .await;
    assert!(refused.refused().1.contains("private_ip_blocked"));
    assert!(home.custody.asked().is_empty());
}

#[tokio::test]
async fn what_is_asked_as_no_call_is_refused_before_its_body_is_read() {
    let (home, _worker) = home(vec![], FakeCustody::default()).await;
    let refused = |error: &str| format!(r#"{{"v":5,"error":"{error}"}}"#).into_bytes();
    let long = vec![b'x'; prima::locus::envelope::MAX_BODY_BYTES + 1];
    for (op, header, body, status, error) in [
        ("nothing", Some("v1"), &b"x"[..], 404, "not_found"),
        ("start", None, b"x", 404, "not_found"),
        // A runner's call has a header, and what its service says has none.
        ("renew", None, b"x", 401, "malformed"),
        ("runner_exited", Some("v1"), b"{}", 401, "malformed"),
        ("report_events", Some("v1"), b"{}", 401, "malformed"),
        ("renew", Some("v1"), b"x", 401, "malformed"),
        ("renew", Some("v1"), &long, 413, "too_large"),
        ("runner_exited", None, &long, 413, "too_large"),
    ] {
        let answered = asks(&home.opus, op, header, body).await;
        assert_eq!(answered, Some((status, refused(error), true)), "{op}");
    }
}

#[tokio::test]
async fn a_pin_is_connected_to_once_however_many_ask_again_at_once() {
    let (home, mut worker) = home(vec![LineAnswer::Allow; 4], FakeCustody::default()).await;
    let (_, started, mut runner) = attached(&home, &mut worker, HTTP, "api#fetch").await;
    let url = "https://example.com/";
    let recheck = |ask_no: u64, url: &str| {
        format!(r#"{{"ask_no":{ask_no},"purpose":"fetch","recheck":true,"url":"{url}"}}"#)
    };
    // Asked again before any pin was approved, there is nothing to connect
    // to, and nothing is looked up for it.
    let early = runner.call(Callback::EgressPin, &recheck(1, url)).await;
    assert_eq!(early.refused().0, "denied");
    assert!(home.hosts.looked_up().is_empty());

    let pinned = runner.call(Callback::EgressPin, &pin(1, url)).await.ok();
    // Another request is not this number's.
    let elsewhere = recheck(1, "https://example.com/other");
    let other = runner.call(Callback::EgressPin, &elsewhere).await;
    assert_eq!(other.refused().0, "call_mismatch");
    // Two ask at once, each on a stream of its own.
    let mut beside = Runner::of(&home.opus, &started, "run_one");
    let asked = recheck(1, url);
    let (one, other) = tokio::join!(
        runner.call(Callback::EgressPin, &asked),
        beside.call(Callback::EgressPin, &asked)
    );
    // Whichever came first.
    let (connected, refused) = match one {
        Reply::Ok(_) => (one, other),
        _ => (other, one),
    };
    assert_eq!(connected.ok(), pinned);
    assert_eq!(refused.refused().0, "spent");
    assert_eq!(home.hosts.looked_up(), ["example.com"]);
}

#[tokio::test]
async fn a_request_of_unknown_fate_stays_with_its_run_however_the_run_ends() {
    let post = |op: &str, key: &str| opus::UncertainPost {
        op: op.to_owned(),
        key: key.to_owned(),
    };
    let unsure = || {
        let reason = prima::Reason::new("send_unsure");
        prima::Refusal::new(Class::Uncertain, reason, "Perhaps.")
    };
    let custody = FakeCustody::default()
        .answers(Err(unsure()))
        .answers(Err(unsure()));
    let (home, mut worker) = home(vec![LineAnswer::Allow; 2], custody).await;
    let function = "model:chat/chat@1.0.0#models";

    // The teller could not tell, and the function went on to return.
    let (run, _, mut runner) = attached(&home, &mut worker, OPENAI, function).await;
    let lost = runner
        .call(Callback::AttachedFetch, &models(1, CALL_ONE, ""))
        .await;
    assert_eq!(lost.refused().0, "lost");
    assert_eq!(
        home.run(run).await.unwrap().uncertain_posts,
        [post("fetch", CALL_ONE)]
    );
    // Its runner could not vouch for a post of its own either.
    let outcome = completed(&runner, 200).replace(
        r#""uncertain":[]"#,
        r#""uncertain":[{"key":"n_storage","op":"storage"}]"#,
    );
    let output = value(r#"{"ok":{"status":200}}"#);
    assert_eq!(runner.call(Callback::Complete, &outcome).await.ok(), output);
    let view = home.run(run).await.unwrap();
    assert_eq!(view.state, RunState::Ended(RunEnd::Completed(output)));
    assert_eq!(
        view.uncertain_posts,
        [post("fetch", CALL_ONE), post("storage", "n_storage")]
    );

    // The same, and the function failed.
    let (run, _, mut runner) = attached(&home, &mut worker, OPENAI, function).await;
    let lost = runner
        .call(Callback::AttachedFetch, &models(1, CALL_TWO, ""))
        .await;
    assert_eq!(lost.refused().0, "lost");
    let failed = format!(
        r#"{{"outcome":{{"abandoned":false,"attempt":"{}","error":"boom","execution_id":"{}","fence":1,
        "status":"failed","uncertain":[]}}}}"#,
        runner.attempt.attempt, runner.attempt.execution_id
    );
    assert_eq!(
        runner.call(Callback::Fail, &failed).await.ok(),
        value(r#""boom""#)
    );
    let view = home.run(run).await.unwrap();
    assert!(matches!(view.state, RunState::Ended(RunEnd::Failed(_))));
    assert_eq!(view.uncertain_posts, [post("fetch", CALL_TWO)]);
}

/// A runner that closes before the answer to its request has reached it cannot
/// say what came of that. Its home can, and goes on knowing it.
#[tokio::test]
async fn what_a_home_knows_of_a_request_stays_known_when_its_runner_does_not() {
    let head = Answer::Head {
        status: 200,
        headers: Vec::new(),
    };
    let custody = FakeCustody::default().answers(Ok(head));
    let (home, mut worker) = home(vec![LineAnswer::Allow], custody).await;
    let function = "model:chat/chat@1.0.0#models";
    let (run, _, mut runner) = attached(&home, &mut worker, OPENAI, function).await;
    let answered = runner
        .call(Callback::AttachedFetch, &models(1, CALL_ONE, ""))
        .await;
    drop(answered);
    let uncertain = format!(
        r#""uncertain":[{{"key":"{CALL_ONE}","op":"fetch"}},{{"key":"n_storage","op":"storage"}}]"#
    );
    let outcome = completed(&runner, 200).replace(r#""uncertain":[]"#, &uncertain);
    runner.call(Callback::Complete, &outcome).await.ok();
    let unsure = opus::UncertainPost {
        op: "storage".to_owned(),
        key: "n_storage".to_owned(),
    };
    assert_eq!(home.run(run).await.unwrap().uncertain_posts, [unsure]);
}

/// How the run ended, when it ended because nobody held its attempt.
async fn expired(home: &Home, run: prima::RunId) -> bool {
    let state = home.run(run).await.unwrap().state;
    matches!(state, RunState::Ended(RunEnd::Failed(why)) if why.reason.as_str() == "attempt_expired")
}

#[tokio::test]
async fn an_attempt_no_runner_claims_in_time_is_nobody_s() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    let run = home.start(HTTP, "api#fetch", json!({})).await;
    let started = worker.started.recv().await.unwrap();
    home.clock.advance_ms(29_999);
    assert!(home.holds(run).await);
    assert_eq!(home.run(run).await.unwrap().state, RunState::Admitted);
    home.clock.advance_ms(1);
    // No caller is believed to be it, and it is no longer running, before
    // anything has ended it. Opus ends it by itself, and it is as it was
    // seen.
    assert!(!home.holds(run).await);
    assert!(expired(&home, run).await);
    home.tends().await;
    assert!(!home.holds(run).await);
    assert!(expired(&home, run).await);
    let mut late = Runner::of(&home.opus, &started, "run_one");
    assert_eq!(late.attach(&started).await.refused().0, "ended");
    // Its worker service was told to end what it was given.
    let killed = worker.killed.recv().await.unwrap();
    assert!(killed.ends_with(&run.to_string()));

    // One that claims too late finds it ended itself, before anything looks.
    let run = home.start(HTTP, "api#fetch", json!({})).await;
    let started = worker.started.recv().await.unwrap();
    home.clock.advance_ms(30_001);
    let mut late = Runner::of(&home.opus, &started, "run_one");
    assert_eq!(late.attach(&started).await.refused().0, "ended");
    assert!(!home.holds(run).await);
    assert!(expired(&home, run).await);
}

#[tokio::test]
async fn an_attempt_is_its_runner_s_for_as_long_as_it_renews() {
    let custody = FakeCustody::default().answers(Err(prima::Refusal::new(
        Class::Uncertain,
        prima::Reason::new("send_uncertain"),
        "Perhaps.",
    )));
    let (home, mut worker) = home(vec![LineAnswer::Allow], custody).await;
    let function = "model:chat/chat@1.0.0#models";
    let (run, _, mut runner) = attached(&home, &mut worker, OPENAI, function).await;
    let lost = runner
        .call(Callback::AttachedFetch, &models(1, CALL_ONE, ""))
        .await;
    assert_eq!(lost.refused().0, "lost");
    // Attached, it is no longer held to the time it had to claim.
    home.clock.advance_ms(170_000);
    assert!(home.holds(run).await);
    let renew = format!(r#"{{"attempts":["{}"]}}"#, runner.attempt.attempt);
    runner.call(Callback::Renew, &renew).await.ok();
    // Past its first lease, and within the one it renewed.
    home.clock.advance_ms(170_000);
    assert!(home.holds(run).await);
    assert_eq!(home.run(run).await.unwrap().state, RunState::Running);
    let rate = r#"{"bucket":"b"}"#;
    assert_eq!(
        runner.call(Callback::TakeRate, rate).await.ok(),
        value("true")
    );

    // It renews no more: at its lease's end it is nobody's.
    // It is seen so at once, with what nobody could vouch for still its,
    // and its next call finds it so, whether or not anything looked before.
    home.clock.advance_ms(10_000);
    assert!(!home.holds(run).await);
    assert!(expired(&home, run).await);
    assert_eq!(home.run(run).await.unwrap().uncertain_posts.len(), 1);
    assert_eq!(
        runner.call(Callback::TakeRate, rate).await.refused().0,
        "ended"
    );
    assert!(!home.holds(run).await);
    assert!(expired(&home, run).await);
    assert_eq!(
        runner.call(Callback::Renew, &renew).await.refused().0,
        "ended"
    );
    // What nobody could vouch for is still its.
    let posts = home.run(run).await.unwrap().uncertain_posts;
    assert_eq!(posts.len(), 1);
    assert_eq!(posts[0].key, CALL_ONE);
}

#[tokio::test]
async fn the_worker_service_is_told_to_end_a_run_only_once_its_end_has_committed() {
    use arca::Lane;
    use sanctum::testing::athanor_of;
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    home.opus.start();
    let (_cancel, kills) = home.tasks.take("opus.upkeep").expect("Opus tells of ends");
    tokio::spawn(kills);
    let (first, _, _) = attached(&home, &mut worker, HTTP, "api#fetch").await;
    let (second, _, _) = attached(&home, &mut worker, HTTP, "api#fetch").await;

    // A stop in a transaction that does not commit reaches nobody.
    let ended = home.sanctum.store().signal(opus::RUN_ENDED);
    let (opus, me) = (home.opus.clone(), home.me);
    let undone = home.sanctum.store().write(Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor_of(me));
        opus.runs().end(&tx.athanor(&grant), first)?;
        Err::<(), _>(prima::Refusal::new(
            Class::Conflict,
            prima::Reason::new("undone"),
            "Not this time.",
        ))
    });
    assert!(undone.await.is_err());
    let waited = tokio::time::timeout(std::time::Duration::from_millis(200), worker.killed.recv());
    assert!(waited.await.is_err(), "nothing leaves the home for it");
    // Nor is anything left of it in the home: the run is running, its
    // attempt is still its runner's, and nobody who waits for an end is
    // woken.
    assert_eq!(home.run(first).await.unwrap().state, RunState::Running);
    assert!(home.holds(first).await);
    assert!(!ended.has_changed().unwrap());

    // One that commits is told to the worker service.
    home.stop(second).await;
    let wait = std::time::Duration::from_secs(5);
    let mut told = Vec::new();
    while let Ok(Some(killed)) = tokio::time::timeout(wait, worker.killed.recv()).await {
        told.push(killed);
        if told
            .iter()
            .any(|killed| killed.ends_with(&second.to_string()))
        {
            break;
        }
    }
    assert!(
        told.iter()
            .any(|killed| killed.ends_with(&second.to_string()))
    );
}

/// A home whose lookup of the model's host waits until the test lets it go,
/// with a run of the model reagent attached and its request allowed.
async fn looking_up(custody: FakeCustody) -> (Home, Worker, prima::RunId, Runner) {
    let mut worker = Worker::serve();
    let hosts = Hosts::default()
        .at("api.openai.com", public())
        .holding("api.openai.com");
    let lines = vec![LineAnswer::Allow; 2];
    let home = Home::open(&worker.runtime, lines, hosts, listed(&[]), custody).await;
    let function = "model:chat/chat@1.0.0#models";
    let (run, _, runner) = attached(&home, &mut worker, OPENAI, function).await;
    (home, worker, run, runner)
}

fn head() -> Answer {
    Answer::Head {
        status: 200,
        headers: Vec::new(),
    }
}

#[tokio::test]
async fn a_run_nobody_answers_for_any_more_is_stopped_at_its_next_call() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    let (run, _, mut runner) = attached(&home, &mut worker, HTTP, "api#fetch").await;
    let rate = r#"{"bucket":"b"}"#;
    assert_eq!(
        runner.call(Callback::TakeRate, rate).await.ok(),
        value("true")
    );
    // Its person is no longer anyone the home lets in.
    home.rights.deny(home.me);
    assert_eq!(
        runner.call(Callback::TakeRate, rate).await.refused().0,
        "lost"
    );
    // That ended it, for every call after and for whoever asks of it.
    let state = home.run(run).await.unwrap().state;
    assert!(
        matches!(&state, RunState::Ended(RunEnd::Failed(why)) if why.reason.as_str() == "authority_ended"),
        "{state:?}"
    );
    assert!(!home.holds(run).await);
    for (callback, args) in [
        (Callback::TakeRate, rate.to_owned()),
        (Callback::EgressPin, pin(1, "https://example.com/")),
        (Callback::PushDeltas, r#"{"deltas":[]}"#.to_owned()),
        (Callback::Complete, completed(&runner, 200)),
    ] {
        assert_eq!(runner.call(callback, &args).await.refused().0, "ended");
    }
    assert!(home.hosts.looked_up().is_empty());
    assert!(home.events(run).await.is_empty());
    // And its worker service is told to end what it still runs.
    home.tends().await;
    let killed = worker.killed.recv().await.unwrap();
    assert!(killed.ends_with(&run.to_string()));
}

#[tokio::test]
async fn a_credential_is_not_handed_over_once_nobody_answers_for_its_run() {
    let custody = FakeCustody::default().answers(Ok(head()));
    let (home, _worker, run, mut runner) = looking_up(custody).await;
    let request = models(1, CALL_ONE, "");
    let denied_meanwhile = async {
        // Allowed, and its host being looked up.
        while home.hosts.looked_up().is_empty() {
            tokio::task::yield_now().await;
        }
        home.rights.deny(home.me);
        home.hosts.release("api.openai.com");
    };
    let (answered, ()) = tokio::join!(
        runner.call(Callback::AttachedFetch, &request),
        denied_meanwhile
    );
    let (error, fields) = answered.refused();
    assert_eq!(error, "lost");
    assert!(fields.contains(CALL_ONE));
    // The teller was asked nothing: the key went nowhere.
    assert!(home.custody.asked().is_empty());
    let state = home.run(run).await.unwrap().state;
    assert!(matches!(state, RunState::Ended(RunEnd::Failed(_))));
}

#[tokio::test]
async fn a_browser_that_signs_out_ends_nothing_it_started() {
    let custody = FakeCustody::default().answers(Ok(head()));
    let (home, mut worker) = home(vec![LineAnswer::Allow], custody).await;
    let (browser, sign_out) = sanctum::testing::signed_in(home.me);
    let function = "model:chat/chat@1.0.0#models";
    let browser = sanctum::Caller::from(browser);
    let started = home.start_as(&browser, None, OPENAI, function, json!({}));
    let run = started.await.unwrap();
    let started = worker.started.recv().await.unwrap();
    let mut runner = Runner::of(&home.opus, &started, "run_one");
    assert_eq!(runner.attach(&started).await, Reply::Ok(value("{}")));

    // Its session is over, and the run goes on to its end: its calls are
    // answered, a credential is still attached for it, and it completes.
    sign_out.cancel();
    let rate = r#"{"bucket":"b"}"#;
    assert_eq!(
        runner.call(Callback::TakeRate, rate).await.ok(),
        value("true")
    );
    let sent = runner
        .call(Callback::AttachedFetch, &models(1, CALL_ONE, ""))
        .await;
    assert!(matches!(sent, Reply::Frames(_)), "{sent:?}");
    assert_eq!(home.custody.asked().len(), 1);
    let output = value(r#"{"ok":{"status":200}}"#);
    let outcome = completed(&runner, 200);
    assert_eq!(runner.call(Callback::Complete, &outcome).await.ok(), output);
    assert_eq!(
        home.run(run).await.unwrap().state,
        RunState::Ended(RunEnd::Completed(output))
    );
}

#[tokio::test]
async fn a_home_that_lost_its_lease_answers_no_call_and_hands_no_credential_over() {
    let custody = FakeCustody::default().answers(Ok(head()));
    let (home, _worker, _run, mut runner) = looking_up(custody).await;
    let request = models(1, CALL_ONE, "");
    let lost_meanwhile = async {
        // Allowed, and its host being looked up.
        while home.hosts.looked_up().is_empty() {
            tokio::task::yield_now().await;
        }
        // Long enough that the home is no longer this process's to write,
        // and not so long that the attempt is anyone else's.
        home.clock.pass_ms(20_000);
        home.hosts.release("api.openai.com");
    };
    let (answered, ()) = tokio::join!(
        runner.call(Callback::AttachedFetch, &request),
        lost_meanwhile
    );
    let (error, fields) = answered.refused();
    assert_eq!(error, "unavailable");
    assert!(fields.contains(CALL_ONE));
    // The teller was asked nothing: the key went nowhere.
    assert!(home.custody.asked().is_empty());
    // No call of the runner is answered by a home that cannot commit: the
    // attempt's row says it is live, and no transaction proves it.
    let rate = r#"{"bucket":"b"}"#;
    for (callback, args) in [
        (Callback::TakeRate, rate.to_owned()),
        (Callback::PushDeltas, r#"{"deltas":[]}"#.to_owned()),
        (Callback::Complete, completed(&runner, 200)),
    ] {
        assert_eq!(
            runner.call(callback, &args).await.refused().0,
            "unavailable"
        );
    }
    // It is the home's own lease that is lost, and not the attempt's.
    let read = home.sanctum.store().read(|_| Ok::<_, prima::Refusal>(()));
    assert_eq!(read.await.unwrap_err().class, Class::NotOwner);
}

#[tokio::test]
async fn an_attempt_past_its_time_opens_nothing_in_any_transaction_before_anything_ends_it() {
    // A home whose Gate decides by its own rows, as a home's does. Nothing
    // of Opus's own runs here: no upkeep, and no call of a runner after the
    // attempt's time.
    let mut worker = Worker::serve();
    let (home, browser) = Home::open_live(&worker.runtime, Hosts::default(), listed(&[])).await;
    let start = || home.start_as(&browser, None, HTTP, "api#fetch", json!({}));
    let running = async |run| {
        let state = home.run(run).await.unwrap().state;
        matches!(state, RunState::Admitted | RunState::Running)
    };

    // One no runner has claimed, up to the time it may be claimed by.
    let run = start().await.unwrap();
    worker.started.recv().await.unwrap();
    home.clock.advance_ms(29_999);
    assert!(home.holds(run).await);
    assert_eq!(home.enters(run).await, Ok(()));
    assert!(running(run).await);
    home.clock.advance_ms(1);
    assert!(!home.holds(run).await);
    assert!(home.enters(run).await.is_err());
    assert!(expired(&home, run).await);

    // One a runner attached to, up to its lease's end.
    let run = start().await.unwrap();
    let started = worker.started.recv().await.unwrap();
    let mut runner = Runner::of(&home.opus, &started, "run_one");
    assert_eq!(runner.attach(&started).await, Reply::Ok(value("{}")));
    home.clock.advance_ms(179_999);
    assert!(home.holds(run).await);
    assert_eq!(home.enters(run).await, Ok(()));
    assert!(running(run).await);
    home.clock.advance_ms(1);
    assert!(!home.holds(run).await);
    assert!(home.enters(run).await.is_err());
    assert!(expired(&home, run).await);
    // Its runner's next call is answered the same, and writes it down.
    let rate = r#"{"bucket":"b"}"#;
    assert_eq!(
        runner.call(Callback::TakeRate, rate).await.refused().0,
        "ended"
    );
    assert!(expired(&home, run).await);
}

/// `browser` answers a card, as it stood at its revision, as a home's own
/// screen does.
async fn answers(
    home: &Home,
    browser: &sanctum::Caller,
    (card, revision): (CardId, u64),
    verdict: &str,
) {
    use sanctum::ops::{SystemHandlers, SystemSettle};
    let args = json!({ "card": card, "revision": revision, "verdict": verdict });
    let call = sanctum::RawCall::new(serde_json::value::to_raw_value(&args).unwrap().into());
    let sanctum = home.sanctum.clone();
    let settled = home.sanctum.gate().answer::<SystemSettle>(
        browser,
        call,
        |call| Box::pin(async move { SystemHandlers::settle(&*sanctum, call).await }),
        sanctum::unrepeatable,
    );
    settled.await.unwrap();
}

#[tokio::test]
async fn an_answer_to_a_card_wakes_the_run_that_waits_there_and_no_other() {
    for (verdict, allowed) in [("allow_once", true), ("deny", false)] {
        let mut worker = Worker::serve();
        let hosts = Hosts::default().at("wttr.in", public());
        let (home, browser) = Home::open_live(&worker.runtime, hosts, listed(&[])).await;
        home.opus.start();
        let (_ends, told) = home.tasks.take("opus.card").expect("Opus hears of cards");
        tokio::spawn(told);

        let asking = pin(1, "https://wttr.in/");
        let mut waiting = Vec::new();
        for runner in ["run_one", "run_two"] {
            let run = home.start_as(&browser, None, HTTP, "api#fetch", json!({}));
            let run = run.await.unwrap();
            let started = worker.started.recv().await.unwrap();
            let mut runner = Runner::of(&home.opus, &started, runner);
            assert_eq!(runner.attach(&started).await, Reply::Ok(value("{}")));
            let asked = runner.call(Callback::EgressPin, &asking).await;
            assert_eq!(asked.refused().0, "asked");
            let RunState::Parked(card) = home.run(run).await.unwrap().state else {
                panic!("it waits at a card")
            };
            waiting.push((run, runner, card));
        }
        let (other, mut others, _) = waiting.pop().unwrap();
        let (run, mut runner, card) = waiting.pop().unwrap();

        // It waits as long as nobody answers, and is told as somebody does.
        let long = r#"{"ask_no":1,"max_wait_ms":20000}"#;
        let (waited, ()) = tokio::join!(
            runner.call(Callback::QuestionWait, long),
            answers(&home, &browser, (card, 0), verdict)
        );
        let answer = if allowed { "allowed" } else { "denied" };
        assert_eq!(waited.ok(), value(&json!({ "answer": answer }).to_string()));
        assert_eq!(home.run(run).await.unwrap().state, RunState::Running);
        match runner.call(Callback::EgressPin, &asking).await {
            Reply::Ok(pin) => assert!(allowed && pin.get("ip").is_some()),
            refused => assert_eq!(
                (allowed, refused.refused().0),
                (false, "line_denied".into())
            ),
        }

        let short = r#"{"ask_no":1,"max_wait_ms":20}"#;
        let waited = others.call(Callback::QuestionWait, short).await.ok();
        assert_eq!(waited, value(r#"{"pending":true}"#));
        let state = home.run(other).await.unwrap().state;
        assert!(matches!(state, RunState::Parked(_)));
    }
}
