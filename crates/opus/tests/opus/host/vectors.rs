// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The cases of `host_api.json` that a home decides, played on one.

use std::collections::BTreeSet;

use prima::EntryId;
use prima::dest::Destination;
use prima::json::{Value, object};
use prima::testkit::{text, vectors};
use sanctum::VaultEntry;

use super::secrets::finds_nothing;
use super::*;
use crate::support::{posts_report, signed_report};

const VECTOR: &str = "r:local.vector";
/// Where the vectors' hosts are: a home connects to no address that
/// documentation has, and each stands for a public one.
const FOUR: &str = "93.184.215.";
const SIX: &str = "2606:4700::20";

/// One call of the vectors and what it is answered, as both stand on the
/// wire.
pub(super) struct Case {
    pub name: String,
    pub callback: Callback,
    pub args: String,
    pub answer: Option<Value>,
}

impl Case {
    fn read(case: &serde_json::Value) -> Self {
        let public = |of: &serde_json::Value| {
            let of = text(of).replace("203.0.113.", FOUR);
            of.replace("2001:db8::20", SIX)
        };
        let body: serde_json::Value = serde_json::from_str(&public(&case["body"])).unwrap();
        let callback = Callback::from_name(text(&body["op"])).unwrap();
        assert_eq!(callback.name(), text(&case["callback"]));
        Self {
            name: text(&case["name"]).to_owned(),
            callback,
            args: body["args"].to_string(),
            answer: case.get("answer").map(|answer| value(&public(answer))),
        }
    }

    fn all(cases: &serde_json::Value) -> Vec<Self> {
        prima::testkit::cases(cases)
            .iter()
            .map(Self::read)
            .collect()
    }

    async fn plays(&self, runner: &mut Runner) {
        let answered = wire(runner.call(self.callback, &self.args).await);
        let expected = self.answer.as_ref().map(told);
        assert_eq!(Some(told(&answered)), expected, "{}", self.name);
    }
}

/// The cases at `member` of a section, or of one that is a list of them.
pub(super) fn cases_of(section: &str, member: Option<&str>) -> Vec<Case> {
    let section = vectors("host_api").section(section);
    Case::all(member.map_or(section, |member| &section[member]))
}

/// What a runner was answered, as it stands on the wire.
pub(super) fn wire(reply: Reply) -> Value {
    match reply {
        Reply::Ok(answer) => object([("ok", answer), ("v", 4.into())]),
        Reply::Refused(error, mut fields) => {
            fields.insert("error".to_owned(), error.as_str().into());
            fields.insert("v".to_owned(), 4.into());
            Value::Object(fields)
        }
        other => panic!("neither an answer nor a refusal: {other:?}"),
    }
}

/// The name an answer refuses its call by.
fn error(answer: &Value) -> Option<&str> {
    answer.get("error").map(|error| error.as_text().unwrap())
}

/// A pin without what is each home's own: its id, and until when it holds.
/// A home may answer with any address its host is at.
fn pinned(answer: &Value) -> Option<Value> {
    let mut pin = answer.get("ok")?.as_object()?.clone();
    for own in ["id", "expires_at", "ip"] {
        pin.remove(own).unwrap();
    }
    Some(Value::Object(pin))
}

/// The text of an answer, for a failure that says more than its size.
fn told(answer: &Value) -> String {
    prima::json::write(answer)
}

/// `pinned`, of what the vectors say and of what a runner was answered.
fn assert_pins(case: &Case, answered: &Value) {
    let expected = case.answer.as_ref().unwrap();
    let same = pinned(answered).is_some() && pinned(answered) == pinned(expected);
    assert!(
        same || answered == expected,
        "{}: {}",
        case.name,
        told(answered)
    );
    if let Some(ip) = answered.get("ok").and_then(|pin| pin.get("ip")) {
        let ip = ip.as_text().unwrap();
        assert!(ip == SIX || ip.starts_with(FOUR), "{}", case.name);
    }
}

/// A home with the vectors' reagent, whose guarded calls go as `lines` say.
async fn holds_vector(lines: Vec<LineAnswer>, custody: FakeCustody) -> (Home, Worker) {
    let worker = Worker::serve().await;
    let at = |host: u8| format!("{FOUR}{host}").parse().unwrap();
    let hosts = Hosts::default()
        .at("api.example.test", at(10))
        .at("api.example.test", at(11))
        .at("wttr.in", at(30))
        .at("api.example.com", at(40));
    let home = Home::open(&worker.url, NOWHERE, lines, hosts, listed(&[]), custody).await;
    let attach = json!({ "in": "header", "name": "Authorization", "template": "Bearer {value}" });
    let bearer = |kind: &str| {
        json!({
            "type": kind, "reason": "to send", "fields": ["bearer"],
            "hosts": ["api.example.com"], "attach": attach,
        })
    };
    let declares = json!({
        "caps": {
            "egress": { "domains": ["*"], "schemes": ["https", "http"] },
            "storage": { "paths": ["data/notes/"], "actions": ["write"] },
        },
        "dependencies": { "static": ["r:local.vector:0.1.0"] },
        "needs": {
            "api_key": { "type": "api_key:service.test", "reason": "to read", "fields": ["api_key"] },
            "sent": bearer("api_key:example.com"),
        },
    });
    home.holds_version("vector", "0.1.0", declares).await;
    (home, worker)
}

fn sealed(text: &str) -> Result<Answer, prima::Refusal> {
    Ok(Answer::Disclosed {
        sealed: text.to_owned(),
    })
}

/// Everything a pin is refused by is met on a home, or by the rule that no
/// home need be asked about.
#[tokio::test]
async fn a_pin_is_answered_as_the_vectors_say() {
    let (home, mut worker) = holds_vector(vec![LineAnswer::Allow; 9], FakeCustody::default()).await;
    let (_, _, mut runner) = attached(&home, &mut worker, VECTOR, "api#go").await;
    let mut first = None;
    let mut met = BTreeSet::new();
    for case in cases_of("egress_pin_cases", None) {
        // A hop names the pin of this home that its request was given.
        let args = first.iter().fold(case.args.clone(), |args, id: &String| {
            args.replace("pin_Vx1", id)
        });
        let answered = wire(runner.call(case.callback, &args).await);
        assert_pins(&case, &answered);
        met.extend(error(&answered).map(str::to_owned));
        let id = answered.get("ok").and_then(|pin| pin.get("id"));
        first = first.or(id.map(|id| id.as_text().unwrap().to_owned()));
    }
    for case in cases_of("egress_pin_internal_purposes", None) {
        case.plays(&mut runner).await;
        met.extend(case.answer.as_ref().and_then(error).map(str::to_owned));
    }

    // What the person said, and what the manifest reaches, are played by the
    // cases below and in `core::egress`.
    for (section, member) in [
        ("guarded_cases", Some("pin")),
        ("guarded_cases", Some("pin_denied")),
        ("egress_policy_cases", None),
    ] {
        let cases = cases_of(section, member).into_iter();
        let refused = cases.filter(|case| case.callback == Callback::EgressPin);
        met.extend(refused.filter_map(|case| error(case.answer.as_ref()?).map(str::to_owned)));
    }
    let names = vectors("host_api").texts("pin_refusal_names");
    assert_eq!(met, names.into_iter().map(str::to_owned).collect());
}

#[tokio::test]
async fn a_guarded_call_is_answered_as_the_vectors_say() {
    let sections: Vec<_> = {
        let guarded = vectors("host_api").section("guarded_cases");
        guarded.as_object().unwrap().keys().collect()
    };
    assert_eq!(
        sections,
        ["attached", "pin", "pin_denied", "secret", "storage"]
    );
    for section in sections {
        let lines = match section.as_str() {
            "secret" => vec![LineAnswer::Allow, LineAnswer::Ask(card())],
            _ => vec![
                LineAnswer::Ask(card()),
                LineAnswer::Allow,
                LineAnswer::Allow,
            ],
        };
        let custody = match section.as_str() {
            "secret" => {
                let shown = FakeCustody::default().answers(sealed("s3cr3t"));
                let again = ["service.test", "api_key", "Need", "api_key", "api_key"];
                finds_nothing(shown, &again)
            }
            _ => FakeCustody::default().answers(Ok(head())),
        };
        let (home, mut worker) = holds_vector(lines, custody).await;
        let (run, _, mut runner) = attached(&home, &mut worker, VECTOR, "api#go").await;
        for case in cases_of("guarded_cases", Some(section)) {
            match (section.as_str(), case.name.as_str()) {
                // Its person answers while the runner waits.
                (_, "waited") => {
                    let settles = home.settle(card(), section != "pin_denied");
                    tokio::join!(case.plays(&mut runner), settles);
                }
                ("pin", "allowed" | "allowed_retried" | "recheck") => {
                    let answered = runner.call(case.callback, &case.args).await;
                    assert_pins(&case, &wire(answered));
                }
                // Its contents stand on the wire as every reagent's do.
                ("storage", _) => {
                    let mut args: serde_json::Value = serde_json::from_str(&case.args).unwrap();
                    let content = prima::b64::encode(text(&args["content"]).as_bytes());
                    args["content"] = json!(content);
                    let args = args.to_string();
                    let case = Case { args, ..case };
                    case.plays(&mut runner).await;
                }
                ("attached", _) => {
                    // The need this home's reagent names.
                    let args = case.args.replace(r#""api_key""#, r#""sent""#);
                    let answered = runner.call(case.callback, &args).await;
                    match &case.answer {
                        Some(answer) => assert_eq!(told(&wire(answered)), told(answer)),
                        None => assert!(matches!(answered, Reply::Frames(_)), "{answered:?}"),
                    }
                }
                // The teller seals what is shown for the runner itself.
                ("secret", "disclosed") => {
                    let answered = runner.call(case.callback, &case.args).await;
                    let shown = case.answer.as_ref().unwrap().get("ok").unwrap();
                    let shown = shown.as_text().unwrap().to_owned();
                    assert_eq!(answered, Reply::Plain(200, shown));
                }
                _ => case.plays(&mut runner).await,
            }
        }
        let state = home.run(run).await.unwrap().state;
        let waits = section == "secret";
        assert_eq!(matches!(state, RunState::Parked(_)), waits, "{section}");
        if section == "storage" {
            let (bytes, _) = home.papers.at(home.athanor, "data/notes/a.md").unwrap();
            assert_eq!(bytes, b"Paris: 12 degrees");
        }
    }
}

/// The person has an entry of the name Personal, and none of the name Work.
#[tokio::test]
async fn a_child_s_connection_is_answered_as_the_vectors_say() {
    let (home, mut worker) = holds_vector(vec![], FakeCustody::default()).await;
    let destination = Destination {
        hosts: vec![HostPattern::parse("api.example.com").unwrap()],
        scheme: Scheme::Https,
        port: 443,
        methods: vec![Method::Get],
        paths: Vec::new(),
    };
    let personal = VaultEntry {
        entry: EntryId::mint(1, [5; 10]),
        revision: 1,
        name: "Personal".to_owned(),
        destination,
        disclosable: true,
        live: true,
        entered: 1,
        expires_at: None,
    };
    home.rights.keep(home.me, personal);
    let (_, _, mut runner) = attached(&home, &mut worker, VECTOR, "api#go").await;
    let mut admitted = Vec::new();
    for case in cases_of("connection_cases", None) {
        if case.answer.as_ref().and_then(error).is_some() {
            case.plays(&mut runner).await;
            continue;
        }
        // An assignment is this home's own, and opens as one.
        let answer = runner.call(case.callback, &case.args).await.ok();
        let (assignment, _) = runner.child(&answer);
        assert_eq!(assignment.reagent.reference, "r:local.vector:0.1.0");
        admitted.push(assignment.attempt.execution_id);
    }
    admitted.dedup();
    assert_eq!(admitted.len(), 2);
}

/// One request, sent again under a fresh header once its answer was lost, is
/// that request: the child it was answered with is the one there is.
#[tokio::test]
async fn a_child_asked_for_again_is_answered_as_it_was() {
    let (home, mut worker) = holds_vector(vec![], FakeCustody::default()).await;
    let (_, _, mut runner) = attached(&home, &mut worker, VECTOR, "api#go").await;
    let section = vectors("host_api").section("retry_identity");
    let sent = section.as_object().unwrap();
    assert_eq!(sent.keys().collect::<Vec<_>>(), ["first", "second"]);
    let mut children = Vec::new();
    for request in sent.values() {
        let args = args_of(request);
        let answer = runner.call(Callback::AdmitChild, &args).await.ok();
        let (assignment, _) = runner.child(&answer);
        children.push(assignment.attempt.attempt);
    }
    assert_eq!(children[0], children[1]);
}

/// The arguments of a body of the vectors.
fn args_of(case: &serde_json::Value) -> String {
    let body: serde_json::Value = serde_json::from_str(text(&case["body"])).unwrap();
    body["args"].to_string()
}

#[tokio::test]
async fn a_batch_of_events_is_taken_once_and_at_its_own_route() {
    let (home, _worker) = home(vec![], FakeCustody::default()).await;
    let opus = &home.opus;
    let events = vectors("host_api").section("events_report");
    let refused = |error: &serde_json::Value| (200, json!({ "error": error, "v": 4 }));
    let read = |(status, body): (u16, String)| {
        let body: serde_json::Value = serde_json::from_str(&body).unwrap();
        (status, body)
    };
    let (callback, args) = (Callback::ReportEvents, args_of(events));
    let (header, body) = signed_report(callback, &args);
    let taken = posts_report(opus, callback, &header, &body).await;
    assert_eq!(taken, (200, text(&events["answer"]).to_owned()));
    // The very same again is of a sender that is gone.
    let again = posts_report(opus, callback, &header, &body).await;
    assert_eq!(read(again), refused(&events["replay_error"]));
    let off = &events["off_roster"];
    let answered = report(opus, callback, &args_of(off)).await;
    assert_eq!(read(answered), refused(&off["error"]));
    let other = &events["other_route"];
    let (header, body) = signed_report(callback, &args);
    let route = Callback::from_name(text(&other["route"])).unwrap();
    let answered = posts_report(opus, route, &header, &body).await;
    assert_eq!(read(answered), refused(&other["error"]));
}

/// A runner's exit ends what it held where the opening it names is this one
/// and its worker service says it as the wire has words for.
#[tokio::test]
async fn an_exit_is_taken_as_the_vectors_say() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    let exits = vectors("host_api").section("report");
    let ours = |case: &serde_json::Value, runner: &Runner| {
        let args = args_of(case);
        let said: serde_json::Value = serde_json::from_str(&args).unwrap();
        let (attempt, run_one) = (text(&said["attempts"][0]), text(&said["runner"]));
        let args = args.replace(attempt, &runner.attempt.attempt);
        // Its member is this opening's, but where another is what it is of.
        let own =
            text(&serde_json::from_str::<serde_json::Value>(&args_of(exits)).unwrap()["member"])
                .to_owned();
        args.replace(run_one, "run_one")
            .replace(&own, &runner.member)
    };
    let mut refusals = vec![&exits["cross_member"]];
    refusals.extend(prima::testkit::cases(&exits["memory_refusals"]));
    for taken in [exits, &exits["memory"]] {
        let (run, _, runner) = attached(&home, &mut worker, HTTP, "api#fetch").await;
        for case in &refusals {
            let answered = report(&home.opus, Callback::RunnerExited, &ours(case, &runner)).await;
            let refused = format!(r#"{{"v":4,"error":{}}}"#, case["error"]);
            assert_eq!(answered, (200, refused));
            assert_eq!(home.run(run).await.unwrap().state, RunState::Running);
        }
        let answered = report(&home.opus, Callback::RunnerExited, &ours(taken, &runner)).await;
        assert_eq!(answered, (200, text(&taken["answer"]).to_owned()));
        let state = home.run(run).await.unwrap().state;
        assert!(
            matches!(state, RunState::Ended(RunEnd::Failed(_))),
            "{state:?}"
        );
    }
}

/// Whose each section is: one added to the file is noticed here.
#[test]
fn every_section_is_somebody_s() {
    vectors("host_api").assert_sections(
        &[
            // Played here and in `questions`.
            "connection_cases",
            "egress_pin_cases",
            "egress_pin_internal_purposes",
            "events_report",
            "guarded_cases",
            "pin_refusal_names",
            "question_cases",
            "report",
            "retry_identity",
            // Read where their rule is: `core::egress`, `core::url`,
            // `locus::calls`.
            "calls",
            "egress_policy_cases",
            "max_report_events",
            "pinned_urls",
        ],
        &[
            // The wire's own, which `prima::locus` reads.
            "attached_requests",
            "auth_header",
            "body_refusals",
            "credential_headers",
            "domain_cases",
            "edge_checks",
            "frame_cases",
            "framing_headers",
            "header_rules",
            "keys",
            "max_answer_bytes",
            "max_body_bytes",
            "outcome_cases",
            "override_headers",
            "override_prefixes",
            "pin_purposes",
            "pin_requests",
            "pre_body_refusals",
            "retries",
            "routes",
            "standing",
            "timeouts_ms",
            "uncertain_ops",
            "version",
            "window_ms",
            // The runner's side, and its worker service's.
            "answer_bounds",
            "answer_outcomes",
            "connect_timeout_ms",
            "domain_bytes",
            "frame_body_bytes",
            "frame_splits",
            "frames_content_types",
            "host_headers",
            "method_bytes",
            "pin_answer_refusals",
            "pin_expiry",
            "request_sizes",
            "upcase_special",
            "urls",
        ],
    );
}
