// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the one card of a batch shows: all of it, or none.

use serde_json::json;

use super::*;
use crate::scene::disclose;

/// What a card shows of `ops`, if they come to anything.
pub(super) fn shown(board: &Board, ops: &Json) -> Option<Vec<String>> {
    let came = board.tries(By::aqua(person(1)), board.revision(), ops);
    let Ok(Outcome::Done(done)) = came else {
        return None;
    };
    let batch = checked(board.revision(), ops).unwrap();
    let brought: Vec<Asset> = batch
        .brings()
        .map(|it| Asset {
            id: it.asset.clone(),
            ..board.files[&it.file].clone()
        })
        .collect();
    Some(disclose::lines(&batch, &done, &brought))
}

fn lines(board: &Board, ops: &Json) -> Vec<String> {
    shown(board, ops).expect("it is done")
}

/// Reads an operation back from the line a card shows of it.
pub(super) fn read_back(line: &str) -> Json {
    let (verb, rest) = line.split_once(' ').unwrap();
    let from = rest.find('{');
    let held = |rest: &str| -> Json {
        let mut read = serde_json::Deserializer::from_str(rest).into_iter::<Json>();
        read.next().unwrap().unwrap()
    };
    match verb {
        "remove" => json!({ "remove": rest.split(' ').next().unwrap() }),
        "undo" => json!({ "undo": rest.parse::<u64>().unwrap() }),
        _ => json!({ verb: held(&rest[from.unwrap()..]) }),
    }
}

#[test]
fn what_a_card_shows_read_back_is_the_batch() {
    let mut board = Board::default();
    board.has_model("data/1.glb", &[(0, Some("lid")), (1, None)]);
    board
        .hand(json!([note("a"), note("b"), { "set": { "node": "b", "name": "The \"b\"" } }]))
        .applied();
    let ops = json!([
        note("n"), text("a", "Two\nlines · and {braces}"),
        { "place": { "node": "a", "at": { "after": "b" } } }, { "remove": "b" },
        { "bring": { "asset": "m", "file": "data/1.glb", "seen": 4 } },
    ]);
    let lines = lines(&board, &ops);
    assert_eq!(Json::from_iter(lines.iter().map(|it| read_back(it))), ops);
    assert_eq!(lines[3], "remove b (note \"The \\\"b\\\"\")");
    let hash = board.files["data/1.glb"].blob;
    assert!(
        lines[4].contains(&format!("which is glb of 1000 bytes, {hash}")),
        "{}",
        lines[4]
    );
    assert!(
        lines[4].ends_with("2 parts called [\"lid\"], movements called [\"walk\"]"),
        "{}",
        lines[4]
    );
}

/// What follows from an operation is put in front of others as much as what
/// it says.
#[test]
fn what_follows_from_a_batch_is_shown_with_it() {
    let mut board = Board::default();
    board.hand(json!([note("a"), note("b"), connector("k", "a", "b"), { "set": { "node": "b", "align_to": { "node": "a", "side": "below" } } }])).applied();
    let shown = lines(&board, &json!([{ "remove": "a" }]));
    assert_eq!(
        shown,
        [
            "remove a (note)",
            "also take align_to out of b",
            "also remove k (connector)"
        ]
    );
    board.hand(json!([{ "remove": "a" }])).applied();
    // What an undo brings back is shown whole.
    board.kept.get_mut(&2).unwrap().0 = By::aqua(person(1));
    let shown = lines(&board, &json!([{ "undo": 2 }]));
    assert_eq!(shown[0], "undo 2");
    assert_eq!(shown[1], "bring back a (note) {\"text\":\"a\"}");
    assert!(
        shown[2].starts_with("also set b align_to to {"),
        "{}",
        shown[2]
    );
    assert!(
        shown[3].starts_with("bring back k (connector) {\"from\""),
        "{}",
        shown[3]
    );
}

#[test]
fn a_card_holds_each_line_whole_and_nothing_nobody_would_see() {
    let short = vec!["add {}".to_owned(); 40];
    let facts = disclose::facts(&short);
    assert_eq!(facts.len(), 1);
    assert_eq!(facts[0].value.matches("add {}").count(), 40);
    let long = vec![
        "a".repeat(500),
        "b".repeat(1_300),
        "c".to_owned(),
        "x\u{200b}y".to_owned(),
    ];
    let facts = disclose::facts(&long);
    let sizes: Vec<_> = facts.iter().map(|it| it.value.chars().count()).collect();
    assert!(sizes.iter().all(|size| *size <= 512), "{sizes:?}");
    let all: String = facts.iter().map(|it| it.value.as_str()).collect();
    assert_eq!(
        all.matches('b').count(),
        1_300 + usize::from(all.contains("\\u{200b}"))
    );
    assert!(all.contains("x\\u{200b}y"));
    assert!(facts.iter().all(|it| it.untrusted));
}
