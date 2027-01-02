// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `native_sign_in.json`: `cyfr-native-sign-in/v3`, and what signs an app in.

use std::collections::BTreeSet;
use std::sync::{Arc, Mutex};

use prima::b64;
use prima::digest::Digest;
use prima::identity::grammar::Address;
use prima::identity::sign_in::{PasskeyAnswer, parse_fragment};
use prima::testkit::{Vectors, integer, own_vectors, text};
use prism_host::links::{AttemptId, Return, SCHEME};
use prism_host::outside::Draw;
use prism_host::signin::{
    ATTEMPT_MS, Act, Attempt, CLOCK_MS, Called, Directory, Failure, KEPT_MS, SignIn, Step,
    is_in_time,
};
use prism_host::testkit::{FakeHolder, FakeLockWatch, FakeLog};
use serde_json::{Value as Json, json};

use crate::{json as read_json, value};

fn vectors() -> Vectors {
    own_vectors("native_sign_in")
}

fn bytes(json: &Json) -> [u8; 32] {
    b64::decode_url(text(json)).unwrap().try_into().unwrap()
}

/// The attempt that the vectors say, which is drawn once.
struct Drawn(Mutex<Option<[u8; 32]>>);

impl Draw for Drawn {
    fn fill(&self, bytes: &mut [u8]) {
        let drawn = self.0.lock().unwrap().take();
        bytes.copy_from_slice(&drawn.expect("an attempt is drawn"));
    }
}

/// An app that nobody is signed in to, of the accounts at `directory`, as its person
/// begins `attempt` `at` a time, and what it does then.
fn begun(directory: &str, attempt: &Json, at: u64) -> (SignIn, Vec<Act>) {
    let holder = FakeHolder::empty(Arc::new(FakeLockWatch::unlocked()));
    let directory = Address::parse(directory).unwrap();
    let mut sign_in = SignIn::new(Arc::new(holder), directory, None);
    let acts = sign_in.start(&Drawn(Mutex::new(Some(bytes(attempt)))), at);
    (sign_in, acts)
}

fn written(answer: &PasskeyAnswer) -> Json {
    read_json(&prima::json::write(&answer.to_json()))
}

#[test]
fn the_protocol_and_its_limits_are_the_hosts() {
    let vectors = vectors();
    let read = [
        "protocol", "version", "scheme", "limits", "requests", "ends", "asked", "returns",
        "refused", "logs", "answers",
    ];
    // What a page refuses is the page's, and a home's question `realm::confirming`'s.
    vectors.assert_sections(&read, &["request_refusals", "let_in"]);
    assert_eq!(vectors.section("protocol"), "cyfr-native-sign-in/v3");
    assert_eq!(vectors.section("scheme"), SCHEME);
    let limits = vectors.section("limits");
    assert_eq!(limits["attempt_ms"], ATTEMPT_MS);
    assert_eq!(limits["clock_ms"], CLOCK_MS);
    assert_eq!(limits["kept_ms"], KEPT_MS);
    assert_eq!(limits["attempt_bytes"], 32);
}

#[test]
fn the_account_pages_are_opened_with_one_request() {
    let vectors = vectors();
    for case in vectors.cases("requests") {
        let (why, request) = (&case["why"], &case["request"]);
        assert_eq!(request["v"], *vectors.section("version"), "{why}");
        let at = integer(&case["at"]);
        let (_, acts) = begun(text(&case["origin"]), &request["attempt"], at);
        let [
            Act::Keep(kept),
            Act::Show(Step::Waiting { instead: false }),
            Act::Open(address),
        ] = &acts[..]
        else {
            panic!("{why}: {acts:?}");
        };
        assert_eq!(address.0, text(&case["address"]), "{why}");
        let (_, fragment) = address.0.split_once('#').unwrap();
        assert_eq!(parse_fragment(fragment).unwrap(), value(request), "{why}");
        assert_eq!(kept.id.encoded(), text(&request["attempt"]), "{why}");
        assert_eq!(kept.expires_at, integer(&request["expires_at"]), "{why}");
        assert_eq!(kept.expires_at, at + ATTEMPT_MS, "{why}");
        assert_eq!(Attempt::read(&kept.to_json()).as_ref(), Ok(kept));
    }
    // A page reads what this host opens it with, whichever of their clocks is
    // ahead by no more than the room there is. The host asks for a passkey itself
    // over nothing that the page would not read.
    for case in vectors.cases("ends") {
        let (ends, at) = (integer(&case["expires_at"]), integer(&case["at"]));
        assert_eq!(case["read"], is_in_time(ends, at), "{}", case["why"]);
        assert!(!is_in_time(at, at), "it is over as it ends");
    }
}

/// What the passkey signs, as the system is asked for it where that has the passkeys
/// of the pages, and as the tests' own account signs it (`FakeLog::signs_in`).
#[test]
fn the_attempt_alone_is_signed() {
    for case in vectors().cases("asked") {
        let challenge = Digest::parse(text(&case["challenge"])).unwrap();
        assert_eq!(Digest::of(text(&case["text"]).as_bytes()), challenge);
        let attempt = AttemptId::parse(text(&case["attempt"])).unwrap();
        let answer = FakeLog::new(1).signs_in(&attempt);
        let client: Json = serde_json::from_slice(&answer.assertion.client_data).unwrap();
        assert_eq!(client["challenge"], b64::encode_url(challenge.as_bytes()));
        let (sign_in, _) = begun("https://account.example", &case["attempt"], 0);
        let mut sign_in = sign_in.with_passkeys(true);
        sign_in.cancel();
        let draw = Drawn(Mutex::new(Some(bytes(&case["attempt"]))));
        let acts = sign_in.start(&draw, 0);
        assert!(
            matches!(&acts[..], [.., Act::Ask(ask)] if ask.challenge == challenge),
            "{acts:?}"
        );
    }
}

#[test]
fn a_link_is_one_of_three_endings_or_is_none() {
    let vectors = vectors();
    for case in vectors.cases("returns") {
        let reads = match Return::parse(text(&case["link"])) {
            Some(Return::Done(answer)) => json!({"done": written(&answer)}),
            Some(Return::LetIn(answer)) => json!({"let_in": written(&answer)}),
            Some(Return::None { attempt }) => json!({"none": attempt.encoded()}),
            other => panic!("{}: {other:?}", case["why"]),
        };
        assert_eq!(reads, case["reads"], "{}", case["why"]);
    }
    for case in vectors.cases("refused") {
        let read = Return::parse(text(&case["link"]));
        assert!(read.is_none(), "{}: {read:?}", case["why"]);
    }
}

/// What came of an answer, in the words of the vectors as far as the person hears them
/// apart.
fn outcome(acts: &[Act]) -> &'static str {
    match acts {
        [] => "unknown_challenge",
        [Act::Forget, Act::Remember(account), Act::SignedIn(id)]
            if account.signed_in && account.identifier == *id =>
        {
            "ok"
        }
        [Act::Forget, Act::Show(Step::Failed(Failure::NotTrusted))] => "wrong_identifier",
        [
            Act::Forget,
            Act::Show(Step::Failed(Failure::UnknownPasskey)),
        ] => "unknown_passkey",
        other => panic!("{other:?}"),
    }
}

/// A passkey's answer, held to the attempt and to the account's log, signs somebody in,
/// and nothing else does.
#[test]
fn an_app_is_signed_in_by_what_a_passkey_signed_and_by_nothing_else() {
    let vectors = vectors();
    let mut read = BTreeSet::new();
    for case in vectors.cases("answers") {
        let (why, name) = (text(&case["why"]), text(&case["log"]));
        read.insert(name);
        let log: Vec<_> = vectors.section("logs")[name]
            .as_array()
            .unwrap()
            .iter()
            .map(value)
            .collect();
        let genesis = &vectors.section("logs")[name][0];
        let (mut sign_in, _) = begun(text(&genesis["directory"]), &case["attempt"], 0);
        let answer = PasskeyAnswer::read(&value(&case["answer"])).unwrap();
        let account = answer.identifier;
        let back = Return::Done(Box::new(answer));
        let acts = sign_in.returned(&back, 1);
        let came = if acts.is_empty() {
            outcome(&acts)
        } else {
            let handle = Called::Unread;
            let directory = Directory::Answered { log, handle };
            outcome(&sign_in.read(&account, &directory, 2))
        };
        let wanted = match case.get("error").map(text) {
            None => "ok",
            Some(same @ ("unknown_challenge" | "wrong_identifier")) => same,
            Some(_) => "unknown_passkey",
        };
        assert_eq!(came, wanted, "{why}");
        assert_eq!(sign_in.is_signed_in(), wanted == "ok", "{why}");
    }
    let logs = vectors.section("logs").as_object().unwrap();
    assert!(logs.keys().all(|it| read.contains(it.as_str())));
}
