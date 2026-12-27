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

use crate::emit;
use crate::load::{self, ADMISSION, AUTHORITY, CATALOG, yaml};

/// The fields of an operation and of a stream that decide who may call.
const FIELDS: [&str; 5] = ["owner", "planes", "caller", "scope", "kernel_only"];

/// What a stream alone has that decides: its lane is what it goes before, and
/// one of `system` waits for no credit of its reader's and outlives a restart
/// of its home.
const STREAM_FIELDS: [&str; 1] = ["lane"];

/// Those an operation alone has: what it does, what it takes and what is
/// kept of it. Each is with what a catalog that leaves it out means.
fn operation_fields() -> [(&'static str, Value); 9] {
    [
        ("door", json!("sync")),
        ("turn_approval", Value::Null),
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
/// name, and every table of authority. A door is its route, and what it
/// serves is all there is of it.
type Entries = BTreeMap<String, Value>;

/// What the name of an admission entry, of a door, of a table of authority
/// and of a whole file begins with.
const ENTRY: &str = "admission ";
const DOOR: &str = "door ";
const RULES: &str = "table ";
const FILE: &str = "file ";

/// Lists what the catalog in the tree changes since `revision`. A catalog that
/// `check` refuses is refused here too: a change that is not a catalog has no
/// authority to compare. The one at `revision` was held to the rules it had.
pub fn run(root: &Path, revision: &str) -> Result<String, String> {
    emit::all(&load::catalog(root)?)?;
    let now = entries(&worktree(root)?)?;
    let then = entries(&at_revision(root, revision)?)?;
    Ok(report(&then, &now))
}

/// The name of a catalog file, of the admission table or of the tables of
/// authority, and its text.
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
    files.push((AUTHORITY.to_owned(), String::new()));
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
            AUTHORITY,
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
        if name == AUTHORITY {
            // Every table of it decides, and so does whatever else of the
            // file a change touches.
            entries.insert(format!("{FILE}{name}"), json!(text));
            for (table, rules) in file.as_object().into_iter().flatten() {
                if !table.starts_with('$') {
                    entries.insert(format!("{RULES}{table}"), rules.clone());
                }
            }
            continue;
        }
        for kind in ["operations", "streams"] {
            for (name, value) in file[kind].as_object().into_iter().flatten() {
                let mut value = value.clone();
                value["owner"] = file["owner"].clone();
                // A type is part of whatever holds it.
                for schema in schemas(&mut value) {
                    inline(schema, &file["$defs"], &mut Vec::new())
                        .map_err(|why| format!("{name}: {why}"))?;
                }
                let kind = kind.trim_end_matches('s');
                entries.insert(format!("{kind} {name}"), value);
            }
        }
    }
    Ok(entries)
}

/// The most types that may be within one another. A catalog's nest a few deep,
/// and what a revision long past holds is read before anything has judged it.
const MAX_WITHIN: usize = 256;

/// The types that an operation or a stream declares. What else it holds is
/// words, and the arguments of its cases are a call's: whatever they say,
/// `$ref` among it, they say to its reader.
fn schemas(declared: &mut Value) -> Vec<&mut Value> {
    let members = declared.as_object_mut().into_iter().flatten();
    members
        .flat_map(|(name, value)| match name.as_str() {
            "args" | "subject" | "item" => vec![value],
            "answers" => members_of(value),
            _ => Vec::new(),
        })
        .collect()
}

fn members_of(value: &mut Value) -> Vec<&mut Value> {
    let members = value.as_object_mut().into_iter();
    members.flat_map(|members| members.values_mut()).collect()
}

/// Puts each type in the place of its reference, through however many
/// references it takes, in `kind` and in every type it holds. `within` is what
/// `kind` is inside of: the types it was reached by, each by its name, and an
/// empty one for each that holds the next in place. A reference that leads
/// nowhere or back to itself is an error, and so is one that is too deep: what
/// is not looked at is not unchanged.
fn inline(kind: &mut Value, defs: &Value, within: &mut Vec<String>) -> Result<(), String> {
    let depth = within.len();
    let enter = |within: &mut Vec<String>, name: String| {
        within.push(name);
        let deep = || format!("its types are more than {MAX_WITHIN} deep");
        (within.len() <= MAX_WITHIN).then_some(()).ok_or_else(deep)
    };
    while let Some(name) = kind.get("$ref").and_then(Value::as_str) {
        let name = name.trim_start_matches("#/$defs/").to_owned();
        if within.contains(&name) {
            return Err(format!("$defs' {name} holds itself"));
        }
        let named = defs.get(&name);
        *kind = named.ok_or_else(|| format!("$defs has no {name}"))?.clone();
        enter(within, name)?;
    }
    enter(within, String::new())?;
    for (name, value) in kind.as_object_mut().into_iter().flatten() {
        let held = match name.as_str() {
            "properties" => members_of(value),
            "items" => vec![value],
            "oneOf" => value.as_array_mut().into_iter().flatten().collect(),
            _ => Vec::new(),
        };
        for kind in held {
            inline(kind, defs, within)?;
        }
    }
    within.truncate(depth);
    Ok(())
}

fn report(then: &Entries, now: &Entries) -> String {
    let (mut authority, mut other) = (Vec::new(), Vec::new());
    let names: BTreeSet<&String> = then.keys().chain(now.keys()).collect();
    for name in names {
        match (then.get(name), now.get(name)) {
            (then, now) if name.starts_with(FILE) || name.starts_with(RULES) => {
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
    if name.starts_with("stream ") {
        fields.extend(STREAM_FIELDS.map(|field| (field.to_owned(), Value::Null)));
    }
    fields
}

fn field(entry: &Value, name: &str, default: &Value) -> Value {
    entry.get(name).unwrap_or(default).clone()
}

fn shown(value: &Value) -> String {
    match value {
        // `none` is a word of a field's own.
        Value::Null => "unset".to_owned(),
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
        "doors": [{ "route": "GET /sync", "serves": "sync" }],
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

    /// What a turn's person is asked decides as who may call does, and one
    /// that a turn may call and asks nothing for is told from one that no
    /// turn may.
    #[test]
    fn what_a_turn_asks_first_is_authority() {
        let by_a_turn = |approval: &str| {
            let said = format!("planes: [turn]\n    turn_approval: {approval}");
            THREAD.replace("caller: any", &format!("caller: any\n    {said}"))
        };
        let since = |then: &str, now: &str| since(&of(then, TABLE), &of(now, TABLE));
        assert_eq!(
            since(&by_a_turn("once_only"), &by_a_turn("scoped")),
            ["authority  changed  operation thread.stop  turn_approval: once_only -> scoped"]
        );
        let first = "authority  changed  operation thread.stop  planes: unset -> turn  \
                     turn_approval: unset -> none";
        assert_eq!(since(THREAD, &by_a_turn("none")), [first]);
        let added = report(&Entries::new(), &of(&by_a_turn("scoped"), TABLE));
        assert!(added.contains(" turn_approval=scoped "), "{added}");
    }

    /// A stream's lane decides, whichever it was and whichever it is, and
    /// how much of it is kept does not.
    #[test]
    fn the_lane_of_a_stream_is_authority() {
        let stream = |lane: &str, items: u32| {
            let said = format!(
                "streams:\n  thread.events:\n    summary: What is said.\n    lane: {lane}\n    \
                 replay_window: {{ items: {items} }}\n$defs:\n"
            );
            of(&THREAD.replace("$defs:\n", &said), TABLE)
        };
        for (from, to) in [
            ("bulk", "system"),
            ("system", "interactive"),
            ("interactive", "bulk"),
        ] {
            let line = format!("authority  changed  stream thread.events  lane: {from} -> {to}");
            assert_eq!(since(&stream(from, 1), &stream(to, 1)), [line]);
        }
        assert_eq!(
            since(&stream("bulk", 1), &stream("bulk", 2)),
            ["other      changed  stream thread.events  replay_window"]
        );
        let added = report(&of(THREAD, TABLE), &stream("system", 1));
        assert!(
            added.contains("stream thread.events  owner=aqua lane=system\n"),
            "{added}"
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
        assert_eq!(added[1], "authority  added    door GET /sync  serves=sync");
        assert_eq!(
            added[2],
            "authority  added    file contracts/admission.json"
        );
        assert!(added[3].contains("caller=any"), "{added:?}");
        let removed = since(&some, &none);
        assert_eq!(removed[1], "authority  removed  door GET /sync");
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
            since_table(&TABLE.replace(r#""sync" }"#, r#""call" }"#)),
            [
                "authority  changed  door GET /sync  serves: sync -> call",
                "authority  changed  file contracts/admission.json",
            ]
        );
        assert_eq!(
            since_table(&TABLE.replace("GET /sync", "GET /sync2")),
            [
                "authority  removed  door GET /sync",
                "authority  added    door GET /sync2  serves=sync",
                "authority  changed  file contracts/admission.json",
            ]
        );
    }

    /// The tables of authority decide whole, as the admission table does:
    /// a change of one is said of the table it is in, and of the file.
    #[test]
    fn a_table_of_authority_decides_whole() {
        let tables = load::tables(&load::root().unwrap()).unwrap();
        let tables = tables.as_str();
        let with = |tables: &str| {
            let file = |name: &str, text: &str| (name.to_owned(), text.to_owned());
            let files = [
                file("contracts/catalog/thread.yaml", THREAD),
                file(ADMISSION, TABLE),
                file(AUTHORITY, tables),
            ];
            entries(&files).unwrap()
        };
        let then = with(tables);
        assert_eq!(
            since(&then, &with(tables)),
            ["no operation, stream, admission entry or door changed"]
        );
        // A chat allowed to answer what discloses a secret.
        let secret = r#"{"card": "line_secret", "surface": "channel", "verdict": "deny", "when": null, "depleted": "always"}"#;
        assert_eq!(tables.matches(secret).count(), 1);
        let wider = tables.replace(secret, &secret.replace("deny", "allow_always"));
        assert_eq!(
            since(&then, &with(&wider)),
            [
                "authority  changed  file contracts/authority.json",
                "authority  changed  table settlements",
            ]
        );
        // A chat given one more operation.
        let ceiling = r#""operations": ["message.send", "system.settle", "thread.stop"]"#;
        assert_eq!(tables.matches(ceiling).count(), 1);
        let more = ceiling.replace(']', r#", "vault.put"]"#);
        let more = tables.replace(ceiling, &more);
        assert_eq!(
            since(&then, &with(&more)),
            [
                "authority  changed  file contracts/authority.json",
                "authority  changed  table ceilings",
            ]
        );
        // What says nothing of authority is a change of the file all the
        // same, and a file that comes or goes is said table for table.
        assert_eq!(
            since(&then, &with(&format!("{tables}\n"))),
            ["authority  changed  file contracts/authority.json"]
        );
        let none = of(THREAD, TABLE);
        let added = since(&none, &then);
        assert_eq!(
            added[0],
            "authority  added    file contracts/authority.json"
        );
        assert!(
            added.contains(&"authority  added    table fresh".to_owned()),
            "{added:?}"
        );
        assert_eq!(added.len(), 15);
        let removed = since(&then, &none);
        assert!(removed.contains(&"authority  removed  table settlements".to_owned()));
    }

    /// A bound is changed wherever it is written: behind one name, behind
    /// several, and however deep in what holds it.
    #[test]
    fn a_change_is_found_through_every_reference() {
        let nested = |kind: &str, deep: usize| {
            let (open, close) = ("{ type: array, items: ".repeat(deep), " }".repeat(deep));
            format!("{open}{kind}{close}")
        };
        let direct = "{ $ref: '#/$defs/Leaf' }";
        let by_another = "{ $ref: '#/$defs/Alias' }";
        for (why, held) in [
            ("one name", direct.to_owned()),
            ("three names", by_another.to_owned()),
            ("34 lists", nested(direct, 34)),
            ("34 lists and three names", nested(by_another, 34)),
        ] {
            let catalog = |max: u32| {
                let args = "{ type: object, properties: { thread: { $ref: '#/$defs/ThreadId' } } }";
                let args_now = format!("{{ type: object, properties: {{ thread: {held} }} }}");
                let types = format!(
                    "  Leaf: {{ type: string, maxLength: {max} }}\n  \
                     Alias: {{ $ref: '#/$defs/Other' }}\n  Other: {{ $ref: '#/$defs/Leaf' }}\n"
                );
                assert!(THREAD.contains(args));
                THREAD.replace(args, &args_now) + &types
            };
            assert_eq!(
                since(&of(&catalog(9), TABLE), &of(&catalog(10), TABLE)),
                ["other      changed  operation thread.stop  args"],
                "{why}"
            );
        }
    }

    /// What is not looked at is not said to be the same.
    #[test]
    fn a_type_that_cannot_be_followed_is_an_error() {
        let read = |catalog: &str| {
            let file = (format!("{CATALOG}/thread.yaml"), catalog.to_owned());
            entries(&[file]).map(drop).unwrap_err()
        };
        let own = "ThreadId: { type: string, maxLength: 40 }";
        let deep = |levels: usize| {
            let chain: Vec<String> = (0..levels)
                .map(|at| format!("  T{at}: {{ $ref: '#/$defs/T{}' }}\n", at + 1))
                .collect();
            THREAD.replace(own, "ThreadId: { $ref: '#/$defs/T0' }")
                + &chain.concat()
                + &format!("  T{levels}: {{ type: string, maxLength: 40 }}\n")
        };
        for (catalog, said) in [
            (
                THREAD.replace(own, "Another: { type: boolean }"),
                "thread.stop: $defs has no ThreadId",
            ),
            (
                THREAD.replace(own, "ThreadId: { $ref: '#/$defs/ThreadId' }"),
                "thread.stop: $defs' ThreadId holds itself",
            ),
            (
                THREAD.replace(
                    own,
                    "ThreadId: { type: array, items: { $ref: '#/$defs/ThreadId' } }",
                ),
                "thread.stop: $defs' ThreadId holds itself",
            ),
            (
                deep(MAX_WITHIN + 1),
                "thread.stop: its types are more than 256 deep",
            ),
        ] {
            assert_eq!(read(&catalog), said);
        }
        let whole = (format!("{CATALOG}/thread.yaml"), deep(MAX_WITHIN / 2));
        assert!(entries(&[whole]).is_ok());
    }

    /// A whole family, and one operation of it that takes a document.
    const RUN: &str = r##"
family: run
owner: opus
operations:
  run.start:
    summary: Run a reagent.
    effect: execute
    planes: [external]
    caller: person
    scope: athanor
    kernel_only: false
    replay: keyed
    args:
      type: object
      additionalProperties: false
      required: [kind, input]
      properties:
        kind: { type: string, enum: [one, two] }
        input: { x-document: { maxBytes: 512 } }
    answers:
      started:
        type: object
        additionalProperties: false
        required: [run]
        properties: { run: { $ref: "#/$defs/Run" } }
    words: { title: Run }
$defs:
  Run: { type: string, minLength: 1, maxLength: 41 }
"##;

    /// A repository of this test's own, removed when it ends, with `RUN`
    /// committed on `main`.
    struct Folder(std::path::PathBuf);

    impl Folder {
        fn new(name: &str) -> Self {
            let name = format!("contracts-gen-diff-{}-{name}", std::process::id());
            let this = Self(std::env::temp_dir().join(name));
            let here = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
            std::fs::create_dir_all(this.0.join(CATALOG)).unwrap();
            std::fs::create_dir_all(this.0.join(load::SCHEMA).parent().unwrap()).unwrap();
            for path in [load::SCHEMA, ADMISSION, AUTHORITY] {
                std::fs::copy(here.join(path), this.0.join(path)).unwrap();
            }
            this.holds(RUN);
            this.git(&["init", "--quiet", "--initial-branch=main"]);
            this.commits();
            this
        }

        /// Has the one family say `text`.
        fn holds(&self, text: &str) {
            std::fs::write(self.0.join(CATALOG).join("run.yaml"), text).unwrap();
        }

        /// What the family changes since `main`.
        fn since(&self) -> Result<Vec<String>, String> {
            run(&self.0, "main").map(|said| said.lines().map(str::to_owned).collect())
        }

        fn git(&self, args: &[&str]) {
            let own = ["-c", "user.name=test", "-c", "user.email=test@invalid"];
            super::git(&self.0, &[&own, args].concat()).unwrap();
        }

        fn commits(&self) {
            self.git(&["add", "--all"]);
            self.git(&["commit", "--quiet", "--no-verify", "--message=x"]);
        }
    }

    impl Drop for Folder {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// `RUN` with `from` as `to`.
    fn changed(from: &str, to: &str) -> String {
        assert_eq!(RUN.matches(from).count(), 1, "{from}");
        RUN.replace(from, to)
    }

    const NONE: &str = "no operation, stream, admission entry or door changed";

    /// A case's arguments are data. A member of theirs that is called as a
    /// reference is leads nowhere, and what a type refers to is still
    /// followed beside it.
    #[test]
    fn what_a_case_says_is_no_reference() {
        let folder = Folder::new("cases");
        let words = "    words: { title: Run }\n";
        let with = |input: &str| {
            let case = "- { why: a document that says anything, expect: accepted, args: ";
            let cases = format!("    cases:\n      {case}{{ kind: one, input: {input} }} }}\n");
            changed(words, &(cases + words))
        };
        for input in [
            r#"{ "$ref": "literal data" }"#,
            r##"{ "payload": { "$ref": "#/$defs/Run" } }"##,
            r#"{ "payload": [{ "$ref": "literal data" }], "properties": { "a": { "$ref": 1 } } }"#,
        ] {
            folder.holds(&with(input));
            let changed = ["other      changed  operation run.start  cases"];
            assert_eq!(folder.since().unwrap(), changed, "{input}");
        }
        // Committed, it is a part of what the next change is from.
        let committed = with(r#"{ "payload": { "$ref": "literal data" } }"#);
        folder.holds(&committed);
        folder.commits();
        assert_eq!(folder.since().unwrap(), [NONE]);
        folder.holds(&committed.replace("maxLength: 41", "maxLength: 42"));
        let changed = ["other      changed  operation run.start  answers"];
        assert_eq!(folder.since().unwrap(), changed);
    }

    /// What `check` refuses, `diff` does not pass over: whatever routes a
    /// change by what this says would route one nobody has judged.
    #[test]
    fn a_catalog_that_is_refused_has_no_difference() {
        let folder = Folder::new("refused");
        assert_eq!(folder.since().unwrap(), [NONE]);
        for (from, to, said) in [
            (
                "    caller: person\n",
                "",
                "\"caller\" is a required property",
            ),
            (
                "    replay: keyed\n",
                "    replay: keyed\n    recorded: false\n",
                "recorded: false is for a read alone",
            ),
            // What the schema and the rules pass, and Rust cannot say.
            (
                "enum: [one, two]",
                "enum: [to_1, to1]",
                "run.yaml does not make Rust",
            ),
        ] {
            folder.holds(&changed(from, to));
            let refused = folder.since().unwrap_err();
            assert!(refused.contains(said), "{refused}");
        }
    }
}
