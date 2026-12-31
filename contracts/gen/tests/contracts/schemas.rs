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
                let described = &schema["properties"][argument]["description"];
                assert_eq!(described, label, "{name}: {argument}");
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
