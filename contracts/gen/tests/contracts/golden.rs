// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A family of every shape a contract may have (`tests/golden/note.yaml`),
//! and what is written of it in each language. The catalog's own families
//! are held to their files by `contracts-gen check`; this holds the shapes
//! that none of them has yet.

use std::path::Path;

use contracts_gen::stub_home::spelled;
use contracts_gen::{authority::Authority, emit, load, model::Family, shape};
use serde_json::Value;

use crate::suite::{GOLDEN, golden_tables};
use crate::support::{read, text};

fn family() -> Family {
    let file = load::yaml("note.yaml", &text(&format!("{GOLDEN}/note.yaml"))).unwrap();
    let files = [("note".to_owned(), file)];
    let families = load::read(&read(load::SCHEMA), &golden_tables(), &files);
    families.unwrap_or_else(|why| panic!("{why}")).remove(0)
}

#[test]
fn every_shape_is_written_as_it_was() {
    let family = [family()];
    let fragments = emit::all(&family).unwrap();
    let digest = format!("sha256:{}", "0a".repeat(32));
    let native = emit::native::fragments(&family, &digest);
    let each = [
        ("crates/aqua/src/gen/note.rs", "types.rs"),
        ("crates/cyfrd/src/gen/roster/note.rs", "roster.rs"),
        ("web/prism/app/src/gen/note.ts", "app.ts"),
        ("web/prism/kernel/src/gen/allow/note.ts", "allow.ts"),
    ];
    let whole = [("apps/prism/host/src/gen/catalog.rs", "native.rs")];
    let written = each.iter().map(|it| (it, &fragments));
    for (&(path, golden), fragments) in written.chain(whole.iter().map(|it| (it, &native))) {
        let written = &fragments[path];
        let at = Path::new(env!("CARGO_TARGET_TMPDIR")).join(golden);
        std::fs::write(&at, written).unwrap();
        assert!(
            *written == text(&format!("{GOLDEN}/{golden}")),
            "{path} is not what {GOLDEN}/{golden} says it was. If it should be, copy {} there.",
            at.display()
        );
    }
    // The fifth is examples, which the next test holds to their schemas.
    assert_eq!(fragments.len(), each.len() + 1);
    assert_eq!(native.len(), whole.len());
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
            by_hand += usize::from(own.iter().any(|it| it.why == case["why"]));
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

/// What the generator says of `change` in the golden family's file.
fn written_with(
    changes: &[(&str, &str)],
) -> Result<std::collections::BTreeMap<String, String>, String> {
    let mut whole = text(&format!("{GOLDEN}/note.yaml"));
    for (change, into) in changes {
        assert!(whole.contains(change), "{change}");
        whole = whole.replace(change, into);
    }
    let file = load::yaml("note.yaml", &whole)?;
    let files = [("note".to_owned(), file)];
    let families = load::read(&read(load::SCHEMA), &golden_tables(), &files)?;
    emit::all(&families)
}

/// Two things that would be one name in a language are refused, and said by
/// name.
#[test]
fn two_things_of_one_name_are_refused() {
    for (changes, said) in [
        (
            &[
                ("enum: [plain, LIST, to_do]", "enum: [to_1, to1, plain]"),
                (
                    "          x-words: { plain: A plain one, LIST: A list, to_do: Something to do }\n",
                    "",
                ),
            ][..],
            "two words of NoteWriteArgsKind are both To1",
        ),
        (
            &[
                ("  Note:\n", "  NoteWriteArgsKind:\n"),
                ("#/$defs/Note\"", "#/$defs/NoteWriteArgsKind\""),
            ],
            "two types are both NoteWriteArgsKind",
        ),
        // In TypeScript alone: Rust has no type of a text's name.
        (
            &[
                ("  Word:", "  NoteWriteArgs:"),
                ("#/$defs/Word\"", "#/$defs/NoteWriteArgs\""),
            ],
            "NoteWriteArgs: the generated code has a type of this name",
        ),
        // `note.write` is keyed, and its repeat has a handler.
        (
            &[("  note.count:", "  note.write_repeat:")],
            "two handlers are both write_repeat",
        ),
        (
            &[("  note.typing:", "  note.write_repeat:")],
            "two handlers are both write_repeat",
        ),
    ] {
        let refused = written_with(changes).unwrap_err();
        assert!(refused.contains(said), "{said}: {refused}");
    }
    // One that is not asked for under a key has no other handler.
    let safe = [("  note.count:", "  note.erase_repeat:")];
    assert!(written_with(&safe).is_ok());
}

/// Whatever is named in what is written is declared there, or is a language's
/// or Prima's own.
#[test]
fn every_type_that_is_named_is_declared() {
    let fragments = written_with(&[]).unwrap();
    let rust = &fragments["crates/aqua/src/gen/note.rs"];
    let whole: String = rust.split_whitespace().collect();
    for (stream, item) in [
        ("NoteWords", "String"),
        ("NoteTags", "Vec<TagsItem>"),
        ("NoteChanges", "Change"),
        ("NoteTyping", "Typed"),
    ] {
        assert!(whole.contains(&format!("typeItem={item};")), "{stream}");
        let handler = format!("Event<{item}>");
        assert!(whole.contains(&handler), "{stream}: {handler}");
    }
    assert!(!whole.contains("Event<Word>") && !whole.contains("Event<Tags>"));
    assert_eq!(whole.matches("pubstructTagsItem{").count(), 1);

    // Prima's destination is itself in place, behind a reference and as an
    // answer, and no empty type of the family's.
    let own = "::prima::dest::Destination";
    for named in [
        format!("pubto:{own},"),
        format!("pubfrom:Option<{own}>,"),
        format!("Sent({own}),"),
    ] {
        assert!(whole.contains(&named), "{named}");
    }
    assert!(!whole.contains("structNoteWriteArgsFrom") && !whole.contains("structDestination"));

    // A comment ends where it was meant to, whatever it says.
    let app = &fragments["web/prism/app/src/gen/note.ts"];
    let said = "/** How many notes there are, /* counted *\\/ every *\\/5 minutes. */\n";
    assert!(app.contains(said), "{app}");
    for line in app.lines().filter(|line| line.starts_with("/**")) {
        assert_eq!(line.find("*/"), Some(line.len() - 2), "{line}");
    }
    let count = |name: &str| {
        let declared = [
            format!("export interface {name} "),
            format!("export type {name} "),
        ];
        declared
            .iter()
            .map(|it| app.matches(it.as_str()).count())
            .sum::<usize>()
    };
    for name in [
        "NoteWriteArgs",
        "NoteWriteAnswer",
        "NoteWordsSubject",
        "Destination",
        "Tags",
    ] {
        assert!(count(name) <= 1, "{name}");
    }
    assert_eq!(count("NoteWriteArgs"), 1);
}

/// What both of Prism's hosts are told of a kind of card: every answer some
/// card of it takes on the kernel's own surface, and none that it takes on
/// another alone.
#[test]
fn a_kind_of_card_takes_what_its_cards_take_on_the_kernels_surface() {
    let written = |stays: &dyn Fn(&Value) -> bool| {
        let mut tables = read(load::AUTHORITY);
        let settlements = tables["settlements"].as_array_mut().unwrap();
        settlements.retain(|it| {
            it["card"]
                .as_str()
                .is_some_and(|it| !it.starts_with("line"))
                || stays(it)
        });
        let fragments = emit::cards::fragments(&Authority::read(&tables).unwrap());
        let of = |path: &str, starts: &str| {
            let mut lines = fragments[path].lines().map(str::trim);
            lines.find(|it| it.starts_with(starts)).unwrap().to_owned()
        };
        [
            of("web/prism/kernel/src/gen/cards.ts", "line:"),
            of("apps/prism/host/src/gen/cards.rs", "Self::Line => &"),
        ]
    };
    let any = written(&|it| it["card"] == "line_secret" || it["verdict"] == "deny");
    assert_eq!(any[0], r#"line: ["allow_always", "allow_once", "deny"],"#);
    assert_eq!(
        any[1],
        "Self::Line => &[Verdict::AllowAlways, Verdict::AllowOnce, Verdict::Deny],"
    );
    let elsewhere = written(&|it| it["surface"] == "channel" || it["verdict"] == "deny");
    assert_eq!(elsewhere[0], r#"line: ["deny"],"#);
    assert_eq!(elsewhere[1], "Self::Line => &[Verdict::Deny],");
}
