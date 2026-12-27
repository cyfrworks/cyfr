// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home is held to: a catalog as its owners wrote it, the examples
//! generated of it, and the stub home that answers by it.

use std::collections::BTreeMap;

use contracts_gen::model::{Family, Operation, Stream};
use contracts_gen::stub_home::{EXAMPLES, StubHome};
use contracts_gen::{digest, emit, load};
use serde_json::{Value, json};

use crate::support::{As, files, read, text};

/// The golden family's folder.
pub const GOLDEN: &str = "contracts/gen/tests/golden";

/// The tables of authority with the golden family in them, which is no
/// home's: what of it is signed for, what of it a chat may call and read, and
/// what of it the kernel alone reads.
pub fn golden_tables() -> Value {
    let mut tables = read(load::AUTHORITY);
    let place = |table: &Value, member: &str, word: &str| -> usize {
        let mut rows = table.as_array().unwrap().iter();
        rows.position(|row| row[member] == word).unwrap()
    };
    let row = place(&tables["fresh"], "row", "credential_sharing");
    let signed = json!({ "name": "note.publish", "kernel_only": true });
    let operations = &mut tables["fresh"][row]["operations"];
    operations.as_array_mut().unwrap().push(signed);
    let chat = place(&tables["ceilings"], "standing", "channel");
    for (kind, names) in [
        (
            "operations",
            ["note.erase", "note.publish", "note.write"].as_slice(),
        ),
        ("streams", &["note.changes", "note.words"]),
    ] {
        let held = tables["ceilings"][chat][kind].as_array_mut().unwrap();
        held.extend(names.iter().map(|name| json!(name)));
    }
    let alone = tables["kernel_only"]["streams"].as_array_mut().unwrap();
    alone.push(json!("note.sound"));
    tables
}

pub struct Suite {
    pub name: &'static str,
    pub home: StubHome,
    /// Each family's file, as whoever owns it wrote it.
    pub written: BTreeMap<String, Value>,
    /// What is generated, each by its path.
    generated: BTreeMap<String, String>,
}

impl Suite {
    /// The catalog's own families, and the files committed of them.
    pub fn catalog() -> Self {
        let names = files(load::CATALOG);
        let written = names.iter().map(|name| {
            let yaml = text(&format!("{}/{name}", load::CATALOG));
            let family = name.strip_suffix(".yaml").unwrap();
            (family.to_owned(), load::yaml(name, &yaml).unwrap())
        });
        let paths = files(EXAMPLES).into_iter();
        let paths = paths.map(|name| format!("{EXAMPLES}/{name}"));
        let generated = paths.map(|path| (path.clone(), text(&path))).collect();
        let tables = read(load::AUTHORITY);
        Self::of("the catalog", written.collect(), &tables, |_| generated)
    }

    /// The family of every shape a contract may have: callers, planes and
    /// kinds of answer that no family of the catalog has yet.
    pub fn golden() -> Self {
        let yaml = load::yaml("note.yaml", &text(&format!("{GOLDEN}/note.yaml")));
        let written = BTreeMap::from([("note".to_owned(), yaml.unwrap())]);
        Self::of("the golden family", written, &golden_tables(), |families| {
            emit::all(families).unwrap_or_else(|why| panic!("{why}"))
        })
    }

    fn of(
        name: &'static str,
        written: BTreeMap<String, Value>,
        tables: &Value,
        generate: impl FnOnce(&[Family]) -> BTreeMap<String, String>,
    ) -> Self {
        let files: Vec<_> = written.clone().into_iter().collect();
        let families = load::read(&read(load::SCHEMA), tables, &files);
        let families = families.unwrap_or_else(|why| panic!("{name}: {why}"));
        let generated = generate(&families);
        let digest = digest::of(&read(load::SCHEMA), &files).unwrap();
        let home = StubHome::of(families, digest, |path| {
            let file = generated.get(path).cloned();
            file.ok_or_else(|| format!("{path} was not generated"))
        });
        Self {
            name,
            home: home.unwrap_or_else(|why| panic!("{name}: {why}")),
            written,
            generated,
        }
    }

    pub fn both() -> [Self; 2] {
        [Self::catalog(), Self::golden()]
    }

    /// The examples of a family.
    pub fn examples(&self, family: &str) -> Value {
        let text = self.generated.get(&format!("{EXAMPLES}/{family}.json"));
        let text = text.unwrap_or_else(|| panic!("{family} has no examples"));
        serde_json::from_str(text).unwrap()
    }

    /// Every operation, with its examples.
    pub fn operations(&self) -> Vec<(&Family, &Operation, Value)> {
        let families = self.home.families().iter();
        families
            .flat_map(|family| {
                let mut file = self.examples(&family.name);
                family.operations.iter().map(move |op| {
                    let examples = file["operations"][&op.name].take();
                    (family, op, examples)
                })
            })
            .collect()
    }

    /// Every stream, with its examples.
    pub fn streams(&self) -> Vec<(&Stream, Value)> {
        let families = self.home.families().iter();
        families
            .flat_map(|family| {
                let mut file = self.examples(&family.name);
                family.streams.iter().map(move |stream| {
                    let examples = file["streams"][&stream.name].take();
                    (stream, examples)
                })
            })
            .collect()
    }
}

pub fn is_on(planes: &[String], plane: &str) -> bool {
    planes.iter().any(|it| it == plane)
}

/// Whether a caller of `class` may be `who`.
pub fn admits(class: &str, who: As) -> bool {
    match who {
        As::Person => matches!(class, "person" | "any" | "anonymous"),
        As::Channel => matches!(class, "channel" | "any" | "anonymous"),
        As::Nobody => class == "anonymous",
    }
}

/// Whether a person's kernel may read `stream`.
pub fn is_open_to_a_kernel(stream: &Stream) -> bool {
    is_on(&stream.planes, "external") && admits(&stream.caller, As::Person)
}
