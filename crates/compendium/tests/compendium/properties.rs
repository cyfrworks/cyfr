// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What holds for any bytes a stranger sends: a reader answers what they are
//! or why it does not read them, and never panics.

use compendium::ops::source::Content;
use compendium::{Layout, Manifest, Shipped, StateKey};
use prima::EntryRef;
use proptest::collection::vec;
use proptest::prelude::*;
use proptest::sample::{Index, select};

use crate::seed::component;
use crate::support::{Home, entry};

/// A text of JSON-like pieces: more of it reads than of any bytes.
fn pieces() -> impl Strategy<Value = String> {
    const WORDS: [&str; 31] = [
        "{",
        "}",
        "[",
        "]",
        ",",
        ":",
        "\"",
        "1",
        "-1",
        "1.5",
        "null",
        "true",
        " ",
        "\\u0000",
        "\"name\"",
        "\"publisher\"",
        "\"version\"",
        "\"tincture\"",
        "\"canvas\"",
        "\"caps\"",
        "\"needs\"",
        "\"a\"",
        "\"local\"",
        "\"1.0.0\"",
        "\"entry\"",
        "\"index.html\"",
        "\"postures\"",
        "\"desk\"",
        "\"tinctures\"",
        "\"daily\"",
        "\"t:local.canvas\"",
    ];
    vec(select(&WORDS[..]), 0..40).prop_map(|words| words.concat())
}

/// A shipped manifest with a few of its bytes changed: past the first check,
/// and wrong somewhere below.
fn nearly(whole: &'static str) -> impl Strategy<Value = Vec<u8>> {
    vec((any::<Index>(), any::<u8>()), 0..4).prop_map(move |changes| {
        let mut bytes = whole.as_bytes().to_vec();
        for (at, byte) in changes {
            let at = at.index(bytes.len());
            bytes[at] = byte;
        }
        bytes
    })
}

const CANVAS: &str =
    include_str!("../../../../seed/entries/local/t/canvas/0.15.6/cyfr-manifest.json");
const OPENAI: &str =
    include_str!("../../../../seed/entries/local/r/openai/2.0.3/cyfr-manifest.json");
const LAYOUT: &str = r#"{"version":4,"daily":"t:local.canvas","workspace":"t:local.canvas",
    "playground":{"placement":"window","order":0,"geometry":{"x":0,"y":0,"w":1,"h":1},"minimised":false},
    "postures":{"desk":{"tinctures":[{"tincture":"t:local.a","placement":"tile","order":1,
    "side":"left","share":5000,"minimised":true}]}}}"#;

/// Reads `bytes` as the manifest of whatever they may be of. One that reads
/// is kept in a spelling that reads the same.
fn manifest(named: &str, bytes: &[u8]) {
    let named = entry(named);
    if let Ok(read) = Manifest::read(&named, bytes) {
        let again = Manifest::read(&named, read.canonical().as_bytes());
        assert_eq!(again.unwrap().digest(), read.digest());
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 256, failure_persistence: None, ..ProptestConfig::default() })]

    #[test]
    fn no_bytes_panic_the_reader_of_a_manifest(
        any in vec(any::<u8>(), 0..512),
        pieces in pieces(),
        canvas in nearly(CANVAS),
        openai in nearly(OPENAI),
    ) {
        manifest("t:local.a:1.0.0", &any);
        manifest("t:local.a:1.0.0", pieces.as_bytes());
        manifest("t:local.canvas:0.15.6", &canvas);
        manifest("r:local.openai:2.0.3", &openai);
    }

    #[test]
    fn no_text_panics_the_reader_of_a_reference(any in any::<String>(), at in any::<Index>()) {
        for text in [any.clone(), format!("r:local.{any}"), format!("t:a.b:{any}")] {
            if let Ok(read) = EntryRef::parse(&text) {
                assert_eq!(read.to_string(), text);
            }
        }
        // A reference with one of its characters gone.
        let mut whole = "r:stripe.com.payments:2.0.0-rc.1".to_owned();
        whole.remove(at.index(whole.len()));
        let _ = EntryRef::parse(&whole);
        let _ = StateKey::parse(&any);
    }

    #[test]
    fn no_bytes_panic_the_reader_of_a_layout(
        any in vec(any::<u8>(), 0..512),
        pieces in pieces(),
        nearly in nearly(LAYOUT),
    ) {
        for bytes in [any, pieces.into_bytes(), nearly] {
            if let Ok(read) = Layout::read(&bytes) {
                assert_eq!(Layout::read(read.canonical().as_bytes()), Ok(read));
            }
        }
    }
}

/// A shipped reagent, and where in it a few bytes are changed.
fn mutated() -> impl Strategy<Value = Vec<u8>> {
    let files =
        include_bytes!("../../../../seed/entries/local/r/github-actions/1.1.0/reagent.wasm");
    let small = component("a component");
    let of = prop_oneof![Just(small), Just(files.to_vec())];
    (
        of,
        vec((any::<Index>(), any::<u8>()), 1..6),
        any::<Index>(),
        any::<bool>(),
    )
        .prop_map(|(mut bytes, changes, end, cut)| {
            for (at, byte) in changes {
                let at = at.index(bytes.len());
                bytes[at] = byte;
            }
            if cut {
                bytes.truncate(end.index(bytes.len()));
            }
            bytes
        })
}

proptest! {
    // Each reads a whole component as long as its bytes still are one.
    #![proptest_config(ProptestConfig { cases: 24, failure_persistence: None, ..ProptestConfig::default() })]

    #[test]
    fn no_bytes_panic_the_reader_of_a_component(
        any in vec(any::<u8>(), 0..256),
        mutated in mutated(),
        wit in "[a-z0-9:;{}<>,@./ \n-]{0,200}",
    ) {
        let root = std::env::temp_dir().join(format!("cyfr-any-{}", std::process::id()));
        let folder = root.join("entries/local/r/any/1.0.0");
        std::fs::create_dir_all(folder.join("wit")).unwrap();
        let manifest = r#"{"name":"any","publisher":"local","version":"1.0.0"}"#;
        std::fs::write(folder.join("cyfr-manifest.json"), manifest).unwrap();
        std::fs::write(folder.join("wit/world.wit"), format!("package a:b;\n{wit}")).unwrap();
        let headed = [&b"\0asm\x0d\0\x01\0"[..], &any].concat();
        for bytes in [any, headed, mutated] {
            std::fs::write(folder.join("reagent.wasm"), bytes).unwrap();
            let _ = Shipped::read(&root, &entry("r:local.any:1.0.0"));
        }
        std::fs::remove_dir_all(&root).unwrap();
    }
}

/// A source's file is any path and any content its writer sends.
#[tokio::test]
async fn no_path_leaves_a_source() {
    let home = Home::new();
    for path in [
        "..",
        "a/../b",
        "/etc/passwd",
        "a\0b",
        "%2e%2e/a",
        "a//b",
        "\\a",
        "a/",
    ] {
        let content = Some(Content::Text(String::new()));
        let written = home.write_one("r:local.mine", 0, path, content).await;
        let refused = written.unwrap_err();
        assert_eq!(refused.reason.as_str(), "path_invalid", "{path:?}");
    }
}
