// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A family of every shape a contract may have (`tests/golden/note.yaml`),
//! and what is written of it in each language. The catalog's own families
//! are held to their files by `contracts-gen check`; this holds the shapes
//! that none of them has yet.

use std::path::Path;

use contracts_gen::stub_home::{TOOLS, spelled};
use contracts_gen::{emit, load, model::Family, shape};
use serde_json::Value;

use crate::support::{read, text};

const GOLDEN: &str = "contracts/gen/tests/golden";

fn family() -> Family {
    let file = load::yaml("note.yaml", &text(&format!("{GOLDEN}/note.yaml"))).unwrap();
    let families = load::read(&read(load::SCHEMA), &[("note".to_owned(), file)]);
    families.unwrap_or_else(|why| panic!("{why}")).remove(0)
}

#[test]
fn every_shape_is_written_as_it_was() {
    let fragments = emit::all(&[family()]).unwrap();
    let mut held = 0;
    for (path, golden) in [
        ("crates/aqua/src/gen/note.rs", "types.rs"),
        ("crates/cyfrd/src/gen/roster/note.rs", "roster.rs"),
        ("web/prism/app/src/gen/note.ts", "app.ts"),
        ("web/prism/kernel/src/gen/allow/note.ts", "allow.ts"),
        ("apps/codex/internal/ops/v2/note_gen.go", "table.go"),
        (&format!("{TOOLS}/note.json"), "tools.json"),
    ] {
        let written = &fragments[path];
        let at = Path::new(env!("CARGO_TARGET_TMPDIR")).join(golden);
        std::fs::write(&at, written).unwrap();
        assert!(
            *written == text(&format!("{GOLDEN}/{golden}")),
            "{path} is not what {GOLDEN}/{golden} says it was. If it should be, copy {} there.",
            at.display()
        );
        held += 1;
    }
    // The seventh is examples, which the next test holds to their schemas.
    assert_eq!(fragments.len(), held + 1);
}

/// The examples are made by one reading of a type and judged here by another.
#[test]
fn every_shapes_examples_are_what_they_say() {
    let family = family();
    let fragments = emit::all(std::slice::from_ref(&family)).unwrap();
    let file: Value =
        serde_json::from_str(&fragments["contracts/generated/conformance/note.json"]).unwrap();
    let operations = family.operations.iter();
    let operations = operations.map(|op| {
        let cases = &file["operations"][&op.name]["calls"];
        (&op.name, &op.args, cases, &op.cases)
    });
    let streams = family.streams.iter().map(|stream| {
        let cases = &file["streams"][&stream.name]["subjects"];
        (&stream.name, &stream.subject, cases, &stream.cases)
    });
    let (mut accepted, mut refused, mut by_hand) = (0, 0, 0);
    for (name, args, cases, own) in operations.chain(streams) {
        for case in cases.as_array().unwrap() {
            if own.iter().any(|it| it.why == case["why"]) {
                // The schema passes it: that is why it is written by hand.
                assert!(shape::read(&family, args, &case["args"]).is_ok());
                by_hand += 1;
                continue;
            }
            let read = shape::read(&family, args, &spelled(&case["args"]));
            let expected = case["expect"] == "accepted";
            assert_eq!(read.is_ok(), expected, "{name}: {}: {read:?}", case["why"]);
            *(if expected {
                &mut accepted
            } else {
                &mut refused
            }) += 1;
        }
    }
    assert!(accepted > 20 && refused > 150, "{accepted} and {refused}");
    assert_eq!(by_hand, 1);
}

/// Two things that would be one name in Rust are refused, and said by name.
#[test]
fn two_things_of_one_name_are_refused() {
    let whole = text(&format!("{GOLDEN}/note.yaml"));
    for (change, into, said) in [
        (
            "enum: [plain, LIST, to_do]",
            "enum: [to_1, to1, plain]",
            "two words of NoteWriteArgsKind are both To1",
        ),
        (
            "\n  Note:\n",
            "\n  NoteCount:\n",
            "two types are both NoteCount",
        ),
    ] {
        assert!(whole.contains(change));
        let mut changed = whole.replacen(change, into, 1);
        if into.contains("NoteCount") {
            changed = changed.replace("#/$defs/Note\"", "#/$defs/NoteCount\"");
        }
        let file = load::yaml("note.yaml", &changed).unwrap();
        let families = load::read(&read(load::SCHEMA), &[("note".to_owned(), file)]).unwrap();
        let refused = emit::all(&families).unwrap_err();
        assert!(
            refused.starts_with("note.yaml does not make Rust"),
            "{refused}"
        );
        assert!(refused.contains(said), "{refused}");
    }
}
