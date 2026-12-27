// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `seed/aqua-v2`: what this release tells a person's Aqua, held to what a
//! turn of theirs can do. Every tool it names is an operation of the catalog
//! that a turn may call, or one a turn does itself, and every call it shows
//! is one that operation takes.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use aqua::Crew;
use aqua::consumers::AthanorSeeder;
use aqua::ports::Packs;
use aqua::seed::{Seeder, Shipped};
use arca::Lane;
use compendium::{Layout, Manifest};
use opus::PackSource as _;
use opus::testkit::Scripted;
use prima::EntryRef;
use sanctum::testing::{NoQuota, athanor_of};
use serde_json::Value;

use super::turns::{home, me};

fn root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../..")
}

/// The files below `folder`, by their paths.
fn files(folder: &Path) -> BTreeMap<String, Vec<u8>> {
    let mut files = BTreeMap::new();
    let mut folders = vec![folder.to_owned()];
    while let Some(within) = folders.pop() {
        for item in std::fs::read_dir(within).unwrap() {
            let path = item.unwrap().path();
            if path.is_dir() {
                folders.push(path);
                continue;
            }
            let name = path.strip_prefix(folder).unwrap().to_str().unwrap();
            files.insert(name.to_owned(), std::fs::read(&path).unwrap());
        }
    }
    files
}

/// What `seed/<of>` tells in words, by its files.
fn told(of: &str) -> BTreeMap<String, String> {
    let files = files(&root().join("seed").join(of));
    let texts = files.into_iter().filter(|(path, _)| path.ends_with(".md"));
    texts
        .map(|(path, bytes)| (path, String::from_utf8(bytes).unwrap()))
        .collect()
}

/// A seed folder whose `aqua` is `seed/aqua-v2`, as a release lays it out.
struct Release(PathBuf);

impl Release {
    fn new() -> Self {
        static MADE: AtomicU64 = AtomicU64::new(0);
        let (process, made) = (std::process::id(), MADE.fetch_add(1, Ordering::Relaxed));
        let release =
            Self(std::env::temp_dir().join(format!("cyfr-aqua-v2-seed-{process}-{made}")));
        for (path, bytes) in files(&root().join("seed/aqua-v2")) {
            let file = release.0.join("aqua").join(path);
            std::fs::create_dir_all(file.parent().unwrap()).unwrap();
            std::fs::write(file, bytes).unwrap();
        }
        release
    }
}

impl Drop for Release {
    fn drop(&mut self) {
        drop(std::fs::remove_dir_all(&self.0));
    }
}

/// What a tool takes: its arguments, and those it is not called without.
#[derive(Debug, Default)]
struct Takes {
    named: BTreeSet<String>,
    required: BTreeSet<String>,
    /// What each item of a list it takes has.
    of_items: BTreeSet<String>,
}

/// The operations a turn may call, as the catalog's own files declare them.
fn of_turns() -> BTreeMap<String, Takes> {
    let mut found = BTreeMap::new();
    for (path, bytes) in files(&root().join("contracts/catalog")) {
        let text = String::from_utf8(bytes).unwrap();
        // A family of streams alone has none.
        let Some((_, operations)) = text.split_once("\noperations:\n") else {
            assert!(text.contains("\nstreams:\n"), "{path}");
            continue;
        };
        let mut at: Option<(String, Takes, bool)> = None;
        let mut in_args = false;
        for line in operations.lines().chain(["end:"]) {
            let depth = line.len() - line.trim_start().len();
            let said = line.trim();
            if said.is_empty() || said.starts_with('#') {
                continue;
            }
            // The next operation, or what follows them all.
            if depth <= 2 {
                if let Some((name, takes, true)) = at.take() {
                    found.insert(name, takes);
                }
                if depth == 0 {
                    break;
                }
                let name = said.strip_suffix(':').expect(said).to_owned();
                at = Some((name, Takes::default(), false));
                continue;
            }
            let (_, takes, by_turns) = at.as_mut().expect(said);
            if depth == 4 {
                in_args = said == "args:";
                if let Some(planes) = said.strip_prefix("planes: ") {
                    *by_turns = planes.contains("turn");
                }
            } else if in_args && depth == 6 {
                if let Some(required) = said.strip_prefix("required: [") {
                    let required = required.strip_suffix(']').unwrap().split(", ");
                    takes.required = required.map(str::to_owned).collect();
                }
            } else if in_args && depth == 8 {
                let (name, _) = said.split_once(':').unwrap();
                takes.named.insert(name.to_owned());
            }
        }
    }
    found
}

/// What a turn does itself, which is no operation.
fn of_itself() -> BTreeMap<String, Takes> {
    let tools = aqua_core::tools(true).into_iter();
    let takes = tools.map(|tool| {
        let schema: Value = serde_json::from_str(&tool.parameters).unwrap();
        let named = schema["properties"].as_object().unwrap().keys().cloned();
        let required = schema["required"].as_array().unwrap().iter();
        let arguments = schema["properties"].as_object().unwrap().values();
        let of_items = arguments.filter_map(|it| it["items"]["properties"].as_object());
        let takes = Takes {
            of_items: of_items.flat_map(|it| it.keys().cloned()).collect(),
            named: named.collect(),
            required: required.map(|it| it.as_str().unwrap().to_owned()).collect(),
        };
        (tool.name, takes)
    });
    takes.collect()
}

/// The streams a page may read: every page's own, and those the canvases
/// that ship name.
fn streams() -> BTreeSet<String> {
    let mut streams = BTreeSet::from(["frame.state", "frame.told"].map(str::to_owned));
    for (path, bytes) in files(&root().join("seed/entries/local/t")) {
        if path.ends_with("/cyfr-manifest.json") {
            let manifest: Value = serde_json::from_slice(&bytes).unwrap();
            let data = &manifest["tincture"]["canvas"]["data"];
            let data = data.as_array().into_iter().flatten();
            streams.extend(data.map(|it| it.as_str().unwrap().to_owned()));
        }
    }
    streams
}

/// What a manifest and a page's own window have that is spelt as an operation
/// is: their members, and what a canvas does to a card.
const MEMBERS: [&str; 12] = [
    "answer.words",
    "change.params",
    "change.words",
    "caps.egress",
    "caps.limits",
    "caps.storage",
    "dependencies.static",
    "element.style",
    "tincture.canvas",
    "tincture.entry",
    "window.cyfr",
    "window.top",
];
/// Words in code that have an underscore and are the name of no tool: a
/// manifest's limits, a layout's version and a crate.
const WORDS: [&str; 5] = [
    "max_memory_bytes",
    "max_request_size",
    "max_response_size",
    "rate_limit",
    "read_text",
];
const FILES: [&str; 7] = ["css", "html", "js", "json", "md", "sh", "ts"];

/// Whether `name` is letters, digits and `_`, all lower-case.
fn is_word(name: &str) -> bool {
    let plain = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_';
    name.starts_with(|c: char| c.is_ascii_lowercase()) && name.bytes().all(plain)
}

/// `text` without its settings and without the programs it shows: what a
/// page's script or a reagent's source spells is that language's.
fn prose(text: &str) -> String {
    let mut kept = String::new();
    let mut program = false;
    for line in text.lines() {
        if let Some(language) = line.trim_start().strip_prefix("```") {
            program = !program && ["html", "js", "rust", "wit"].contains(&language);
        } else if !program {
            kept.push_str(line);
            kept.push('\n');
        }
    }
    kept
}

/// Everything `text` names that reads as a tool and is none of `tools`.
fn unknown(text: &str, tools: &BTreeMap<String, Takes>) -> BTreeSet<String> {
    let sdk = std::fs::read_to_string(root().join("web/prism/sdk/src/cyfr.ts")).unwrap();
    let (_, sdk) = sdk.split_once("export interface Cyfr {").unwrap();
    let (sdk, _) = sdk.split_once("\n}\n").unwrap();
    let in_sdk = |name: &str| {
        sdk.contains(&format!("\n  {name}(")) || sdk.contains(&format!("\n  readonly {name}:"))
    };
    let streams = streams();
    let text = prose(text);
    let mut unknown = BTreeSet::new();
    // A call as an earlier release wrote one: `card(action: "put")`.
    for (at, _) in text.match_indices("(action:") {
        let word = |c: char| c.is_ascii_alphanumeric() || c == '_' || c == '.';
        let before = &text[..at];
        let name = &before[before.trim_end_matches(word).len()..];
        unknown.insert(format!("{name}(action:"));
    }
    let of_a_name = |c: char| c.is_ascii_alphanumeric() || "_./:@#~-".contains(c);
    for run in text.split(|c: char| !of_a_name(c)) {
        let run = run.trim_matches(['.', ':']);
        let Some((family, name)) = run.split_once('.') else {
            continue;
        };
        if !is_word(family) || !is_word(name) || tools.contains_key(run) {
            continue;
        }
        let known = FILES.contains(&name)
            || MEMBERS.contains(&run)
            || streams.contains(run)
            || family == "cyfr" && in_sdk(name);
        if !known {
            unknown.insert(run.to_owned());
        }
    }
    let arguments = tools
        .values()
        .flat_map(|it| it.named.iter().chain(&it.of_items));
    let arguments: BTreeSet<_> = arguments.collect();
    for (nth, span) in text.split('`').enumerate() {
        let is_one = nth % 2 == 1 && is_word(span) && span.contains('_');
        let known = tools.contains_key(span)
            || WORDS.contains(&span)
            || arguments.contains(&span.to_owned());
        if is_one && !known {
            unknown.insert(span.to_owned());
        }
    }
    unknown
}

/// Every call `text` shows with its arguments: `<tool> {…}`.
fn calls(text: &str, tools: &BTreeMap<String, Takes>) -> Vec<(String, Value)> {
    let mut calls = Vec::new();
    for (at, _) in text.match_indices(" {") {
        let before = &text[..at];
        let name = before.rsplit(['\n', '`', ' ']).next().unwrap();
        if !tools.contains_key(name) {
            continue;
        }
        let mut read = serde_json::Deserializer::from_str(&text[at + 1..]).into_iter::<Value>();
        let args = read.next().unwrap();
        calls.push((
            name.to_owned(),
            args.unwrap_or_else(|why| panic!("{name}: {why}")),
        ));
    }
    calls
}

fn tools() -> BTreeMap<String, Takes> {
    let mut tools = of_turns();
    // What was read is the catalog: an operation of each kind, and none that
    // is a person's alone.
    assert!(tools.len() > 30, "{}", tools.len());
    let started = &tools["run.start"];
    let takes = ["entry", "function", "input"].map(str::to_owned);
    assert_eq!(started.named, BTreeSet::from(takes));
    assert_eq!(started.required, started.named);
    assert!(tools["note.list"].required.is_empty());
    assert!(!tools.contains_key("crew.set") && !tools.contains_key("run.events"));
    tools.extend(of_itself());
    tools
}

#[test]
fn every_tool_it_names_is_one_a_turn_has() {
    let tools = tools();
    let told = told("aqua-v2");
    assert_eq!(told.len(), 12, "{:?}", told.keys());
    for (path, text) in &told {
        assert_eq!(unknown(text, &tools), BTreeSet::new(), "{path}");
    }
    // The soul names the tools it is there to have used.
    for named in [
        "run.start",
        "note.add",
        "schedule.set",
        "put_cards",
        "card.list",
    ] {
        assert!(told["aqua.md"].contains(&format!("`{named}`")), "{named}");
    }
}

/// Whatever `text` names of `tools`.
fn named(text: &str, tools: &BTreeMap<String, Takes>) -> BTreeSet<String> {
    let of_a_name = |c: char| c.is_ascii_alphanumeric() || "_.".contains(c);
    let runs = text.split(|c: char| !of_a_name(c));
    let runs = runs.map(|run| run.trim_matches('.'));
    let known = runs.filter(|run| tools.contains_key(*run));
    known.map(str::to_owned).collect()
}

/// What a person's Aqua may use that this catalog does not have. It is in no
/// offer, and nothing that ships tells of it.
const OF_NO_CATALOG: [&str; 2] = ["canvas.apply", "canvas.read"];

/// A person's Aqua is offered each operation it is told of, and no other: it
/// would say of the one that it cannot, and never use the other.
#[tokio::test]
async fn an_aqua_nobody_changed_is_offered_every_operation_it_is_told_of() {
    let of_turns = of_turns();
    let told = told("aqua-v2");
    let told: BTreeSet<_> = told.values().flat_map(|it| named(it, &of_turns)).collect();
    let home = home(Scripted::default());
    let who = home.sanctum.store().read(|tx| {
        let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(me())));
        Crew::who(&rows, None)
    });
    let may_use = who.await.unwrap().tools;
    // Once each, and as many as one may be given at the most.
    let (offered, lacking): (Vec<_>, Vec<_>) = may_use
        .iter()
        .cloned()
        .partition(|name| of_turns.contains_key(name));
    assert_eq!(BTreeSet::from_iter(offered.iter().cloned()), told);
    assert_eq!(offered.len(), told.len());
    let lacking = BTreeSet::from_iter(lacking);
    assert_eq!(lacking, OF_NO_CATALOG.map(str::to_owned).into());
    let most = std::fs::read_to_string(root().join("contracts/catalog/crew.yaml")).unwrap();
    let (_, most) = most
        .split_once("  Tools:\n    type: array\n    maxItems: ")
        .unwrap();
    let most: usize = most.lines().next().unwrap().parse().unwrap();
    assert!(may_use.len() <= most, "{} of {most}", may_use.len());
}

/// The control: what the release before names is found, a name at a time.
#[test]
fn a_tool_there_is_not_is_found_wherever_it_is_named() {
    let tools = tools();
    let mut before = BTreeSet::new();
    for text in told("aqua").values() {
        before.append(&mut unknown(text, &tools));
    }
    for gone in [
        "aqua.skill_create",
        "browser.open",
        "crew.ask",
        "workspace.open",
        "entry(action:",
        "http.get",
    ] {
        assert!(before.contains(gone), "{gone}: {before:?}");
    }
    let soul = &told("aqua-v2")["aqua.md"];
    for (planted, found) in [
        ("Use `aqua.skill_create`.", "aqua.skill_create"),
        ("Then crew.ask, and wait.", "crew.ask"),
        ("Search with `native_search`.", "native_search"),
        ("`card(action: \"put\")`", "card(action:"),
        // An operation there is, which no turn may call.
        ("| x | `crew.set` |", "crew.set"),
        ("```\nnotes.keep {\"body\": \"x\"}\n```", "notes.keep"),
        ("Call `cyfr.fetch`.", "cyfr.fetch"),
        ("It reads `feed.results`.", "feed.results"),
    ] {
        let planted = format!("{soul}\n{planted}\n");
        let one = BTreeSet::from([found.to_owned()]);
        assert_eq!(unknown(&planted, &tools), one);
    }
}

#[test]
fn every_call_it_shows_is_one_its_tool_takes() {
    let tools = tools();
    let mut shown = 0;
    for (path, text) in told("aqua-v2") {
        for (name, args) in calls(&text, &tools) {
            shown += 1;
            let (takes, args) = (&tools[&name], args.as_object().unwrap());
            let given: BTreeSet<_> = args.keys().cloned().collect();
            let why = format!("{path}: {name} {given:?}");
            assert!(given.is_subset(&takes.named), "{why}");
            assert!(takes.required.is_subset(&given), "{why}");
            for (argument, value) in args {
                if argument == "entry" || argument == "into" {
                    EntryRef::parse(value.as_str().unwrap()).expect(&why);
                }
            }
            if name == "layout.put" {
                Layout::read(args["document"].to_string().as_bytes()).expect(&why);
            }
            // A manifest that is written is one that can be built.
            if args
                .get("path")
                .is_some_and(|it| it == "cyfr-manifest.json")
            {
                manifest(args["content"]["text"].as_str().unwrap(), &why);
            }
            // What a turn does itself is read as a turn reads it.
            if of_itself().contains_key(&name) {
                assert_eq!(refused(&name, args), None, "{why}");
            }
            // What ships is asked for a function it has.
            let entry = args.get("entry").and_then(Value::as_str);
            if name == "run.start"
                && let Some(has) = shipped_functions(entry.unwrap())
            {
                let function = args["function"].as_str().unwrap();
                assert!(has.contains(function), "{why}: {function}");
            }
        }
        // And so is one that is named with a function of its own.
        for (entry, function) in functions(&text) {
            let has = shipped_functions(&entry).expect(&entry);
            assert!(has.contains(&function), "{path}: {entry} {function}");
        }
        for shows in text.split("```json\n").skip(1) {
            let (shows, _) = shows.split_once("\n```").unwrap();
            manifest(shows, &path);
        }
    }
    assert!(shown > 20, "{shown}");
}

/// Why a turn takes no such call of `name`, one of those it does itself.
fn refused(name: &str, args: &serde_json::Map<String, Value>) -> Option<String> {
    let call = aqua_core::ToolCall {
        id: aqua_core::CallId("c1".to_owned()),
        operation: name.to_owned(),
        args: serde_json::to_string(args).unwrap(),
        provider: None,
    };
    match aqua_core::parse(&call) {
        Ok(aqua_core::Parsed::Operation) => panic!("{name} is an operation"),
        Ok(_) => None,
        Err(why) => Some(why.reason.as_str().to_owned()),
    }
}

/// The functions of the reagent `entry` names, by its manifest's examples of
/// each. None for one that does not ship.
fn shipped_functions(entry: &str) -> Option<BTreeSet<String>> {
    let entry = EntryRef::parse(entry).unwrap();
    let folder = root().join("seed/entries/local/r").join(entry.name());
    if entry.namespace() != "local" || !folder.is_dir() {
        return None;
    }
    let mut versions = files(&folder);
    versions.retain(|path, _| match path.split_once('/').unwrap() {
        (version, "cyfr-manifest.json") => entry.version().is_none_or(|it| it == version),
        _ => false,
    });
    assert_eq!(versions.len(), 1, "{entry}");
    let manifest: Value = serde_json::from_slice(versions.values().next().unwrap()).unwrap();
    Some(
        manifest["examples"]
            .as_object()
            .unwrap()
            .keys()
            .cloned()
            .collect(),
    )
}

/// Each function `text` names as a reagent's own: "`r:local.http`'s
/// `api#read`".
fn functions(text: &str) -> Vec<(String, String)> {
    let mut found = Vec::new();
    for (at, _) in text.match_indices("`'s `api#") {
        let entry = text[..at].rsplit('`').next().unwrap();
        let function = text[at + "`'s `".len()..].split('`').next().unwrap();
        found.push((entry.to_owned(), function.to_owned()));
    }
    found
}

/// The control: a call that no turn or reagent takes is found, however it is
/// written.
#[test]
fn a_call_there_is_not_is_found_however_it_is_written() {
    let tools = tools();
    let text =
        "`crew.list {}` and\n```\nnote.add {\n  \"body\": \"x\"\n}\n```\nA list {\"of\": 1}.";
    let read = calls(text, &tools);
    let names: Vec<_> = read.iter().map(|(name, _)| name.as_str()).collect();
    assert_eq!(names, ["crew.list", "note.add"]);
    assert_eq!(read[1].1["body"], "x");

    let puts = |kind: &str| {
        let args = serde_json::json!({ "cards": [{ "card_kind": kind, "title": "One file?" }] });
        refused("put_cards", args.as_object().unwrap())
    };
    assert_eq!(puts("question"), None);
    assert_eq!(puts("A question").as_deref(), Some("arguments_malformed"));

    let has = shipped_functions("r:local.github-actions").unwrap();
    assert!(has.contains("api#look") && !has.contains("api#read"));
    assert_eq!(shipped_functions("r:local.my-thing"), None);
    let soul = functions(&told("aqua-v2")["aqua.md"]);
    let look = ("r:local.github-actions".to_owned(), "api#look".to_owned());
    assert!(soul.contains(&look), "{soul:?}");
}

/// Reads `text` as the manifest of the entry it names itself.
fn manifest(text: &str, why: &str) {
    let named: Value = serde_json::from_str(text).expect(why);
    let kind = if named["tincture"].is_object() {
        't'
    } else {
        'r'
    };
    let [of, name, version] =
        ["publisher", "name", "version"].map(|part| named[part].as_str().expect(why));
    let entry = EntryRef::parse(&format!("{kind}:{of}.{name}:{version}")).expect(why);
    Manifest::read(&entry, text.as_bytes()).expect(why);
}

#[tokio::test]
async fn it_is_read_whole_seeded_and_found_by_a_program_of_the_athanor() {
    let release = Release::new();
    let shipped = Shipped::read(&release.0).unwrap();
    assert!(shipped.soul().starts_with("# Aqua\n"));
    // The same scrolls as `seed/aqua`, whose place it takes.
    let paths = |of: &str| -> Vec<String> {
        let scrolls = files(&root().join("seed").join(of).join("scrolls"));
        scrolls.into_keys().collect()
    };
    let held: Vec<_> = shipped.files().keys().cloned().collect();
    assert_eq!(held, paths("aqua"));
    let scroll = |path: &&String| path.ends_with("/SKILL.md");
    assert_eq!(held.iter().filter(scroll).count(), 10);
    for (path, bytes) in shipped.files() {
        let Some(name) = path.strip_suffix("/SKILL.md") else {
            continue;
        };
        let name = name.strip_prefix("cyfr/skills/").unwrap();
        let text = std::str::from_utf8(bytes).unwrap();
        let begins = format!("---\nname: \"{name}\"\ndescription: \"");
        assert!(text.starts_with(&begins), "{path}");
    }

    let home = home(Scripted::default());
    let blobs = home.sanctum.store().blobs(Arc::new(NoQuota));
    let seeder = Seeder::new(blobs.clone(), shipped.clone());
    let all = shipped.files().keys().cloned().collect();
    let seeding = seeder.stage(athanor_of(me()), all).await.unwrap();
    let seeded = home.sanctum.store().write(Lane::Normal, move |tx| {
        let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(me())));
        Crew::seed(&rows, seeding)?;
        Crew::who(&rows, None)
    });
    let who = seeded.await.unwrap();
    assert!(who.text.starts_with(shipped.soul()) && who.text.ends_with(shipped.rules()));
    let mounts = home.sanctum.store().read(|tx| {
        let grant = arca::testkit::athanor(tx, athanor_of(me()));
        Packs.packs(tx, &grant)
    });
    let mut found = BTreeMap::new();
    for mount in mounts.await.unwrap() {
        found.insert(mount.path, blobs.read(&mount.blob).await.unwrap());
    }
    assert_eq!(found, *shipped.files());
}
