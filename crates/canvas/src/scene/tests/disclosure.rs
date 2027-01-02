// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the one card of a batch shows: all of it, or none.

use serde_json::{Map, json};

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
    let mut read = Read(line);
    if read.has("undo what was done at revision ") {
        return json!({ "undo": read.value("") });
    }
    if read.has("bring in your file ") {
        let file = read.value("");
        assert!(read.has(" at revision "));
        let seen = read.value("");
        assert!(read.has(" as "));
        let asset = read.until(&[':']);
        return json!({ "bring": { "asset": asset, "file": file, "seen": seen } });
    }
    let (verb, rest) = line.split_once(' ').unwrap();
    let mut read = Read(rest);
    let node = read.until(&[' ', ':']);
    if verb == "remove" {
        return json!({ "remove": node });
    }
    let mut kind = String::new();
    if read.has(" (") {
        kind = read.until(&[' ', ')']).to_owned();
        if read.has(" ") {
            read.value("");
        }
        assert!(read.has(")"));
    }
    let common: &[&str] = match verb {
        "add" => &["align_to", "at", "name", "rect"],
        "change" => &["align_to", "hidden", "locked", "name", "rect", "without"],
        _ => &["at"],
    };
    let place = |name: &str| match common.contains(&name) {
        true => name.to_owned(),
        false => format!("{kind}.{name}"),
    };
    let all = match read.has(": ") {
        true => read.members(&place),
        false => Map::new(),
    };
    let (mut whole, own): (Map<_, _>, Map<_, _>) = all
        .into_iter()
        .partition(|(name, _)| common.contains(&name.as_str()));
    whole.insert("node".into(), node.into());
    match verb {
        "add" => _ = whole.insert("is".into(), json!({ kind: own })),
        "change" if !own.is_empty() => _ = whole.insert("to".into(), json!({ kind: own })),
        _ => assert!(own.is_empty()),
    }
    json!({ match verb { "change" => "set", "move" => "place", add => add }: whole })
}

/// What is left to read of a line.
struct Read<'a>(&'a str);

impl<'a> Read<'a> {
    fn has(&mut self, next: &str) -> bool {
        let rest = self.0.strip_prefix(next);
        self.0 = rest.unwrap_or(self.0);
        rest.is_some()
    }

    fn until(&mut self, ends: &[char]) -> &'a str {
        let (read, rest) = self.0.split_at(self.0.find(ends).unwrap_or(self.0.len()));
        self.0 = rest;
        read
    }

    /// Every `name: value` up to the end of what holds them, each of which stands
    /// where `place` says.
    fn members(&mut self, place: &dyn Fn(&str) -> String) -> Map<String, Json> {
        let mut read = Map::new();
        loop {
            let name = self.until(&[':']).replace(' ', "_");
            assert!(self.has(": "), "{}", self.0);
            let value = self.value(&place(&name));
            assert!(read.insert(name, value).is_none());
            if !self.has(", ") {
                return read;
            }
        }
    }

    fn value(&mut self, place: &str) -> Json {
        if self
            .0
            .starts_with(|it: char| it == '-' || it.is_ascii_digit())
        {
            let number = self.until(&[',', ')', ' ', ':']);
            return serde_json::from_str(number).unwrap();
        }
        if self.0.starts_with('"') {
            let mut read = serde_json::Deserializer::from_str(self.0).into_iter::<Json>();
            let value = read.next().unwrap().unwrap();
            self.0 = &self.0[read.byte_offset()..];
            return value;
        }
        if self.has("()") {
            return json!({});
        }
        if !self.has("(") {
            return match self.until(&[',', ')']) {
                "yes" => true.into(),
                "no" => false.into(),
                "none" if !disclose::is_word(place, "none") => json!([]),
                word if place == "without" => match word.split_once(" \"") {
                    None => word.replace(' ', "_").into(),
                    Some((list, entry)) => {
                        let entry = entry.trim_end_matches('"');
                        format!("{}.{entry}", list.replace(' ', "_")).into()
                    }
                },
                word => word.replace(' ', "_").into(),
            };
        }
        let is_plain = |it: char| it.is_ascii_lowercase() || it == ' ';
        let after = self.0.trim_start_matches(is_plain);
        let held = if after.len() < self.0.len() && after.starts_with(": ") {
            Json::Object(self.members(&|name| format!("{place}.{name}")))
        } else {
            let mut items = Vec::new();
            loop {
                items.push(self.value(place));
                if !self.has(", ") {
                    break Json::Array(items);
                }
            }
        };
        assert!(self.has(")"), "{}", self.0);
        held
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
    let hash = board.files["data/1.glb"].blob;
    assert_eq!(
        lines,
        [
            r#"add n (note): text: "n""#.to_owned(),
            r#"change a (note): text: "Two\nlines · and {braces}""#.to_owned(),
            r#"move a (note): at: (after: "b")"#.to_owned(),
            r#"remove b (note "The \"b\"")"#.to_owned(),
            format!(
                "bring in your file \"data/1.glb\" at revision 4 as m: a 3D model (GLB) of 1000 bytes, \
                 {hash}, 2 parts called (\"lid\"), movements called (\"walk\")"
            ),
        ]
    );
}

/// What is one of a few values in one place is somebody's own text under the same
/// name in another, and has its quotes there.
#[test]
fn a_persons_own_text_keeps_its_quotes_whatever_it_says() {
    let board = Board::default();
    let chart = |unit: &str| {
        json!({ "add": { "node": "c", "is": { "chart": { "drawn_as": "bar", "unit": unit,
            "along": ["x", "straight"], "series": [{ "key": "s", "values": [1, 2] }] } } } })
    };
    let slider = json!({ "add": { "node": "s", "is": { "slider": { "label": "Wide", "unit": "mm", "least": 0, "most": 9, "value": 1 } } } });
    let of = |op: &Json| lines(&board, &json!([op])).remove(0);
    for unit in ["mm", "none", "a day"] {
        let said = of(&chart(unit));
        assert!(said.contains(&format!("unit: \"{unit}\"")), "{said}");
        assert!(said.contains("drawn as: bar"), "{said}");
        assert!(said.contains(r#"along: ("x", "straight")"#), "{said}");
    }
    let said = of(&slider);
    assert!(
        said.contains("unit: mm") && said.contains(r#"label: "Wide""#),
        "{said}"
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
            "also clear align to of b",
            "also remove k (connector)"
        ]
    );
    board.hand(json!([{ "remove": "a" }])).applied();
    // What an undo brings back is shown whole.
    board.kept.get_mut(&2).unwrap().0 = By::aqua(person(1));
    let shown = lines(&board, &json!([{ "undo": 2 }]));
    assert_eq!(shown[0], "undo what was done at revision 2");
    assert_eq!(shown[1], "bring back a (note): text: \"a\"");
    assert_eq!(
        shown[2],
        "also change b: align to: (node: \"a\", side: below)"
    );
    assert!(
        shown[3].starts_with("bring back k (connector): from: (node: \"a\""),
        "{}",
        shown[3]
    );
}

/// Each step is told of what stands under its name once those before it are done:
/// another may have that name by then, or the same be called something else.
#[test]
fn each_step_is_told_of_what_stands_there_by_then() {
    let mut board = Board::default();
    let called = |node: &str, name: &str| json!({ "set": { "node": node, "name": name } });
    board
        .hand(json!([note("a"), called("a", "Old"), note("g")]))
        .applied();
    let table = json!({ "add": { "node": "a", "name": "Prices", "is": { "table": { "columns": [{ "key": "c" }] } } } });
    let rows = json!({ "set": { "node": "a", "to": { "table": { "rows": [{ "key": "p" }] } } } });
    let to_front = |node: &str| json!({ "place": { "node": node, "at": { "after": "g" } } });
    let plain = json!({ "set": { "node": "a", "without": ["name"] } });
    let ops = json!([
        called("a", "New"), to_front("a"), { "remove": "a" }, table, rows, to_front("a"), plain, { "remove": "a" },
    ]);
    assert_eq!(
        lines(&board, &ops),
        [
            r#"change a (note "Old"): name: "New""#,
            r#"move a (note "New"): at: (after: "g")"#,
            r#"remove a (note "New")"#,
            r#"add a (table): columns: ((key: "c")), name: "Prices""#,
            r#"change a (table "Prices"): rows: ((key: "p"))"#,
            r#"move a (table "Prices"): at: (after: "g")"#,
            r#"change a (table "Prices"): without: (name)"#,
            "remove a (table)",
        ]
    );
}

/// What falls with something else is told as gone, also where the batch gives its
/// name to another, and whatever becomes of that one.
#[test]
fn what_falls_is_told_though_another_has_its_name() {
    let mut board = Board::default();
    board.has_model("data/1.glb", &[(0, Some("lid"))]);
    board
        .hand(json!([
            { "bring": { "asset": "one", "file": "data/1.glb", "seen": 1 } }, scene("s"),
            inside("s", json!({ "add": { "node": "b", "is": { "model": { "asset": "one", "params": [{ "key": "p", "value": 1 }] } } } })),
            { "add": { "node": "n4", "name": "Width", "is": { "slider": { "label": "s", "moves": { "node": "b", "param": "p" } } } } },
        ]))
        .applied();
    let falls = json!({ "set": { "node": "b", "without": ["params.p"] } });
    let table = json!({ "add": { "node": "n4", "is": { "table": { "columns": [{ "key": "c" }], "rows": [{ "key": "z" }] } } } });
    let rows = json!({ "set": { "node": "n4", "to": { "table": { "rows": [{ "key": "p" }] } } } });
    let told = [
        r#"change b (model): without: (params "p")"#,
        r#"add n4 (table): columns: ((key: "c")), rows: ((key: "z"))"#,
        r#"change n4 (table): rows: ((key: "p"))"#,
        r#"also remove n4 (slider "Width")"#,
    ];
    let ops = json!([falls, table, rows]);
    assert_eq!(lines(&board, &ops), told);
    let gone = lines(&board, &json!([falls, table, { "remove": "n4" }]));
    assert_eq!(gone, [told[0], told[1], "remove n4 (table)", told[3]]);

    // And its undo: the one goes, and the other is shown whole as it comes back.
    board.does(By::aqua(person(1)), 1, ops).applied();
    let undone = lines(&board, &json!([{ "undo": 2 }]));
    assert!(
        undone.contains(&"also remove n4 (table)".to_owned()),
        "{undone:?}"
    );
    let back = r#"bring back n4 (slider "Width"): label: "s", "#;
    assert!(undone.iter().any(|it| it.starts_with(back)), "{undone:?}");
}

#[test]
fn a_card_holds_each_line_whole_and_nothing_nobody_would_see() {
    let short = vec!["remove".to_owned(); 40];
    let facts = disclose::facts(&short);
    assert_eq!(facts.len(), 1);
    assert_eq!(facts[0].value.matches("remove").count(), 40);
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
