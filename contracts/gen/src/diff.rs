// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What `diff` says: which operations and streams changed since a revision,
//! what changes who may do what before everything else.
//!
//! Each line begins with `authority` or `other`, so a program that routes a
//! change reads the first word.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;
use std::process::Command;

use serde_json::{Value, json};

use crate::load::{ADMISSION, CATALOG, yaml};

/// The fields of an operation and of a stream that decide who may call.
const FIELDS: [&str; 5] = ["owner", "planes", "caller", "scope", "kernel_only"];

/// Those an operation alone has: what it does, what it takes and what is
/// kept of it. Each is with what a catalog that leaves it out means.
fn operation_fields() -> [(&'static str, Value); 7] {
    [
        ("requestable", json!(false)),
        ("fresh", Value::Null),
        ("reduces_authority", json!(false)),
        ("effect", Value::Null),
        ("replay", Value::Null),
        ("recorded", json!(true)),
        ("resource", Value::Null),
    ]
}

/// Every operation, stream, admission entry and door of one catalog, by
/// name. A door is its route, and what it serves is all there is of it.
type Entries = BTreeMap<String, Value>;

/// What the name of an admission entry, of a door and of a whole file begins
/// with.
const ENTRY: &str = "admission ";
const DOOR: &str = "door ";
const FILE: &str = "file ";

pub fn run(root: &Path, revision: &str) -> Result<String, String> {
    let now = entries(&worktree(root)?)?;
    let then = entries(&at_revision(root, revision)?)?;
    Ok(report(&then, &now))
}

/// A catalog file's or the admission table's name, and its text.
type Files = Vec<(String, String)>;

fn worktree(root: &Path) -> Result<Files, String> {
    let mut files = Files::new();
    let folder =
        std::fs::read_dir(root.join(CATALOG)).map_err(|why| format!("{CATALOG}: {why}"))?;
    for entry in folder {
        let name = entry
            .map_err(|why| format!("{CATALOG}: {why}"))?
            .file_name();
        files.push((
            format!("{CATALOG}/{}", name.to_string_lossy()),
            String::new(),
        ));
    }
    files.push((ADMISSION.to_owned(), String::new()));
    for (name, text) in &mut files {
        *text =
            std::fs::read_to_string(root.join(&*name)).map_err(|why| format!("{name}: {why}"))?;
    }
    Ok(files)
}

fn at_revision(root: &Path, revision: &str) -> Result<Files, String> {
    let commit = git(
        root,
        &[
            "rev-parse",
            "--verify",
            "--end-of-options",
            &format!("{revision}^{{commit}}"),
        ],
    )?;
    let commit = commit.trim();
    let listed = git(
        root,
        &[
            "ls-tree",
            "-r",
            "--name-only",
            "--full-tree",
            commit,
            CATALOG,
            ADMISSION,
        ],
    )?;
    listed
        .lines()
        .map(|name| {
            Ok((
                name.to_owned(),
                git(root, &["show", &format!("{commit}:{name}")])?,
            ))
        })
        .collect()
}

fn git(root: &Path, args: &[&str]) -> Result<String, String> {
    let ran = Command::new("git")
        .arg("-C")
        .arg(root)
        .args(args)
        .output()
        .map_err(|why| format!("git: {why}"))?;
    if !ran.status.success() {
        let why = String::from_utf8_lossy(&ran.stderr);
        return Err(format!("git {}: {}", args[0], why.trim()));
    }
    String::from_utf8(ran.stdout).map_err(|_| format!("git {}: not UTF-8", args[0]))
}

fn entries(files: &[(String, String)]) -> Result<Entries, String> {
    let mut entries = Entries::new();
    for (name, text) in files {
        let file = yaml(name, text)?;
        if name == ADMISSION {
            // Any change of this file is authority's, one that touches no
            // entry and no door among them.
            entries.insert(format!("{FILE}{name}"), json!(text));
            for (list, kind, key) in [("entries", ENTRY, "name"), ("doors", DOOR, "route")] {
                for entry in file[list].as_array().into_iter().flatten() {
                    let name = entry[key].as_str().unwrap_or_default();
                    entries.insert(format!("{kind}{name}"), entry.clone());
                }
            }
            continue;
        }
        for kind in ["operations", "streams"] {
            for (name, value) in file[kind].as_object().into_iter().flatten() {
                let mut value = value.clone();
                value["owner"] = file["owner"].clone();
                // A type is part of whatever holds it.
                inline(&mut value, &file["$defs"], 0);
                let kind = kind.trim_end_matches('s');
                entries.insert(format!("{kind} {name}"), value);
            }
        }
    }
    Ok(entries)
}

/// Puts each type in the place of its reference. A catalog whose types hold
/// themselves is refused before now, and one read from the past stops here.
fn inline(value: &mut Value, defs: &Value, depth: usize) {
    if depth > 32 {
        return;
    }
    if let Some(name) = value.get("$ref").and_then(Value::as_str) {
        *value = defs[name.trim_start_matches("#/$defs/")].clone();
    }
    match value {
        Value::Object(members) => members
            .values_mut()
            .for_each(|it| inline(it, defs, depth + 1)),
        Value::Array(items) => items.iter_mut().for_each(|it| inline(it, defs, depth + 1)),
        _ => {}
    }
}

fn report(then: &Entries, now: &Entries) -> String {
    let (mut authority, mut other) = (Vec::new(), Vec::new());
    let names: BTreeSet<&String> = then.keys().chain(now.keys()).collect();
    for name in names {
        match (then.get(name), now.get(name)) {
            (then, now) if name.starts_with(FILE) => {
                let how = match (then, now) {
                    (None, _) => "added    ",
                    (_, None) => "removed  ",
                    _ => "changed  ",
                };
                if then != now {
                    authority.push(format!("{how}{name}"));
                }
            }
            (None, Some(added)) => {
                authority.push(format!("added    {name}  {}", stated(name, added)))
            }
            (Some(_), None) => authority.push(format!("removed  {name}")),
            (Some(then), Some(now)) => {
                let (deciding, rest) = changes(name, then, now);
                if !deciding.is_empty() {
                    authority.push(format!("changed  {name}  {}", deciding.join("  ")));
                }
                if !rest.is_empty() {
                    other.push(format!("changed  {name}  {}", rest.join(", ")));
                }
            }
            (None, None) => {}
        }
    }
    if authority.is_empty() && other.is_empty() {
        return "no operation, stream, admission entry or door changed\n".to_owned();
    }
    let line = |kind: &str, said: &String| format!("{kind:<9}  {said}\n");
    let authority = authority.iter().map(|said| line("authority", said));
    authority
        .chain(other.iter().map(|said| line("other", said)))
        .collect()
}

/// The fields that decide, and what each is when it is left out. All of the
/// admission table decides: it is what lets a stranger's bytes in.
fn deciding(name: &str, entry: &Value) -> Vec<(String, Value)> {
    if name.starts_with(ENTRY) || name.starts_with(DOOR) {
        return entry
            .as_object()
            .into_iter()
            .flatten()
            .map(|(field, _)| (field.clone(), Value::Null))
            .collect();
    }
    let mut fields: Vec<_> = FIELDS.map(|field| (field.to_owned(), Value::Null)).to_vec();
    if name.starts_with("operation ") {
        fields.extend(operation_fields().map(|(field, default)| (field.to_owned(), default)));
    }
    fields
}

fn field(entry: &Value, name: &str, default: &Value) -> Value {
    entry.get(name).unwrap_or(default).clone()
}

fn shown(value: &Value) -> String {
    match value {
        Value::Null => "none".to_owned(),
        Value::Array(items) if items.is_empty() => "none".to_owned(),
        Value::String(text) => text.clone(),
        Value::Array(items) if items.iter().all(Value::is_string) => {
            items.iter().map(shown).collect::<Vec<_>>().join("+")
        }
        other => other.to_string(),
    }
}

fn stated(name: &str, entry: &Value) -> String {
    deciding(name, entry)
        .into_iter()
        .map(|(name, default)| (field(entry, &name, &default), name))
        .filter(|(value, name)| !value.is_null() && name != "name" && name != "route")
        .map(|(value, name)| format!("{name}={}", shown(&value)))
        .collect::<Vec<_>>()
        .join(" ")
}

/// The fields that decide which changed, with both values, and the names of
/// the others that did.
fn changes(name: &str, then: &Value, now: &Value) -> (Vec<String>, Vec<String>) {
    let mut fields = deciding(name, then);
    fields.extend(deciding(name, now));
    fields.sort_by(|(a, _), (b, _)| a.cmp(b));
    fields.dedup_by(|(a, _), (b, _)| a == b);
    let mut decided = Vec::new();
    for (name, default) in &fields {
        let (before, after) = (field(then, name, default), field(now, name, default));
        if before != after {
            decided.push(format!("{name}: {} -> {}", shown(&before), shown(&after)));
        }
    }
    let members = |entry: &Value| entry.as_object().cloned().unwrap_or_default();
    let (before, after) = (members(then), members(now));
    let rest: BTreeSet<&String> = before
        .keys()
        .chain(after.keys())
        .filter(|name| !fields.iter().any(|(field, _)| field == *name))
        .filter(|name| before.get(*name) != after.get(*name))
        .collect();
    (decided, rest.into_iter().cloned().collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    const THREAD: &str = "
family: thread
owner: aqua
operations:
  thread.stop:
    summary: Stop.
    caller: any
    kernel_only: false
    args: { type: object, properties: { thread: { $ref: '#/$defs/ThreadId' } } }
$defs:
  ThreadId: { type: string, maxLength: 40 }
";
    const TABLE: &str = r#"{
        "doors": [{ "route": "POST /mcp", "serves": "mcp" }],
        "entries": [{ "name": "SignIn", "origin": "browser" }]
    }"#;

    fn of(catalog: &str, table: &str) -> Entries {
        let file = |name: &str, text: &str| (name.to_owned(), text.to_owned());
        entries(&[
            file("contracts/catalog/thread.yaml", catalog),
            file(ADMISSION, table),
        ])
        .unwrap()
    }

    fn since(then: &Entries, now: &Entries) -> Vec<String> {
        report(then, now).lines().map(str::to_owned).collect()
    }

    #[test]
    fn what_decides_authority_is_said_first() {
        let then = of(THREAD, TABLE);
        let wider = THREAD
            .replace("summary: Stop.", "summary: Stop it.")
            .replace("caller: any", "caller: person")
            .replace("kernel_only: false", "kernel_only: true");
        assert_eq!(
            since(&then, &of(&wider, TABLE)),
            [
                "authority  changed  operation thread.stop  caller: any -> person  kernel_only: false -> true",
                "other      changed  operation thread.stop  summary",
            ]
        );
    }

    #[test]
    fn a_default_that_is_spelled_out_is_no_change() {
        let spelled = THREAD.replace(
            "caller: any",
            "caller: any\n    requestable: false\n    recorded: true",
        );
        assert_eq!(
            report(&of(THREAD, TABLE), &of(&spelled, TABLE)),
            "no operation, stream, admission entry or door changed\n"
        );
    }

    #[test]
    fn a_changed_type_changes_what_holds_it() {
        let longer = THREAD.replace("maxLength: 40", "maxLength: 41");
        assert_eq!(
            since(&of(THREAD, TABLE), &of(&longer, TABLE)),
            ["other      changed  operation thread.stop  args"]
        );
    }

    #[test]
    fn added_and_removed_are_authority() {
        let (none, some) = (Entries::new(), of(THREAD, TABLE));
        let added = since(&none, &some);
        assert_eq!(added.len(), 4);
        assert!(
            added
                .iter()
                .all(|line| line.starts_with("authority  added    ")),
            "{added:?}"
        );
        assert_eq!(added[1], "authority  added    door POST /mcp  serves=mcp");
        assert_eq!(
            added[2],
            "authority  added    file contracts/admission.json"
        );
        assert!(added[3].contains("caller=any"), "{added:?}");
        let removed = since(&some, &none);
        assert_eq!(removed[1], "authority  removed  door POST /mcp");
        assert_eq!(
            removed[2],
            "authority  removed  file contracts/admission.json"
        );
        assert_eq!(removed[3], "authority  removed  operation thread.stop");
    }

    #[test]
    fn an_admission_entry_decides_whole() {
        let machine = TABLE.replace("browser", "machine");
        assert_eq!(
            since(&of(THREAD, TABLE), &of(THREAD, &machine)),
            [
                "authority  changed  admission SignIn  origin: browser -> machine",
                "authority  changed  file contracts/admission.json",
            ]
        );
        // No entry and no door is another, and the file is.
        assert_eq!(
            since(&of(THREAD, TABLE), &of(THREAD, &format!("{TABLE}\n"))),
            ["authority  changed  file contracts/admission.json"]
        );
    }

    #[test]
    fn a_door_decides_whole() {
        let since_table = |table: &str| since(&of(THREAD, TABLE), &of(THREAD, table));
        assert_eq!(
            since_table(&TABLE.replace(r#""mcp" }"#, r#""sync" }"#)),
            [
                "authority  changed  door POST /mcp  serves: mcp -> sync",
                "authority  changed  file contracts/admission.json",
            ]
        );
        assert_eq!(
            since_table(&TABLE.replace("POST /mcp", "POST /mcp2")),
            [
                "authority  removed  door POST /mcp",
                "authority  added    door POST /mcp2  serves=mcp",
                "authority  changed  file contracts/admission.json",
            ]
        );
    }
}
