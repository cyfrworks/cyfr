// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use super::{Curves, Json, bytes, home, key, refusal, result, said, value};
use crate::device::came::READS;
use crate::device::whose::{
    Answer, FURTHEST_MS, HomeKey, MOST_MS, NONCE_BYTES, PATH, PROTOCOL, Question, STATEMENT,
    Statement, TOLERANCE_MS,
};
use crate::identity::grammar::Home;
use crate::link::PeerKey;
use crate::testkit::{Vectors, integer, text, vectors};

fn peer(case: &Json) -> Option<PeerKey> {
    let named = case.get("peer")?;
    Some(PeerKey::parse(text(named)).unwrap())
}

fn question(case: &Json) -> Question {
    let reads = integer(&case["reads"]);
    let asked = Question::new(
        home(&case["home"]),
        peer(case),
        bytes(&case["nonce"]),
        reads,
    );
    asked.unwrap_or_else(|| panic!("{case}"))
}

fn answer(case: &Json) -> Answer {
    Answer::read(&value(&case["answer"])).unwrap()
}

/// What the home `by` says of the key `of` until `until`.
fn statement(keys: &Json, by: &Json, of: &Json, until: u64) -> Statement {
    let answers = key(&keys[text(of)]).verifying_key().to_bytes();
    Statement::make(answers, until, &key(&keys[text(by)]))
}

fn until(vectors: &Vectors) -> u64 {
    integer(&vectors.cases("statements")[0]["statement"]["until"])
}

#[test]
fn the_file_is_read_whole() {
    let vectors = vectors("home_proof");
    vectors.assert_sections(
        &[
            "protocol",
            "statement_protocol",
            "path",
            "nonce_bytes",
            "reads",
            "least",
            "spoken",
            "statement_most_ms",
            "furthest_ms",
            "tolerance_ms",
            "keys",
            "statements",
            "questions",
            "answers",
            "cases",
            "no_questions",
            "no_queries",
            "answer_refusals",
        ],
        &[],
    );
    assert_eq!(vectors.section("protocol"), PROTOCOL);
    assert_eq!(vectors.section("statement_protocol"), STATEMENT);
    assert_eq!(vectors.section("path"), PATH);
    for (name, here) in [
        ("nonce_bytes", NONCE_BYTES as u64),
        ("statement_most_ms", MOST_MS),
        ("furthest_ms", FURTHEST_MS),
        ("tolerance_ms", TOLERANCE_MS),
    ] {
        assert_eq!(integer(vectors.section(name)), here, "{name}");
    }
}

#[test]
fn a_statement_is_what_the_lasting_key_signs() {
    let vectors = vectors("home_proof");
    let keys = vectors.section("keys");
    for case in vectors.cases("statements") {
        let (said, by) = (&case["statement"], &keys[text(&case["by"])]);
        let (of, until) = (bytes(&case["key"]), integer(&said["until"]));
        assert_eq!(Statement::signing_bytes(&of, until), text(&case["signed"]));
        let made = Statement::make(of, until, &key(by));
        assert_eq!(made.until(), until);
        assert_eq!(*made.sig(), bytes(&said["sig"]));
        // Its parts come from the teller, one by one.
        assert_eq!(Statement::of(of, until, bytes(&said["sig"])), made);
    }
}

#[test]
fn a_question_and_its_answer_are_written_one_way() {
    let vectors = vectors("home_proof");
    let (keys, questions) = (vectors.section("keys"), vectors.section("questions"));
    for (name, case) in questions.as_object().unwrap() {
        let asked = question(case);
        let home_reads = integer(&case["home_reads"]);
        assert_eq!(asked.signing_bytes(home_reads), text(&case["signed"]));
        assert_eq!(asked.target(), text(&case["target"]), "{name}");
        let (path, query) = text(&case["target"]).split_once('?').unwrap();
        assert_eq!(path, PATH);
        let read = (bytes(&case["nonce"]), integer(&case["reads"]));
        assert_eq!(Question::asked_by(query), Some(read), "{name}");
    }
    for (name, case) in vectors.section("answers").as_object().unwrap() {
        let asked = &questions[text(&case["question"])];
        let home_reads = integer(&asked["home_reads"]);
        let stated = statement(keys, &case["statement_by"], &case["by"], until(&vectors));
        let answers = key(&keys[text(&case["by"])]);
        // One of them is signed by a key that its statement does not name.
        let given = if name == "by_another_opening" {
            let named = key(&keys["opening_1"]).verifying_key().to_bytes();
            Statement::make(named, until(&vectors), &key(&keys["home_1"]))
        } else {
            stated
        };
        let made = question(asked).answer(given, home_reads, &answers);
        assert_eq!(made, answer(case), "{name}");
        assert_eq!(made.reads(), home_reads, "{name}");
        assert_eq!(made.to_json(), value(&case["answer"]), "{name}");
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
        let key = HomeKey::parse(text(&keys[text(&case["key"])]["public"])).unwrap();
        let is_its = came.is_of(&key, &asked, integer(&case["now_ms"]), &Curves);
        let is_its = is_its.map_err(|why| (why.name().to_owned(), None));
        assert_eq!(is_its, result(case), "{case}");
    }
}

#[test]
fn the_key_that_answers_for_now_makes_no_statement() {
    let vectors = vectors("home_proof");
    let keys = vectors.section("keys");
    let (lasting, opening) = (key(&keys["home_1"]), key(&keys["opening_1"]));
    let asked = question(&vectors.section("questions")["domain"]);
    let now = until(&vectors) - 1;
    // Whoever took it vouches for a key of their own by it.
    let own = key(&keys["opening_2"]);
    let stated = Statement::make(own.verifying_key().to_bytes(), now + 1, &opening);
    let came = asked.answer(stated, READS, &own);
    let known = HomeKey::of(lasting.verifying_key().to_bytes());
    let why = came.is_of(&known, &asked, now, &Curves).unwrap_err();
    assert_eq!(why.name(), "another_key");
}

#[test]
fn what_asks_nothing_and_what_answers_nothing() {
    let vectors = vectors("home_proof");
    let nonce = bytes(&vectors.section("questions")["domain"]["nonce"]);
    for case in vectors.cases("no_questions") {
        let at = Home::parse(text(&case["home"])).unwrap();
        let reads = integer(&case["reads"]);
        let asked = Question::new(at, peer(case), nonce, reads);
        assert_eq!(asked, None, "{case}");
    }
    for case in vectors.cases("no_queries") {
        assert_eq!(Question::asked_by(text(&case["query"])), None, "{case}");
    }
    for case in vectors.cases("answer_refusals") {
        let why = Answer::read(&value(&case["answer"])).unwrap_err();
        assert_eq!(said(&why), refusal(case), "{case}");
    }
}
