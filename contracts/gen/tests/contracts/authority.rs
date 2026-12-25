// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The authority plane: `contracts/authority.json` held to the catalog as
//! its owners wrote it, and a home that answers by the catalog held to the
//! tables, for every operation as every kind of caller.
//!
//! The file is read here as JSON and the catalog as YAML, by none of the
//! generator's own rules: what `load` refuses is refused again by a
//! reading that shares no code with it.

use std::collections::{BTreeMap, BTreeSet};

use contracts_gen::load;
use contracts_gen::model::{Family, Type};
use contracts_gen::stub_home::{Caller, Made, spelled};
use serde_json::Value;

use crate::suite::Suite;
use crate::support::read;

fn tables() -> Value {
    read(load::AUTHORITY)
}

fn words(value: &Value) -> Vec<&str> {
    let items = value.as_array().into_iter().flatten();
    items.filter_map(Value::as_str).collect()
}

/// The row of `table` whose `member` is `word`.
fn row<'t>(tables: &'t Value, table: &str, member: &str, word: &str) -> &'t Value {
    let rows = tables[table].as_array().into_iter().flatten();
    let found = rows.into_iter().find(|row| row[member] == word);
    found.unwrap_or_else(|| panic!("{table} has no {word}"))
}

/// The kind of caller the tables know each of the stub home's as.
const CALLERS: [(Caller, &str); 5] = [
    (Caller::Nobody, "anonymous"),
    (Caller::Person, "session"),
    (Caller::Key, "key"),
    (Caller::Run, "run"),
    (Caller::Turn, "turn"),
];

/// Every operation of the catalog, called as every kind of caller, is let
/// in or refused as the tables say, with the class they say: by its plane,
/// by its class, and by whether its caller can sign for it.
#[test]
fn every_operation_admits_whom_the_tables_say() {
    let (suite, tables) = (Suite::catalog(), tables());
    let refusal = |step: &str| tables["refusals"][step].as_str().unwrap().to_owned();
    let mut asked = 0;
    for (_, op, examples) in suite.operations() {
        let args = spelled(&examples["calls"][0]["args"]).to_string();
        for (caller, kind) in CALLERS {
            let of = row(&tables, "callers", "kind", kind);
            let on_plane = op.planes.iter().any(|plane| of["plane"] == **plane);
            let admitted = words(&of["classes"]).contains(&op.caller.as_str());
            // Only a person who is there signs, and a session is one.
            let signs = of["surface"] == "kernel";
            let expected = match () {
                () if !on_plane => Some(refusal("known")),
                () if !admitted && kind == "anonymous" => Some(refusal("who_nobody")),
                () if !admitted => Some(refusal("who")),
                () if op.fresh.is_some() && !signs => Some(refusal("fresh_unsigned")),
                () if op.fresh.is_some() => Some(refusal("fresh")),
                () => None,
            };
            let made = Made {
                name: &op.name,
                args: &args,
                idem: None,
                confirmation: None,
            };
            let came = suite.home.call(caller, &made).err().map(|why| why.class);
            assert_eq!(came, expected, "{} as {kind}", op.name);
            asked += 1;
        }
    }
    assert_eq!(asked, suite.operations().len() * CALLERS.len());
}

/// What is signed for is signed for under its own row, and nothing else is
/// signed for: the catalog and the confirmation table name the same
/// operations, each under the same row.
#[test]
fn the_catalog_signs_for_what_the_table_names_and_nothing_else() {
    let (suite, tables) = (Suite::catalog(), tables());
    let mut signed: BTreeMap<&str, (&str, bool)> = BTreeMap::new();
    for row in tables["fresh"].as_array().unwrap() {
        for named in row["operations"].as_array().unwrap() {
            let kernels = named["kernel_only"].as_bool().unwrap();
            let held = (row["row"].as_str().unwrap(), kernels);
            let name = named["name"].as_str().unwrap();
            assert!(signed.insert(name, held).is_none(), "{name}");
        }
    }
    // Each row of the schema's own list, in its order.
    let schema = read(load::SCHEMA);
    let rows = words(&schema["$defs"]["Fresh"]["enum"]);
    let listed: Vec<&str> = tables["fresh"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["row"].as_str().unwrap())
        .collect();
    assert_eq!(listed, rows);

    let operations = suite.operations();
    let declared: BTreeMap<&str, _> = operations
        .iter()
        .map(|(_, op, _)| (op.name.as_str(), *op))
        .collect();
    for (name, op) in &declared {
        let row = signed.get(name).map(|(row, _)| *row);
        assert_eq!(op.fresh.as_deref(), row, "{name}");
    }
    // An operation the table names and no family has yet is one of these,
    // and of no other name: a row is of an operation that is, or is to be.
    let awaited: BTreeSet<&str> = signed
        .keys()
        .copied()
        .filter(|name| !declared.contains_key(name))
        .collect();
    let expected = [
        "athanor.erase",
        "door.promote",
        "program.create",
        "program.update",
        "system.broaden",
        "system.reenable",
        "toolserver.create",
        "toolserver.update",
        "webhook.create",
    ];
    assert_eq!(awaited, expected.into());
}

/// What the kernel alone sends or reads is declared so, wherever the
/// tables say it: by its name, by its row, or by the verb that lets
/// someone in.
#[test]
fn what_the_kernel_alone_sends_is_declared_so_in_the_catalog() {
    let (suite, tables) = (Suite::catalog(), tables());
    let kernels = &tables["kernel_only"];
    let named = words(&kernels["operations"]);
    let families = words(&kernels["admitting"]["families"]);
    let verbs = words(&kernels["admitting"]["verbs"]);
    let signed = tables["fresh"].as_array().unwrap().iter();
    let signed: Vec<&Value> = signed
        .flat_map(|row| row["operations"].as_array().unwrap())
        .collect();
    let mut held = BTreeSet::new();
    for (_, op, _) in suite.operations() {
        let (family, action) = op.name.split_once('.').unwrap();
        let verb = action.split('_').next().unwrap();
        let by_row = signed
            .iter()
            .any(|it| it["name"] == *op.name && it["kernel_only"] == true);
        let lets_in = families.contains(&family) && verbs.contains(&verb);
        if named.contains(&op.name.as_str()) || by_row || lets_in {
            assert!(op.kernel_only, "{}", op.name);
            held.insert(op.name.clone());
        }
        // What a frame may ask its person for is nothing of the kernel's.
        assert!(!(op.requestable && op.kernel_only), "{}", op.name);
    }
    for (stream, _) in suite.streams() {
        if words(&kernels["streams"]).contains(&stream.name.as_str()) {
            assert!(stream.kernel_only, "{}", stream.name);
            held.insert(stream.name.clone());
        }
    }
    // Everything the tables name outright is in the catalog today.
    for name in named.iter().chain(&words(&kernels["streams"])) {
        assert!(held.contains(*name), "{name} is in no family");
    }
}

/// A ceiling names what there is: every operation and stream a standing is
/// held to by name is one of the catalog, of an effect the ceiling has.
#[test]
fn a_ceiling_names_operations_the_catalog_has() {
    let (suite, tables) = (Suite::catalog(), tables());
    let operations = suite.operations();
    let streams = suite.streams();
    for ceiling in tables["ceilings"].as_array().unwrap() {
        let standing = ceiling["standing"].as_str().unwrap();
        let effects = words(&ceiling["effects"]);
        for name in words(&ceiling["operations"]) {
            let found = operations.iter().find(|(_, op, _)| op.name == name);
            let (_, op, _) = found.unwrap_or_else(|| panic!("{standing}: no {name}"));
            assert!(effects.contains(&op.effect.as_str()), "{standing}: {name}");
            // A standing calls what a key's class admits.
            assert!(
                matches!(op.caller.as_str(), "key" | "any"),
                "{standing}: {name}"
            );
        }
        for name in words(&ceiling["streams"]) {
            let found = streams.iter().find(|(stream, _)| stream.name == name);
            let (stream, _) = found.unwrap_or_else(|| panic!("{standing}: no {name}"));
            assert!(effects.contains(&"read"), "{standing}: {name}");
            assert!(
                matches!(stream.caller.as_str(), "key" | "any"),
                "{standing}: {name}"
            );
        }
    }
}

/// The cards a surface is told of are those the tables answer: the same
/// kinds, and the same verdicts, as `system.yaml` declares them.
#[test]
fn the_cards_stream_speaks_of_the_cards_the_tables_answer() {
    let (suite, tables) = (Suite::catalog(), tables());
    let system = &suite.written["system"]["$defs"];
    let kinds: BTreeSet<&str> = words(&system["Card"]["properties"]["kind"]["enum"])
        .into_iter()
        .collect();
    let cards = tables["cards"].as_array().unwrap().iter();
    let answered: BTreeSet<&str> = cards.map(|card| card["kind"].as_str().unwrap()).collect();
    assert_eq!(kinds, answered);
    let verdicts: BTreeSet<&str> = words(&system["Verdict"]["enum"]).into_iter().collect();
    assert_eq!(verdicts, words(&tables["verdicts"]).into_iter().collect());
    // Every verdict settles something, somewhere, and every card but the
    // one nobody may answer from afar is answered from every surface.
    let settlements = tables["settlements"].as_array().unwrap();
    for verdict in &verdicts {
        assert!(
            settlements.iter().any(|it| it["verdict"] == **verdict),
            "{verdict}"
        );
    }
    for card in tables["cards"].as_array().unwrap() {
        for surface in words(&tables["surfaces"]) {
            let answers = settlements
                .iter()
                .any(|it| it["card"] == card["card"] && it["surface"] == surface);
            let afar = card["card"] == "restore_checklist" && surface != "kernel";
            assert_eq!(answers, !afar, "{} from {surface}", card["card"]);
        }
    }
}

/// The most bytes a value of `kind` is written in, with every character of
/// a text at `wide` bytes: a text the home writes holds no control
/// character, and so none that is written longer than four.
fn most(family: &Family, kind: &Type, wide: u64) -> u64 {
    match family.resolved(kind) {
        Type::Object(object) => {
            let fields = object.fields.iter();
            let held =
                fields.map(|field| field.name.len() as u64 + 4 + most(family, &field.kind, wide));
            2 + held.sum::<u64>()
        }
        Type::Text { max, .. } => 2 + max * wide,
        Type::Enum(words) => 2 + words.iter().map(String::len).max().unwrap_or(0) as u64,
        Type::Integer { min, max } => min.to_string().len().max(max.to_string().len()) as u64,
        Type::Boolean => 5,
        Type::List { items, max, .. } => 2 + max * (1 + most(family, items, wide)),
        Type::Document { max_bytes } => *max_bytes,
        Type::OneOf(cases) => {
            let cases = cases.iter();
            let held = cases.map(|(name, kind)| name.len() as u64 + 5 + most(family, kind, wide));
            held.max().unwrap_or(0)
        }
        Type::Ref(_) => unreachable!("a reference is resolved"),
    }
}

/// A card reaches every surface whatever it shows: one that holds as much
/// as its schema lets it, in the widest characters there are, is carried
/// in one frame of `/sync`. A frame carries an item as the text of its
/// JSON, so each mark of that is counted twice.
#[test]
fn no_card_outgrows_a_frame_of_sync() {
    let suite = Suite::catalog();
    let frame = read("contracts/vectors/sync_wire.json")["limits"]["frame_bytes"]
        .as_u64()
        .unwrap();
    let families = suite.home.families();
    let system = families
        .iter()
        .find(|family| family.name == "system")
        .unwrap();
    let cards = system
        .streams
        .iter()
        .find(|stream| stream.name == "system.cards")
        .unwrap();
    let item = Type::Ref(cards.item.clone());
    let (narrow, wide) = (most(system, &item, 1), most(system, &item, 4));
    // What is around an item in its frame: its kind, its stream and its place.
    let around = 256;
    assert!(narrow < wide && wide + around < frame, "{wide} of {frame}");
}
