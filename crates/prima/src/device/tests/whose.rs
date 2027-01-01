// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use super::{Curve, Json, bytes, home, key, refusal, said, value};
use crate::device::whose::{Answer, NONCE_BYTES, PATH, PROTOCOL, Question};
use crate::identity::grammar::Home;
use crate::link::PeerKey;
use crate::testkit::{integer, text, vectors};

fn peer(case: &Json) -> Option<PeerKey> {
    let named = case.get("peer")?;
    Some(PeerKey::parse(text(named)).unwrap())
}

fn question(case: &Json) -> Question {
    let asked = Question::new(home(&case["home"]), peer(case), bytes(&case["nonce"]));
    asked.unwrap_or_else(|| panic!("{case}"))
}

fn answer(case: &Json) -> Answer {
    Answer::read(&value(&case["answer"])).unwrap()
}

#[test]
fn a_question_and_its_answer_are_written_one_way() {
    let vectors = vectors("home_proof");
    vectors.assert_sections(
        &[
            "protocol",
            "path",
            "nonce_bytes",
            "keys",
            "questions",
            "answers",
            "cases",
            "no_questions",
            "no_nonces",
            "answer_refusals",
        ],
        &["comment"],
    );
    assert_eq!(vectors.section("protocol"), PROTOCOL);
    assert_eq!(vectors.section("path"), PATH);
    assert_eq!(integer(vectors.section("nonce_bytes")), NONCE_BYTES as u64);
    let (keys, questions) = (vectors.section("keys"), vectors.section("questions"));
    for (name, case) in questions.as_object().unwrap() {
        let asked = question(case);
        assert_eq!(asked.signing_bytes(), text(&case["signed"]), "{name}");
        assert_eq!(asked.target(), text(&case["target"]), "{name}");
        let (path, query) = text(&case["target"]).split_once('?').unwrap();
        assert_eq!(path, PATH);
        assert_eq!(Question::asked_by(query), Some(bytes(&case["nonce"])));
    }
    let answers = vectors.section("answers").as_object().unwrap();
    for (name, case) in answers {
        let of = name.strip_suffix("_by_another").unwrap_or(name);
        let of = questions.get(name).unwrap_or(&questions[of]);
        let signs = key(&keys[text(&case["by"])]);
        assert_eq!(question(of).answer(&signs), answer(case), "{name}");
        assert_eq!(answer(case).to_json(), value(&case["answer"]), "{name}");
    }
}

#[test]
fn an_answer_is_good_for_the_connection_it_was_asked_on_alone() {
    let vectors = vectors("home_proof");
    let (keys, questions) = (vectors.section("keys"), vectors.section("questions"));
    let answers = vectors.section("answers");
    for case in vectors.cases("cases") {
        let asked = question(&questions[text(&case["question"])]);
        let came = answer(&answers[text(&case["answer"])]);
        let key = bytes(&keys[text(&case["key"])]["public"]);
        let is_its = case["is_its"].as_bool().unwrap();
        assert_eq!(came.is_of(&key, &asked, &Curve), is_its, "{case}");
    }
}

#[test]
fn what_asks_nothing_and_what_answers_nothing() {
    let vectors = vectors("home_proof");
    for case in vectors.cases("no_questions") {
        let at = Home::parse(text(&case["home"])).unwrap();
        let asked = Question::new(at, peer(case), [1; NONCE_BYTES]);
        assert_eq!(asked, None, "{case}");
    }
    for case in vectors.cases("no_nonces") {
        assert_eq!(Question::asked_by(text(&case["query"])), None, "{case}");
    }
    for case in vectors.cases("answer_refusals") {
        let why = Answer::read(&value(&case["answer"])).unwrap_err();
        assert_eq!(said(&why), refusal(case), "{case}");
    }
}
