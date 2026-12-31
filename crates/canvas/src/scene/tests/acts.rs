// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a control takes, and what it does with it.

use serde_json::json;

use super::*;
use crate::ops::canvas::Did;
use crate::scene::act::{Answer, Said, effect};

fn did(did: Json) -> Did {
    serde_json::from_value(did).unwrap()
}

fn control(node: &str, is: Json) -> Json {
    json!({ "add": { "node": node, "is": is } })
}

#[test]
fn each_control_is_used_its_own_way() {
    let mut board = Board::default();
    board
        .hand(json!([
            control("b", json!({ "button": { "label": "Go" } })),
            control("s", json!({ "slider": { "label": "How far", "least": 0, "most": 10, "step": 4, "decimals": 1, "unit": "mm" } })),
            control("t", json!({ "toggle": { "label": "On", "tells": true } })),
            control("f", json!({ "form": { "title": "Who?", "send": "Send", "fields": [
                { "key": "who", "label": "Name", "asks": "words", "needed": true }] } })),
            note("n"),
        ]))
        .applied();
    let does =
        |node: &str, what: Json| effect(&board.doc, board.doc.get(&id(node)).unwrap(), &did(what));
    let sent = json!({ "sent": [{ "key": "who", "value": { "words": "Ada" } }] });
    let ways = [
        ("b", json!({ "pressed": {} })),
        ("s", json!({ "moved": 4 })),
        ("t", json!({ "switched": true })),
        ("f", sent),
    ];
    for (node, _) in &ways {
        for (of, what) in &ways {
            assert_eq!(
                does(node, what.clone()).is_ok(),
                node == of,
                "{node} {what}"
            );
        }
    }
    assert!(does("n", json!({ "pressed": {} })).is_err());
    let moved = does("s", json!({ "moved": 8 })).unwrap();
    assert_eq!(moved.writes, Some((id("s"), "value".to_owned(), json!(8))));
    assert_eq!(
        moved.said,
        Said::Moved {
            value: 8,
            decimals: 1,
            unit: "mm".to_owned()
        }
    );
    assert_eq!((moved.tells, moved.label.as_str()), (false, "How far"));
    // The end is one of its places too.
    assert!(does("s", json!({ "moved": 10 })).is_ok());
    for past in [-1, 11, 5] {
        assert_eq!(
            does("s", json!({ "moved": past }))
                .unwrap_err()
                .reason
                .as_str(),
            "value_out_of_range"
        );
    }
    let switched = does("t", json!({ "switched": true })).unwrap();
    assert_eq!(
        (switched.writes, switched.tells),
        (Some((id("t"), "is_on".to_owned(), json!(true))), true)
    );
}

#[test]
fn a_control_that_moves_a_parameter_writes_that_and_goes_as_far() {
    let mut board = Board::default();
    let model = inside(
        "yard",
        control(
            "m",
            json!({ "model": {
        "recipe": { "made_with": "g", "source": "" },
        "params": [{ "key": "gap", "value": 5, "least": 0, "most": 10, "unit": "mm" }, { "key": "lit", "value": 0, "decimals": 1 }] } }),
        ),
    );
    let moves = |param: &str| json!({ "node": "m", "param": param });
    board
        .hand(json!([
            scene("yard"),
            model,
            control(
                "s",
                json!({ "slider": { "label": "Gap", "moves": moves("gap") } })
            ),
            control(
                "t",
                json!({ "toggle": { "label": "Lit", "moves": moves("lit") } })
            )
        ]))
        .applied();
    let does =
        |node: &str, what: Json| effect(&board.doc, board.doc.get(&id(node)).unwrap(), &did(what));
    let writes = does("s", json!({ "moved": 7 })).unwrap().writes.unwrap();
    let param = json!({ "key": "gap", "value": 7, "least": 0, "most": 10, "unit": "mm" });
    assert_eq!(writes, (id("m"), "params.gap".to_owned(), param));
    assert!(does("s", json!({ "moved": 11 })).is_err());
    let lit = |on: bool| {
        does("t", json!({ "switched": on }))
            .unwrap()
            .writes
            .unwrap()
            .2["value"]
            .clone()
    };
    assert_eq!((lit(true), lit(false)), (json!(10), json!(0)));
}

#[test]
fn a_form_is_answered_whole_or_not_at_all() {
    let mut board = Board::default();
    let field = |key: &str, asks: &str, needed: bool| {
        let mut field =
            json!({ "key": key, "label": key.to_uppercase(), "asks": asks, "needed": needed });
        if ["one", "many"].contains(&asks) {
            field["choices"] = json!(["Red", "Blue"]);
        }
        field
    };
    let fields = [
        ("w", "words", true),
        ("n", "figure", false),
        ("d", "date", false),
        ("o", "one", false),
        ("m", "many", false),
        ("y", "yes_or_no", false),
    ];
    let fields: Vec<_> = fields
        .map(|(key, asks, needed)| field(key, asks, needed))
        .into();
    board
        .hand(json!([control(
            "f",
            json!({ "form": { "send": "Send it", "fields": fields } })
        )]))
        .applied();
    let send = |answers: Json| {
        let sent: Vec<Json> = answers
            .as_object()
            .unwrap()
            .iter()
            .map(|(key, value)| json!({ "key": key, "value": value }))
            .collect();
        effect(
            &board.doc,
            board.doc.get(&id("f")).unwrap(),
            &did(json!({ "sent": sent })),
        )
    };
    let whole = json!({ "w": { "words": "Hi" }, "n": { "words": "-1.5" }, "d": { "words": "2026-12-28" },
        "o": { "picked": [1] }, "m": { "picked": [0, 1] }, "y": { "yes": false } });
    let said = send(whole.clone()).unwrap();
    // As the person read each, in the form's own order.
    let words = |text: &str| Answer::Words(text.to_owned());
    let picked = |all: &[&str]| Answer::Picked(all.iter().map(|it| (*it).to_owned()).collect());
    let expected = [
        ("W", words("Hi")),
        ("N", words("-1.5")),
        ("D", words("2026-12-28")),
        ("O", picked(&["Blue"])),
        ("M", picked(&["Red", "Blue"])),
        ("Y", Answer::Yes(false)),
    ];
    assert_eq!(
        said.said,
        Said::Sent(expected.map(|(label, it)| (label.to_owned(), it)).into())
    );
    assert_eq!(
        (said.label.as_str(), said.tells, said.writes),
        ("Send it", true, None)
    );
    assert!(send(json!({ "w": { "words": "Hi" } })).is_ok());
    for (key, value, why) in [
        ("w", json!({ "words": "  " }), "answer_missing"),
        ("w", json!({ "yes": true }), "answer_of_another_type"),
        ("w", json!({ "words": "a\u{202e}b" }), "text_unshown"),
        ("n", json!({ "words": "1e3" }), "answer_of_another_type"),
        (
            "d",
            json!({ "words": "2026-02-30" }),
            "answer_of_another_type",
        ),
        ("o", json!({ "picked": [0, 1] }), "answer_of_another_type"),
        ("o", json!({ "picked": [2] }), "answer_of_another_type"),
        ("m", json!({ "picked": [1, 1] }), "answer_of_another_type"),
        ("y", json!({ "picked": [0] }), "answer_of_another_type"),
        ("x", json!({ "yes": true }), "answer_unasked"),
    ] {
        let mut answers = whole.clone();
        answers[key] = value;
        assert_eq!(send(answers).unwrap_err().reason.as_str(), why, "{key}");
    }
    assert_eq!(
        send(json!({})).unwrap_err().reason.as_str(),
        "answer_missing"
    );
    let long = json!({ "w": { "words": "a".repeat(2_000) }, "n": { "words": "1".repeat(2_000) }, "d": { "words": "2".repeat(100) } });
    assert_eq!(send(long).unwrap_err().reason.as_str(), "answers_too_long");
}
