// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What this release tells a person's Aqua, in `seed/aqua` and in the scroll
//! that ships, held to what a turn of theirs can do. Every tool it names is an
//! operation of the catalog that a turn may call, or one a turn does itself,
//! and every call it shows is one that operation takes.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

use aqua::Crew;
use compendium::Manifest;
use opus::testkit::Scripted;
use prima::EntryRef;
use sanctum::testing::athanor_of;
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

/// What a person's Aqua itself is told, from `seed/`.
const SOUL: &str = "aqua/aqua.md";
/// The scroll that ships, from there.
const SCROLL: &str = "entries/local/s/cyfr/1.2.8/";
/// What of it is for people as well, who have operations no turn does.
const GUIDE: &str = "skills/builder/references/reagent-guide.md";

/// What ships that is told in words, by its files: what every Aqua is told,
/// and the scroll that comes to one that thinks with a program.
fn words() -> BTreeMap<String, String> {
    let seed = root().join("seed");
    let of = ["aqua/", SCROLL].map(|folder| {
        let files = files(&seed.join(folder)).into_iter();
        files.map(move |(path, bytes)| (format!("{folder}{path}"), bytes))
    });
    let texts = of.into_iter().flatten();
    let texts = texts.filter(|(path, _)| path.ends_with(".md") && !path.ends_with(GUIDE));
    texts
        .map(|(path, bytes)| (path, String::from_utf8(bytes).unwrap()))
        .collect()
}

/// The guide to making a reagent, which is a file of that scroll.
fn guide() -> String {
    std::fs::read_to_string(root().join("seed").join(SCROLL).join(GUIDE)).unwrap()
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

/// Manifest members written like operations.
const MEMBERS: [&str; 3] = ["caps.egress", "caps.limits", "caps.storage"];
/// Words in code that have an underscore and are the name of no tool: a
/// manifest's limits and a crate's function.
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
        let known = FILES.contains(&name) || MEMBERS.contains(&run);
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
        // One that is shown with any arguments shows none.
        if !tools.contains_key(name) || text[at..].starts_with(" {…}") {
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
    let told = words();
    assert_eq!(told.len(), 10, "{:?}", told.keys());
    for (path, text) in &told {
        assert_eq!(unknown(text, &tools), BTreeSet::new(), "{path}");
    }
    // The soul names the tools it is there to have used.
    for named in [
        "run.start",
        "note.add",
        "schedule.set",
        "put_tiles",
        "tile.list",
    ] {
        assert!(told[SOUL].contains(&format!("`{named}`")), "{named}");
    }
}

/// Of the catalog's families the guide names what a turn calls, one operation
/// that is a person's alone, and WebAssembly's own word for more memory.
#[test]
fn every_operation_the_guide_names_is_there() {
    let families = files(&root().join("contracts/catalog")).into_keys();
    let families: BTreeSet<_> = families
        .map(|path| path.strip_suffix(".yaml").unwrap().to_owned())
        .collect();
    let mut unknown = unknown(&guide(), &tools());
    unknown.retain(|name| {
        let family = name.split_once('.').map(|(family, _)| family);
        family.is_some_and(|family| families.contains(family))
    });
    let others = ["memory.grow", "webhook.create"].map(str::to_owned);
    assert_eq!(unknown, BTreeSet::from(others));
    let webhooks = std::fs::read_to_string(root().join("contracts/catalog/webhook.yaml")).unwrap();
    assert!(webhooks.contains("\n  webhook.create:\n"));
}

/// Whatever `text` names of `tools`.
fn named(text: &str, tools: &BTreeMap<String, Takes>) -> BTreeSet<String> {
    let of_a_name = |c: char| c.is_ascii_alphanumeric() || "_.".contains(c);
    let runs = text.split(|c: char| !of_a_name(c));
    let runs = runs.map(|run| run.trim_matches('.'));
    let known = runs.filter(|run| tools.contains_key(*run));
    known.map(str::to_owned).collect()
}

/// A person's Aqua is offered each operation it is told of, and no other: it
/// would say of the one that it cannot, and never use the other.
#[tokio::test]
async fn an_aqua_nobody_changed_is_offered_every_operation_it_is_told_of() {
    let of_turns = of_turns();
    let told = words();
    let told: BTreeSet<_> = told.values().flat_map(|it| named(it, &of_turns)).collect();
    let home = home(Scripted::default());
    let who = home.sanctum.store().read(|tx| {
        let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(me())));
        Crew::who(&rows, None)
    });
    let may_use = who.await.unwrap().unwrap().tools;
    // Once each, and as many as one may be given at the most.
    assert_eq!(BTreeSet::from_iter(may_use.iter().cloned()), told);
    assert_eq!(may_use.len(), told.len());
    let most = std::fs::read_to_string(root().join("contracts/catalog/crew.yaml")).unwrap();
    let (_, most) = most
        .split_once("  Tools:\n    type: array\n    maxItems: ")
        .unwrap();
    let most: usize = most.lines().next().unwrap().parse().unwrap();
    assert!(may_use.len() <= most, "{} of {most}", may_use.len());
}

/// The control: a name that is no tool's is found, a name at a time.
#[test]
fn a_tool_there_is_not_is_found_wherever_it_is_named() {
    let tools = tools();
    let soul = &words()[SOUL];
    for (planted, found) in [
        ("Use `aqua.skill_create`.", "aqua.skill_create"),
        ("Then crew.ask, and wait.", "crew.ask"),
        ("  - browser.open", "browser.open"),
        (
            "It opens with `workspace.open(title, ask)`.",
            "workspace.open",
        ),
        ("| a page | http.get |", "http.get"),
        ("`entry(action: \"list\")`", "entry(action:"),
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
    for (path, text) in words().into_iter().chain([(GUIDE.to_owned(), guide())]) {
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
                assert_eq!(misfit(entry.unwrap(), function, &args["input"]), None);
            }
        }
        // And so is one that is named with a function of its own.
        for (entry, function) in functions(&text) {
            let has = shipped_functions(&entry).expect(&entry);
            assert!(has.contains(&function), "{path}: {entry} {function}");
        }
        for shows in text.split("```json\n").skip(1) {
            let (shows, _) = shows.split_once("\n```").unwrap();
            // The guide shows what a model answers as well.
            if path != GUIDE || shows.contains("\"publisher\"") {
                manifest(shows, &path);
            }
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

/// What is wrong with calling `function` of `entry`, which ships, with `input`,
/// by the interface it is built to: an argument it does not have, or one that it
/// is not called without.
fn misfit(entry: &str, function: &str, input: &Value) -> Option<String> {
    let entry = EntryRef::parse(entry).unwrap();
    let folder = root().join("seed/entries/local/r").join(entry.name());
    // Its own, beside those of the host it is built to.
    let interfaces = files(&folder).into_iter().filter(|(path, _)| {
        let parts: Vec<_> = path.split('/').collect();
        matches!(parts[..], [_, "wit", file] if file.ends_with(".wit"))
    });
    let [(_, interface)] = &interfaces.collect::<Vec<_>>()[..] else {
        panic!("{entry} has one interface")
    };
    let interface = String::from_utf8(interface.clone()).unwrap();
    let name = function.strip_prefix("api#").unwrap();
    let begins = format!(" {name}: async func(");
    let (_, takes) = interface.split_once(&begins).expect(function);
    let (takes, _) = takes.split_once(") -> ").unwrap();
    let (mut named, mut required) = (BTreeSet::new(), BTreeSet::new());
    // A comma within a type is of that and parts no two arguments.
    let mut within = 0;
    let parts = takes.split(|c: char| {
        within += i32::from(c == '<') - i32::from(c == '>');
        c == ',' && within == 0
    });
    for argument in parts {
        let (name, of) = argument.trim().split_once(": ").unwrap();
        let name = name.trim_start_matches('%');
        named.insert(name);
        if !of.starts_with("option<") {
            required.insert(name);
        }
    }
    let given: BTreeSet<_> = input
        .as_object()
        .unwrap()
        .keys()
        .map(String::as_str)
        .collect();
    let fits = given.is_subset(&named) && required.is_subset(&given);
    (!fits).then(|| format!("{entry} {function}: {given:?} of {named:?}"))
}

/// Each call `text` shows of a function by its name alone, `api#tree {…}`, which
/// is of the reagent that the call before it names.
fn calls_beside(text: &str) -> Vec<(String, String, Value)> {
    let mut found = Vec::new();
    for (at, _) in text.match_indices("`api#") {
        let (function, rest) = text[at + 1..].split_once([' ', '`']).unwrap();
        if !rest.starts_with('{') {
            continue;
        }
        let entry = text[..at].rsplit("\"entry\": \"").next().unwrap();
        let (entry, _) = entry.split_once('"').unwrap();
        let mut read = serde_json::Deserializer::from_str(rest).into_iter::<Value>();
        let input = read.next().unwrap().expect(function);
        found.push((entry.to_owned(), function.to_owned(), input));
    }
    found
}

/// Whoever asks which file mentions somebody has the files looked through, and
/// whoever has a part of one changed has the rest left: the soul shows how each
/// of that is asked, as the reagent takes it.
#[test]
fn it_shows_how_files_are_looked_through_and_changed() {
    let shown = calls_beside(&words()[SOUL]);
    let of: Vec<_> = shown
        .iter()
        .map(|(_, function, _)| function.as_str())
        .collect();
    assert_eq!(
        of,
        [
            "api#grep",
            "api#search",
            "api#tree",
            "api#replace",
            "api#edit",
            "api#read-lines"
        ]
    );
    for (entry, function, input) in &shown {
        assert_eq!(entry, "r:local.files:1.1.1");
        assert_eq!(misfit(entry, function, input), None);
    }
    // The control: another name, and one that is left out.
    let files = "r:local.files:1.1.1";
    for input in [
        serde_json::json!({ "path": "data/" }),
        serde_json::json!({ "pattern": "Ana", "base-path": "data/" }),
    ] {
        assert!(misfit(files, "api#grep", &input).is_some(), "{input}");
    }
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
        let args = serde_json::json!({ "tiles": [{ "tile_kind": kind, "title": "One file?" }] });
        refused("put_tiles", args.as_object().unwrap())
    };
    assert_eq!(puts("question"), None);
    assert_eq!(puts("A question").as_deref(), Some("arguments_malformed"));

    let has = shipped_functions("r:local.github-actions").unwrap();
    assert!(has.contains("api#look") && !has.contains("api#read"));
    assert_eq!(shipped_functions("r:local.my-thing"), None);
    let soul = functions(&words()[SOUL]);
    let look = ("r:local.github-actions".to_owned(), "api#look".to_owned());
    assert!(soul.contains(&look), "{soul:?}");
}

/// Reads `text` as the manifest of the entry it names itself.
fn manifest(text: &str, why: &str) {
    let named: Value = serde_json::from_str(text).expect(why);
    let [of, name, version] =
        ["publisher", "name", "version"].map(|part| named[part].as_str().expect(why));
    let entry = EntryRef::parse(&format!("r:{of}.{name}:{version}")).expect(why);
    Manifest::read(&entry, text.as_bytes()).expect(why);
}

/// Each scroll says what it is called and what it is for before it begins,
/// which is all a program reads of it until it is needed.
#[test]
fn every_scroll_that_ships_is_called_as_its_folder_is() {
    let told = words();
    let named = told.iter().filter_map(|(path, text)| {
        let name = path.strip_prefix(SCROLL)?.strip_prefix("skills/")?;
        Some((name.strip_suffix("/SKILL.md")?, text))
    });
    let mut met = Vec::new();
    for (name, text) in named {
        let begins = format!("---\nname: \"{name}\"\ndescription: \"");
        assert!(text.starts_with(&begins), "{name}");
        met.push(name);
    }
    assert_eq!(
        met,
        [
            "avatars",
            "builder",
            "canvas",
            "capability-acquisition",
            "packs",
            "planner",
            "research",
            "web",
        ]
    );
}
