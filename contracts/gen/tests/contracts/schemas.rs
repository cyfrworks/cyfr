// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a turn's brain is told that an operation takes, held to every call
//! of the operation's own examples: what is accepted is what it was told, and
//! what is refused is not.

use contracts_gen::emit::schema::arguments;
use contracts_gen::stub_home::spelled;
use serde_json::Value;

use crate::suite::Suite;

/// What a call breaks that no schema says: how large a document is.
const UNSAID: &str = "a member given its most";

/// Every member of `schema` and of what it holds, by its name.
fn members(schema: &Value, found: &mut Vec<String>) {
    match schema {
        Value::Object(members) => {
            for (name, value) in members {
                found.push(name.clone());
                self::members(value, found);
            }
        }
        Value::Array(items) => items.iter().for_each(|item| members(item, found)),
        _ => {}
    }
}

#[test]
fn a_turn_s_brain_is_told_what_each_operation_takes_and_nothing_else() {
    let (mut of_turns, mut unsaid) = (0, 0);
    for suite in Suite::both() {
        for (family, op, examples) in suite.operations() {
            if !op.planes.iter().any(|plane| plane == "turn") {
                continue;
            }
            of_turns += 1;
            let name = &op.name;
            let schema = arguments(family, op);
            // It is whole by itself, and says nothing that is the catalog's
            // own way of saying things.
            let mut said = Vec::new();
            members(&schema, &mut said);
            let own = |it: &&String| it.starts_with('$') || it.starts_with("x-");
            assert_eq!(said.iter().find(own), None, "{name}");
            assert_eq!(schema["type"], "object", "{name}");
            for (argument, label) in &op.words.labels {
                let argument = &schema["properties"][argument];
                let said = match argument["maxProperties"] == 1 {
                    true => format!("{label}: exactly one of these"),
                    false => label.clone(),
                };
                assert_eq!(argument["description"], *said, "{name}: {label}");
            }

            let takes = jsonschema::draft202012::new(&schema);
            let takes = takes.unwrap_or_else(|why| panic!("{name}: {why}"));
            let by_hand: Vec<&str> = op.cases.iter().map(|case| &*case.why).collect();
            for call in examples["calls"].as_array().unwrap() {
                let why = call["why"].as_str().unwrap();
                let is_taken = takes.is_valid(&spelled(&call["args"]));
                if call["expect"] == "accepted" {
                    assert!(is_taken, "{name} is told to refuse: {why}");
                } else if is_taken {
                    // What is written by hand is for what no schema says.
                    let excused = why.ends_with(UNSAID) || by_hand.contains(&why);
                    assert!(excused, "{name} is told to take: {call}");
                    unsaid += 1;
                }
            }
        }
    }
    assert!(of_turns > 40, "{of_turns}");
    // Few are, so that the rest is what the schemas say.
    assert!((1..20).contains(&unsaid), "{unsaid}");
}

/// Each object in `schema`, which is `depth` levels down at the place `at`, whose
/// members no program shows that shows `levels` of them.
fn unshown(schema: &Value, at: &str, depth: usize, levels: usize, found: &mut Vec<String>) {
    let cases = ["anyOf", "oneOf", "allOf"].into_iter();
    let cases = cases.filter_map(|union| schema[union].as_array()).flatten();
    for below in cases.chain(schema.get("items")) {
        unshown(below, at, depth + 1, levels, found);
    }
    let Some(members) = schema["properties"].as_object() else {
        return;
    };
    if depth > levels {
        found.push(at.to_owned());
    }
    for (name, member) in members {
        unshown(member, &format!("{at}.{name}"), depth + 1, levels, found);
    }
}

/// OpenCode shows its model what a tool takes as far as eight levels down, and
/// `unknown` below that: the model guesses at the names then, and the program
/// drops what it guessed wrong without a word. Each member of each argument is
/// called by its name within those, but for what is named here.
#[test]
fn a_program_that_shows_eight_levels_shows_each_member_by_its_name() {
    const OPEN_CODES: usize = 8;
    let mut found = Vec::new();
    for suite in Suite::both() {
        for (family, op, _) in suite.operations() {
            if op.planes.iter().any(|plane| plane == "turn") {
                unshown(&arguments(family, op), &op.name, 0, OPEN_CODES, &mut found);
            }
        }
    }
    found.sort_unstable();
    found.dedup();
    let points = [
        // Where on a model a row's thing is: of a point nobody has to guess.
        "canvas.apply.ops.add.is.table.rows.about.point",
        "canvas.apply.ops.set.to.table.rows.about.point",
    ];
    assert_eq!(found, points);
}
