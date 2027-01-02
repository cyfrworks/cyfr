// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Reading the contracts every implementation is held to, for tests.
//!
//! Every vector file is in `contracts/vectors`, where each reader in any
//! language reads it. Those that programs outside of this workspace are held
//! to as well are listed in its `wires.json`.

pub mod chat;

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::Deserialize as _;
use serde_json::Value;
use serde_json::value::RawValue;

/// The contracts written for this workspace, from its root.
pub const CONTRACTS: &str = "contracts";

fn at_root(folder: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .join(folder)
}

/// The most stack the deepest vector, 5,000 lists in one another, takes to
/// read.
const READER_STACK_BYTES: usize = 64 * 1024 * 1024;

#[expect(
    clippy::disallowed_methods,
    reason = "a test reads the vector files every implementation is held to: no release build has this"
)]
fn text_of(path: &Path) -> String {
    std::fs::read_to_string(path).unwrap_or_else(|why| panic!("{}: {why}", path.display()))
}

/// The document `text` spells. It is never dropped: dropping one takes as
/// much stack as reading it, on whichever thread did.
#[expect(
    clippy::disallowed_methods,
    reason = "a test reads the deepest vector on a thread with the stack for it, and waits for it: no release build has this"
)]
fn parse(text: &str) -> Result<&'static Value, serde_json::Error> {
    let read = || {
        let mut reader = serde_json::Deserializer::from_str(text);
        reader.disable_recursion_limit();
        let value = Value::deserialize(&mut reader)?;
        reader.end()?;
        Ok::<&'static Value, serde_json::Error>(Box::leak(Box::new(value)))
    };
    std::thread::scope(|scope| {
        std::thread::Builder::new()
            .stack_size(READER_STACK_BYTES)
            .spawn_scoped(scope, read)
            .expect("a test may start a thread")
            .join()
            .expect("reading a document ends")
    })
}

/// A JSON file of `contracts/`.
pub fn contracts_json(name: &str) -> &'static Value {
    let path = at_root(CONTRACTS).join(name);
    parse(&text_of(&path)).unwrap_or_else(|why| panic!("{}: {why}", path.display()))
}

/// `value`, of an example that the generator wrote, with each
/// `{"$repeat": [what, times]}` written out.
pub fn spelled(value: &Value) -> Value {
    let Some([what, times]) = value["$repeat"].as_array().map(Vec::as_slice) else {
        return match value {
            Value::Array(items) => items.iter().map(spelled).collect(),
            Value::Object(members) => {
                let member = |(name, value): (&String, &Value)| (name.clone(), spelled(value));
                members.iter().map(member).collect()
            }
            Value::Null | Value::Bool(_) | Value::Number(_) | Value::String(_) => value.clone(),
        };
    };
    let times = usize::try_from(times.as_u64().unwrap()).unwrap();
    match what {
        Value::String(text) => text.repeat(times).into(),
        Value::Array(items) => vec![spelled(&items[0]); times].into(),
        Value::Null | Value::Bool(_) | Value::Number(_) | Value::Object(_) => {
            panic!("{what} is not repeated")
        }
    }
}

/// One vector file, each section read when it is asked for.
pub struct Vectors {
    name: String,
    sections: BTreeMap<String, Box<RawValue>>,
}

/// The file `<name>.json` of a wire that `wires.json` lists.
pub fn vectors(name: &str) -> Vectors {
    vectors_of(name)
}

/// The file `<name>.json` of a wire this workspace alone speaks.
pub fn own_vectors(name: &str) -> Vectors {
    vectors_of(name)
}

fn vectors_of(name: &str) -> Vectors {
    let path = at_root(CONTRACTS)
        .join("vectors")
        .join(format!("{name}.json"));
    let sections = serde_json::from_str(&text_of(&path))
        .unwrap_or_else(|why| panic!("{}: {why}", path.display()));
    Vectors {
        name: name.to_owned(),
        sections,
    }
}

impl Vectors {
    fn raw(&self, section: &str) -> &str {
        self.sections
            .get(section)
            .unwrap_or_else(|| panic!("{}.json has no {section}", self.name))
            .get()
    }

    /// One section, which the file must have.
    pub fn section(&self, section: &str) -> &'static Value {
        parse(self.raw(section))
            .unwrap_or_else(|why| panic!("{}.json's {section}: {why}", self.name))
    }

    /// A section's cases, each member as the text it is written in: for
    /// one that holds what `Value` does not.
    pub fn raw_cases(&self, section: &str) -> Vec<BTreeMap<String, Box<RawValue>>> {
        serde_json::from_str(self.raw(section))
            .unwrap_or_else(|why| panic!("{}.json's {section}: {why}", self.name))
    }

    /// A section's cases, of which there must be one.
    pub fn cases(&self, section: &str) -> &'static [Value] {
        cases(self.section(section))
    }

    /// A section that is a list of texts.
    pub fn texts(&self, section: &str) -> Vec<&'static str> {
        self.cases(section).iter().map(text).collect()
    }

    /// Fails unless the file's sections are exactly those `read` and those
    /// `unread`: a section added to the file is noticed, and one nothing
    /// reads is said.
    pub fn assert_sections(&self, read: &[&str], unread: &[&str]) {
        let mut named: Vec<&str> = [read, unread].concat();
        let mut held: Vec<&str> = self
            .sections
            .keys()
            .map(String::as_str)
            .filter(|name| *name != "comment")
            .collect();
        named.sort_unstable();
        held.sort_unstable();
        assert_eq!(held, named, "{}.json's sections", self.name);
    }
}

/// A list of cases that is not empty.
pub fn cases(value: &Value) -> &[Value] {
    let cases = value.as_array().expect("a section is a list");
    assert!(!cases.is_empty(), "a section holds a case");
    cases
}

pub fn text(value: &Value) -> &str {
    value.as_str().expect("not a text")
}

pub fn integer(value: &Value) -> u64 {
    value
        .as_u64()
        .unwrap_or_else(|| panic!("not an integer: {value}"))
}

/// The bytes a case holds in base64 under `member`.
pub fn case_bytes(case: &Value, member: &str) -> Vec<u8> {
    let encoded = text(&case[member]);
    crate::b64::decode(encoded).unwrap_or_else(|| panic!("not base64: {encoded}"))
}

pub fn hex(bytes: &[u8]) -> String {
    crate::digest::encode_hex(bytes)
}

/// The bytes a case holds in hexadecimal.
pub fn unhex(value: &Value) -> Vec<u8> {
    let digits = text(value);
    assert!(digits.len().is_multiple_of(2), "{digits}");
    (0..digits.len())
        .step_by(2)
        .map(|at| u8::from_str_radix(&digits[at..at + 2], 16).expect("hexadecimal"))
        .collect()
}

/// `value` as it is stored.
pub fn stored<T: serde::Serialize>(value: &T) -> String {
    serde_json::to_string(value).expect("a value is written")
}

/// What `stored` wrote.
pub fn read_back<T: serde::de::DeserializeOwned>(text: &str) -> T {
    serde_json::from_str(text).unwrap_or_else(|why| panic!("{why}: {text}"))
}
