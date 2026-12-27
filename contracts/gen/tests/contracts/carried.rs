// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `contracts/vectors/carried.json`: the vectors that are read where they
//! are, each there, each one that can be read, and each read by exactly the
//! parts of the workspace the list names.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use serde::Deserialize;
use serde_json::Value;
use serde_json::value::RawValue;

use crate::support::{files, read, root, text};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Carried {
    comment: String,
    folder: String,
    groups: Vec<Group>,
    redrawn: BTreeSet<String>,
    beside: Vec<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Group {
    pins: String,
    /// The parts that may begin to read a file of the group.
    awaited_by: BTreeSet<String>,
    /// Each file, with the parts that read it.
    files: BTreeMap<String, BTreeSet<String>>,
}

const MANIFEST: &str = "contracts/vectors/carried.json";

fn carried() -> Carried {
    serde_json::from_value(read(MANIFEST)).unwrap_or_else(|why| panic!("{MANIFEST}: {why}"))
}

/// The files of the list that the folder lacks, and those of the folder that
/// the list does.
fn apart(carried: &Carried, found: &[String]) -> Vec<String> {
    let groups = carried.groups.iter();
    let files = groups.flat_map(|group| group.files.keys().map(|name| format!("{name}.json")));
    let mut listed: Vec<String> = files.chain(carried.beside.iter().cloned()).collect();
    listed.sort_unstable();
    let mut apart: Vec<String> = listed
        .windows(2)
        .filter(|two| two[0] == two[1])
        .map(|two| format!("{} is listed twice", two[0]))
        .collect();
    let gone = listed.iter().filter(|name| !found.contains(name));
    apart.extend(gone.map(|name| format!("{name} is listed and not there")));
    let new = found.iter().filter(|name| !listed.contains(name));
    apart.extend(new.map(|name| format!("{name} is there and not listed")));
    apart
}

#[test]
fn every_carried_vector_is_where_it_was() {
    let carried = carried();
    assert!(!carried.comment.is_empty());
    assert!(carried.groups.iter().all(|group| !group.pins.is_empty()));
    let found = files(&carried.folder);
    assert_eq!(apart(&carried, &found), [] as [String; 0]);
    let vectors: Vec<&String> = carried
        .groups
        .iter()
        .flat_map(|it| it.files.keys())
        .collect();
    assert_eq!(vectors.len(), 52);
    for name in &vectors {
        // Each section as its text: one of them holds what no number is.
        let vector = text(&format!("{}/{name}.json", carried.folder));
        let sections: BTreeMap<String, Box<RawValue>> =
            serde_json::from_str(&vector).unwrap_or_else(|why| panic!("{name}: {why}"));
        assert!(!sections.is_empty(), "{name} holds no section");
    }
    for name in &carried.redrawn {
        assert!(vectors.contains(&name), "{name} is redrawn and not listed");
    }
}

#[test]
fn apart_reports_duplicate_missing_and_unlisted_files() {
    let carried = Carried {
        comment: String::new(),
        folder: String::new(),
        groups: vec![Group {
            pins: String::new(),
            awaited_by: BTreeSet::new(),
            files: BTreeMap::from([
                ("alpha".to_owned(), BTreeSet::new()),
                ("beta".to_owned(), BTreeSet::new()),
            ]),
        }],
        redrawn: BTreeSet::new(),
        beside: vec!["alpha.json".to_owned()],
    };
    let found = ["alpha.json".to_owned(), "another.json".to_owned()];
    assert_eq!(
        apart(&carried, &found),
        [
            "alpha.json is listed twice",
            "beta.json is listed and not there",
            "another.json is there and not listed",
        ]
    );
}

/// The parts of the workspace, and where one part ends and another begins.
fn part_of(path: &str) -> Option<&str> {
    let parts = [
        ("crates/bridges/", 3),
        ("crates/", 2),
        ("contracts/gen/", 2),
        ("web/prism/", 3),
        ("scripts/v2/", 2),
    ];
    let (_, words) = parts.iter().find(|(folder, _)| path.starts_with(folder))?;
    let end = path.match_indices('/').nth(words - 1)?.0;
    Some(&path[..end])
}

/// The carried vectors that `source` reads: through Prima's test support, or
/// at their own path.
fn reads(source: &str) -> BTreeSet<&str> {
    let is_name = |letter: char| letter.is_ascii_alphanumeric() || matches!(letter, '_' | '-');
    let quoted = source.split("vectors(\"").collect::<Vec<_>>();
    let quoted = quoted.windows(2).filter_map(|two| {
        // `own_vectors` reads this workspace's own.
        (!two[0].ends_with("own_")).then_some(two[1])
    });
    let at_path = source.split("fixtures/").skip(1);
    let at_path = at_path.filter(|rest| {
        let after = rest.trim_start_matches(is_name);
        after.starts_with(".json")
    });
    quoted
        .chain(at_path)
        .map(|rest| {
            rest.split(|letter| !is_name(letter))
                .next()
                .unwrap_or_default()
        })
        .collect()
}

/// Every file a person wrote under `folder`, from the root.
fn sources(folder: &Path, into: &mut Vec<String>) {
    let Ok(entries) = std::fs::read_dir(root().join(folder)) else {
        return;
    };
    for entry in entries {
        let entry = entry.unwrap();
        let path = folder.join(entry.file_name());
        let name = entry.file_name().to_string_lossy().into_owned();
        if entry.file_type().unwrap().is_dir() {
            if !["node_modules", "dist", "target"].contains(&&*name) {
                sources(&path, into);
            }
        } else if [".rs", ".ts", ".mjs", ".js", ".go", ".sh", ".py"]
            .iter()
            .any(|suffix| name.ends_with(suffix))
        {
            into.push(path.to_string_lossy().into_owned());
        }
    }
}

/// The carried vectors each part of the workspace reads, as its sources say.
fn readers() -> BTreeMap<String, BTreeSet<String>> {
    let mut paths = Vec::new();
    for folder in ["crates", "contracts/gen", "web/prism", "scripts/v2"] {
        sources(Path::new(folder), &mut paths);
    }
    let mut readers = BTreeMap::<String, BTreeSet<String>>::new();
    for path in &paths {
        // What a change to a vector affects is told there by made-up names.
        let is_table = path.starts_with("crates/workspace-check/");
        let Some(part) = part_of(path).filter(|_| !is_table) else {
            continue;
        };
        for name in reads(&text(path)) {
            let held = readers.entry(name.to_owned()).or_default();
            held.insert(part.to_owned());
        }
    }
    readers
}

/// Where the list and the sources say different things of who reads what:
/// a part that reads a file and is not named, one that is named and does
/// not, and one that is awaited and is no part of the workspace.
fn astray(carried: &Carried, readers: &BTreeMap<String, BTreeSet<String>>) -> Vec<String> {
    let mut astray = Vec::new();
    let nobody = BTreeSet::new();
    for group in &carried.groups {
        for part in &group.awaited_by {
            if !root().join(part).is_dir() {
                astray.push(format!(
                    "{part} is awaited, and is no part of the workspace"
                ));
            }
        }
        for (name, listed) in &group.files {
            let found = readers.get(name).unwrap_or(&nobody);
            for part in listed.difference(found) {
                astray.push(format!(
                    "{part} is listed beside {name}, and does not read it"
                ));
            }
            for part in found.difference(listed) {
                if !group.awaited_by.contains(part) {
                    astray.push(format!("{part} reads {name}: name it there in {MANIFEST}"));
                }
            }
        }
    }
    let is_listed = |name: &String| carried.groups.iter().any(|it| it.files.contains_key(name));
    for (name, parts) in readers.iter().filter(|(name, _)| !is_listed(name)) {
        astray.push(format!("{parts:?} read {name}, which is no carried vector"));
    }
    astray
}

#[test]
fn every_carried_vector_is_read_by_exactly_who_is_listed() {
    let readers = readers();
    assert_eq!(astray(&carried(), &readers), [] as [String; 0]);
    let group = |carried: &mut Carried, name: &str| -> usize {
        let mut groups = carried.groups.iter();
        groups.position(|it| it.files.contains_key(name)).unwrap()
    };
    let of = |part: &str| BTreeSet::from([part.to_owned()]);

    // Whoever is listed and does not read it, one that is nobody among them.
    for part in ["crates/teller", "crates/nobody"] {
        let mut more = carried();
        let at = group(&mut more, "authority_wire");
        let listed = more.groups[at].files.get_mut("authority_wire").unwrap();
        listed.insert(part.to_owned());
        let said = format!("{part} is listed beside authority_wire, and does not read it");
        assert_eq!(astray(&more, &readers), [said]);
    }
    // One that is awaited has to be somebody.
    let mut awaited = carried();
    awaited.groups[0]
        .awaited_by
        .insert("crates/nobody".to_owned());
    let said = "crates/nobody is awaited, and is no part of the workspace";
    assert_eq!(astray(&awaited, &readers), [said]);

    // The last reader of a file goes, and its place in the list does not.
    let mut fewer = readers.clone();
    fewer
        .get_mut("authority_wire")
        .unwrap()
        .remove("crates/compendium");
    let said = "crates/compendium is listed beside authority_wire, and does not read it";
    assert_eq!(astray(&carried(), &fewer), [said]);

    // One begins that nobody waits for, one that somebody does, and one that
    // reads what is no vector.
    let mut more = readers.clone();
    assert!(!more.contains_key("link_code"), "nobody reads it yet");
    more.insert("link_code".to_owned(), of("crates/aqua"));
    let said = format!("crates/aqua reads link_code: name it there in {MANIFEST}");
    assert_eq!(astray(&carried(), &more), [said]);
    more.insert("link_code".to_owned(), of("crates/prima"));
    assert_eq!(astray(&carried(), &more), [] as [String; 0]);
    more.insert("linked".to_owned(), of("crates/prima"));
    assert_eq!(astray(&carried(), &more).len(), 1);

    // Spelled so that this file is not found to read them.
    let planted =
        "own_vectors(~mine~); vectors(~one~).cases(~a~); (~fixtures+two-b.json~); ~fixtures+x~"
            .replace('~', "\"")
            .replace('+', "/");
    assert_eq!(reads(&planted), BTreeSet::from(["one", "two-b"]));
}

/// Every vector of this workspace's own says what it pins, and holds what is
/// refused beside what is not.
#[test]
fn every_vector_of_its_own_says_what_it_pins() {
    let vectors = files("contracts/vectors");
    for name in &vectors {
        let vector: Value = read(&format!("contracts/vectors/{name}"));
        let comment = vector["comment"].as_str().unwrap_or_default();
        assert!(
            comment.contains("crates/") || comment.contains("contracts/"),
            "{name}"
        );
        let says_no = vector.to_string().contains("refused") || name == "carried.json";
        assert!(says_no, "{name}");
    }
    for own in ["carried.json", "sync_wire.json"] {
        assert!(vectors.iter().any(|name| name == own), "{own}");
    }
}
