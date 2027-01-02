// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The authority plane: `contracts/authority.json` held to the catalog as
//! its owners wrote it, and a home that answers by the catalog held to the
//! tables, for every operation as every kind of caller.
//!
//! The file is read here as JSON and the catalog as YAML, by none of the
//! generator's own rules: what `load` refuses is refused again by a
//! reading that shares no code with it.

use std::collections::{BTreeMap, BTreeSet};

use contracts_gen::load;
use contracts_gen::model::{Family, Type};
use contracts_gen::stub_home::{Caller, Made, spelled};
use serde_json::{Value, json};

use crate::suite::Suite;
use crate::support::{read, text};

fn tables() -> Value {
    read(load::AUTHORITY)
}

fn words(value: &Value) -> Vec<&str> {
    let items = value.as_array().into_iter().flatten();
    items.filter_map(Value::as_str).collect()
}

/// The row of `table` whose `member` is `word`.
fn row<'t>(tables: &'t Value, table: &str, member: &str, word: &str) -> &'t Value {
    let rows = tables[table].as_array().into_iter().flatten();
    let found = rows.into_iter().find(|row| row[member] == word);
    found.unwrap_or_else(|| panic!("{table} has no {word}"))
}

/// Whether an operation or a stream of this caller class admits a chat.
fn admits_a_chat(class: &str) -> bool {
    matches!(class, "channel" | "any")
}

/// The kind of caller the tables know each of the stub home's as.
const CALLERS: [(Caller, &str); 5] = [
    (Caller::Nobody, "anonymous"),
    (Caller::Person, "session"),
    (Caller::Channel, "channel"),
    (Caller::Run, "run"),
    (Caller::Turn, "turn"),
];

/// Every operation of the catalog, called as every kind of caller, is let
/// in or refused as the tables say, with the class they say: by its plane,
/// by its class, and by whether its caller can sign for it.
#[test]
fn every_operation_admits_whom_the_tables_say() {
    let tables = tables();
    let refusal = |step: &str| tables["refusals"][step].as_str().unwrap().to_owned();
    // Who was told to have a call signed that could not sign it themselves.
    let mut waits = BTreeSet::new();
    // The generator's own family beside the catalog: it is signed for by
    // anyone, from a turn too, which nothing of the catalog is yet.
    for suite in Suite::both() {
        let mut asked = 0;
        for (_, op, examples) in suite.operations() {
            let args = spelled(&examples["calls"][0]["args"]).to_string();
            for (caller, kind) in CALLERS {
                let of = row(&tables, "callers", "kind", kind);
                let on_plane = op.planes.iter().any(|plane| of["plane"] == **plane);
                let admitted = words(&of["classes"]).contains(&op.caller.as_str());
                // Whoever is let in to what is signed for is told to have it
                // signed: its person signs the card, and there is no second
                // answer for a chat, which cannot. A turn is not asked to: its
                // person is asked about its call on a card of that call's own.
                let expected = match () {
                    () if !on_plane => Some(refusal("known")),
                    () if !admitted && kind == "anonymous" => Some(refusal("who_nobody")),
                    () if !admitted => Some(refusal("who")),
                    () if op.fresh.is_some() && of["plane"] != "turn" => Some(refusal("fresh")),
                    () => None,
                };
                let made = Made {
                    name: &op.name,
                    args: &args,
                    idem: None,
                    confirmation: None,
                };
                let came = suite.home.call(caller, &made).err();
                let class = came.as_ref().map(|why| why.class.clone());
                assert_eq!(class, expected, "{} as {kind}", op.name);
                if op.fresh.is_some() && expected == Some(refusal("fresh")) {
                    // It names the card to sign, and nothing was done.
                    let card = came.and_then(|why| why.card);
                    assert!(card.is_some(), "{} as {kind}", op.name);
                    if kind != "session" {
                        waits.insert(kind);
                    }
                }
                asked += 1;
            }
        }
        assert_eq!(asked, suite.operations().len() * CALLERS.len());
    }
    assert_eq!(refusal("fresh"), "confirmation_required");
    assert_eq!(tables["refusals"].get("fresh_unsigned"), None);
    assert_eq!(waits, ["channel"].into());
    let suite = Suite::catalog();
    // The one kind no stub calls as is let in as the kind beside it is: a
    // device as a session.
    let classes = |kind: &str| row(&tables, "callers", "kind", kind)["classes"].clone();
    assert_eq!(classes("device"), classes("session"));
    assert_eq!(
        tables["callers"].as_array().unwrap().len(),
        CALLERS.len() + 1
    );
    // Nothing that is signed for is let in to a run, which has no card. A
    // chat answers one. A turn is let in to none but what its person is asked
    // about each time, on a card of that call's own: making a version public.
    for (_, op, _) in suite.operations() {
        if op.fresh.is_some() {
            let of_turns = op.name == "entry.publish";
            let planes: &[&str] = if of_turns {
                &["external", "turn"]
            } else {
                &["external"]
            };
            assert_eq!(op.planes, planes, "{}", op.name);
            let each_time = op.turn_card.as_deref() == Some("once_only");
            assert_eq!(each_time, of_turns, "{}", op.name);
        }
    }
}

/// What is signed for is signed for under its own row, and nothing else is
/// signed for: the catalog and the confirmation table name the same
/// operations, each under the same row.
#[test]
fn the_catalog_signs_for_what_the_table_names_and_nothing_else() {
    let (suite, tables) = (Suite::catalog(), tables());
    let mut signed: BTreeMap<&str, (&str, bool)> = BTreeMap::new();
    for row in tables["fresh"].as_array().unwrap() {
        for named in row["operations"].as_array().unwrap() {
            let kernels = named["kernel_only"].as_bool().unwrap();
            let held = (row["row"].as_str().unwrap(), kernels);
            let name = named["name"].as_str().unwrap();
            assert!(signed.insert(name, held).is_none(), "{name}");
        }
    }
    // Each row of the schema's own list, in its order.
    let schema = read(load::SCHEMA);
    let rows = words(&schema["$defs"]["Fresh"]["enum"]);
    let listed: Vec<&str> = tables["fresh"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["row"].as_str().unwrap())
        .collect();
    assert_eq!(listed, rows);

    let operations = suite.operations();
    let declared: BTreeMap<&str, _> = operations
        .iter()
        .map(|(_, op, _)| (op.name.as_str(), *op))
        .collect();
    for (name, op) in &declared {
        let row = signed.get(name).map(|(row, _)| *row);
        assert_eq!(op.fresh.as_deref(), row, "{name}");
    }
    // Every operation the table names is one that is.
    let awaited: BTreeSet<&str> = signed
        .keys()
        .copied()
        .filter(|name| !declared.contains_key(name))
        .collect();
    assert_eq!(awaited, BTreeSet::new());
}

/// What the kernel alone sends or reads is declared so wherever the tables
/// say it, by its name, by its row, or by the verb that lets someone in, and
/// nowhere else.
#[test]
fn what_the_kernel_alone_sends_is_declared_so_in_the_catalog_and_nothing_else_is() {
    let (suite, tables) = (Suite::catalog(), tables());
    let kernels = &tables["kernel_only"];
    let named = words(&kernels["operations"]);
    let families = words(&kernels["admitting"]["families"]);
    let verbs = words(&kernels["admitting"]["verbs"]);
    let signed = tables["fresh"].as_array().unwrap().iter();
    let signed: Vec<&Value> = signed
        .flat_map(|row| row["operations"].as_array().unwrap())
        .collect();
    let mut held = BTreeSet::new();
    for (_, op, _) in suite.operations() {
        let (family, action) = op.name.split_once('.').unwrap();
        let verb = action.split('_').next().unwrap();
        let by_row = signed
            .iter()
            .any(|it| it["name"] == *op.name && it["kernel_only"] == true);
        let lets_in = families.contains(&family) && verbs.contains(&verb);
        let is_kernels = named.contains(&op.name.as_str()) || by_row || lets_in;
        assert_eq!(op.kernel_only, is_kernels, "{}", op.name);
        if is_kernels {
            held.insert(op.name.clone());
        }
    }
    for (stream, _) in suite.streams() {
        let reads_alone = words(&kernels["streams"]).contains(&stream.name.as_str());
        assert_eq!(stream.kernel_only, reads_alone, "{}", stream.name);
        if reads_alone {
            held.insert(stream.name.clone());
        }
    }
    // What the tables name outright is in the catalog: no name is one of no
    // family.
    let streams = words(&kernels["streams"]);
    let named = named.iter().chain(&streams);
    let awaited: Vec<&str> = named
        .filter(|name| !held.contains(**name))
        .copied()
        .collect();
    assert!(awaited.is_empty(), "{awaited:?}");
    // Whatever lets someone in, or says a secret once, is of a family the
    // tables keep to the kernel by its verb.
    let families = &kernels["admitting"]["families"];
    assert_eq!(
        words(families),
        ["channel", "door", "invitation", "pairing"]
    );
    assert_eq!(
        words(&kernels["admitting"]["verbs"]),
        ["allow", "create", "expect", "pair"]
    );
    for (_, op, _) in suite.operations() {
        // What is typed into a program is never sent twice either, and its
        // answer says nothing.
        if op.replay == "never" && op.name != "program.input" {
            assert!(op.kernel_only, "{} says a secret once", op.name);
        }
    }
}

/// SECURITY.md §2.1 and §10, written out: what each kind of standing does
/// at most. A chat reaches its person's Aqua, stops it, answers a card and
/// reads what either says; what starts work by itself calls nothing by
/// name; and none of them administers the home.
#[test]
fn each_standing_is_held_to_the_ceiling_the_rules_give_it() {
    let tables = tables();
    let ceiling = |standing: &str| row(&tables, "ceilings", "standing", standing).clone();
    let chat = ceiling("channel");
    assert_eq!(
        words(&chat["operations"]),
        ["message.send", "system.settle", "thread.stop"]
    );
    assert_eq!(words(&chat["streams"]), ["system.cards", "thread.events"]);
    assert_eq!(words(&chat["effects"]), ["read", "write"]);
    for standing in ["schedule", "webhook", "feed"] {
        let none = ceiling(standing);
        let held = [&none["operations"], &none["streams"], &none["effects"]];
        assert!(
            held.iter().all(|it| words(it).is_empty() && it.is_array()),
            "{standing}"
        );
    }
    let ceilings = tables["ceilings"].as_array().unwrap();
    assert_eq!(ceilings.len(), 4);
    assert!(ceilings.iter().all(|it| it["home"] == false));
}

/// Whose rows an operation reaches is its scope's to say, and the rules
/// say which scope: what administers the home is the home's, what acts on
/// a shared thread is held to a seat in it, and an answer to a card is
/// judged by the card. Each is read here from the files as their owners
/// wrote them.
#[test]
fn every_operation_reaches_what_the_rules_say_it_reaches() {
    let (suite, tables) = (Suite::catalog(), tables());
    let administered = words(&tables["administered"]);
    assert_eq!(
        administered,
        [
            "athanor.erase",
            "door",
            "invitation",
            "registry.defaults",
            "registry.offer",
            "settings"
        ]
    );
    let scope = |scope: &str| row(&tables, "scopes", "scope", scope).clone();
    // Whoever lacks what a scope needs is told what anyone is of what is
    // not there.
    for (needing, needs) in [
        ("shared", "seat"),
        ("thread", "seat_where_shared"),
        ("home", "administrator"),
    ] {
        let of = scope(needing);
        assert_eq!(
            (&of["needs"], &of["without"]),
            (&needs.into(), &"not_found".into())
        );
    }
    // Whose rows each scope reaches, and no scope reaches another's: what
    // is shared is a shared thread's and never a member's own.
    let reach = [
        ("athanor", "own"),
        ("shared", "shared_thread"),
        ("thread", "own_or_shared_thread"),
        ("home", "home"),
        ("none", "nothing"),
    ];
    assert_eq!(tables["scopes"].as_array().unwrap().len(), reach.len());
    for (of, reaches) in reach {
        assert_eq!(scope(of)["reaches"], reaches, "{of}");
    }
    for unneeding in ["athanor", "none"] {
        let of = scope(unneeding);
        assert!(
            of["needs"].is_null() && of["without"].is_null(),
            "{unneeding}"
        );
    }
    let (mut homes, mut seated) = (0, 0);
    for (family, op, _) in suite.operations() {
        let written = &suite.written[&family.name]["operations"][&op.name];
        let scope = written["scope"].as_str().unwrap();
        let of_the_home = scope == "home";
        let named = [family.name.as_str(), op.name.as_str()];
        let is_administered = named.iter().any(|name| administered.contains(name));
        assert_eq!(of_the_home, is_administered, "{}", op.name);
        homes += usize::from(of_the_home);
        // No standing reaches the home's scope, so nothing of it admits one.
        assert!(!of_the_home || !admits_a_chat(&op.caller), "{}", op.name);
        // An argument that has to name a shared thread.
        let required = words(&written["args"]["required"]);
        let names_shared = required.iter().any(|name| {
            let kind = &written["args"]["properties"][*name];
            let kind = match kind["$ref"].as_str() {
                Some(named) => {
                    &suite.written[&family.name]["$defs"][named.rsplit('/').next().unwrap()]
                }
                None => kind,
            };
            kind["x-rust"] == "prima::SharedThreadId"
        });
        if names_shared {
            assert!(matches!(scope, "shared" | "thread"), "{}", op.name);
            seated += 1;
        }
        let by_card = written["reduces_authority"] == "by_card";
        assert_eq!(by_card, op.name == "system.settle", "{}", op.name);
    }
    // There are some of each to hold: a rule nothing is held to holds
    // nothing.
    assert!(homes >= 4 && seated >= 3, "{homes} {seated}");
    for ceiling in tables["ceilings"].as_array().unwrap() {
        assert_eq!(ceiling["home"], false, "{}", ceiling["standing"]);
    }
    // An answer to a card is given from every surface, a chat's too: what
    // each may answer is the settlement table's to say.
    let settle = &suite.written["system"]["operations"]["system.settle"];
    assert_eq!(settle["caller"], "any");
}

/// What the application may do: the kernel's own list of what it forwards is
/// the catalog's operations and streams that are not the kernel's alone, name
/// for name.
#[test]
fn the_application_calls_what_the_catalog_lets_it() {
    let suite = Suite::catalog();
    let listed = |family: &str, list: &str| -> Vec<String> {
        let fragment = text(&format!("web/prism/kernel/src/gen/allow/{family}.ts"));
        let line = fragment.lines().find_map(|line| {
            line.strip_prefix(&format!("export const {list}: readonly string[] = "))
        });
        // A list of none is not written.
        let Some(line) = line else {
            return Vec::new();
        };
        let names: Vec<String> = serde_json::from_str(line.trim_end_matches(';')).unwrap();
        assert!(!names.is_empty(), "{family} lists {list}, and none of it");
        names
    };
    let forwarded = |kernel_only: bool, planes: &[String]| {
        !kernel_only && planes.iter().any(|plane| plane == "external")
    };
    for family in suite.home.families() {
        let operations = family.operations.iter();
        let operations = operations.filter(|op| forwarded(op.kernel_only, &op.planes));
        let (http, operations): (Vec<_>, Vec<_>) = operations
            .map(|op| (op.is_http_alone().then(|| op.name.clone()), op.name.clone()))
            .unzip();
        let http: Vec<_> = http.into_iter().flatten().collect();
        assert_eq!(listed(&family.name, "http"), http, "{}", family.name);
        assert_eq!(
            listed(&family.name, "operations"),
            operations,
            "{}",
            family.name
        );
        let streams = family.streams.iter();
        let streams = streams.filter(|it| forwarded(it.kernel_only, &it.planes));
        let streams: Vec<_> = streams.map(|it| it.name.clone()).collect();
        assert_eq!(listed(&family.name, "streams"), streams, "{}", family.name);
        // Nothing the application calls is signed for by the kernel alone, settles
        // a card or says a secret once.
        for name in &operations {
            let (_, op) = (
                family,
                family
                    .operations
                    .iter()
                    .find(|op| op.name == *name)
                    .unwrap(),
            );
            let says_nothing = op.name == "program.input";
            assert!(op.replay != "never" || says_nothing, "{name}");
        }
    }
}

/// A ceiling names what there is: every operation and stream a standing is
/// held to by name is one of the catalog, of an effect the ceiling has and
/// of a class that admits it. Nothing else of the catalog is.
#[test]
fn a_ceiling_names_operations_the_catalog_has() {
    let (suite, tables) = (Suite::catalog(), tables());
    let operations = suite.operations();
    let streams = suite.streams();
    let mut named = BTreeSet::new();
    for ceiling in tables["ceilings"].as_array().unwrap() {
        let standing = ceiling["standing"].as_str().unwrap();
        let effects = words(&ceiling["effects"]);
        for name in words(&ceiling["operations"]) {
            let found = operations.iter().find(|(_, op, _)| op.name == name);
            let (_, op, _) = found.unwrap_or_else(|| panic!("{standing}: no {name}"));
            assert!(effects.contains(&op.effect.as_str()), "{standing}: {name}");
            assert!(admits_a_chat(&op.caller), "{standing}: {name}");
            named.insert(name);
        }
        for name in words(&ceiling["streams"]) {
            let found = streams.iter().find(|(stream, _)| stream.name == name);
            let (stream, _) = found.unwrap_or_else(|| panic!("{standing}: no {name}"));
            assert!(effects.contains(&"read"), "{standing}: {name}");
            assert!(admits_a_chat(&stream.caller), "{standing}: {name}");
            named.insert(name);
        }
    }
    let called = operations.iter().map(|(_, op, _)| (&op.name, &op.caller));
    let read = streams
        .iter()
        .map(|(stream, _)| (&stream.name, &stream.caller));
    for (name, class) in called.chain(read) {
        assert_eq!(admits_a_chat(class), named.contains(&**name), "{name}");
    }
}

/// What a turn's person is asked before it is done for them, as each file
/// says it. Everything a turn may call says one of the three; what it
/// destroys, and what it makes public, is asked about each time; what asks
/// is answered `asked` with its card, and what does not never is.
#[test]
fn a_turns_person_is_asked_as_each_operation_says() {
    let suite = Suite::catalog();
    let mut of = BTreeMap::<&str, Vec<&str>>::new();
    for (family, op, _) in suite.operations() {
        let written = &suite.written[&family.name]["operations"][&op.name];
        let on_turns = words(&written["planes"]).contains(&"turn");
        let turn_card = written["turn_card"].as_str();
        assert_eq!(turn_card.is_some(), on_turns, "{}", op.name);
        // What anything of it may be answered with, a type of its own or not.
        let answers = written["answers"]["asked"].as_object();
        let Some(turn_card) = turn_card else {
            assert!(answers.is_none(), "{}: nobody's turn asks", op.name);
            continue;
        };
        if written["effect"] == "destructive" {
            assert_eq!(turn_card, "once_only", "{}", op.name);
        }
        assert_eq!(answers.is_some(), turn_card != "none", "{}", op.name);
        of.entry(turn_card).or_default().push(&op.name);
    }
    assert_eq!(
        of["once_only"],
        [
            "entry.publish",
            "entry.remove",
            "feed.delete",
            "file.delete",
            "schedule.delete",
            "webhook.delete",
        ]
    );
    assert_eq!(
        of["scoped"],
        [
            "build.compile",
            "canvas.apply",
            "entry.activate",
            "entry.deactivate",
            "entry.fork",
            "entry.pull",
            "feed.pause",
            "feed.resume",
            "feed.set",
            "file.move",
            "file.offer",
            "file.write",
            "schedule.pause",
            "schedule.resume",
            "schedule.set",
            "source.write",
            "toolserver.call",
        ]
    );
    assert_eq!(
        of.keys().copied().collect::<Vec<_>>(),
        ["none", "once_only", "scoped"]
    );
    // Whatever else a turn does unasked is a read, a run its person's own
    // entries allow, or a change of the athanor it can undo.
    let operations = suite.operations();
    let unasked = operations
        .iter()
        .filter(|(_, op, _)| of["none"].contains(&&*op.name));
    let done: Vec<&str> = unasked
        .filter(|(_, op, _)| op.effect != "read")
        .map(|(_, op, _)| op.name.as_str())
        .collect();
    assert_eq!(done, ["file.withdraw", "note.add", "run.start", "run.stop"]);
}

/// The cards a surface is told of are those the tables answer: the same
/// kinds, and the same verdicts, as `system.yaml` declares them.
#[test]
fn the_cards_stream_speaks_of_the_cards_the_tables_answer() {
    let (suite, tables) = (Suite::catalog(), tables());
    let system = &suite.written["system"]["$defs"];
    let kinds: BTreeSet<&str> = words(&system["Card"]["properties"]["kind"]["enum"])
        .into_iter()
        .collect();
    let cards = tables["cards"].as_array().unwrap().iter();
    let answered: BTreeSet<&str> = cards.map(|card| card["kind"].as_str().unwrap()).collect();
    assert_eq!(kinds, answered);
    let verdicts: BTreeSet<&str> = words(&system["Verdict"]["enum"]).into_iter().collect();
    assert_eq!(verdicts, words(&tables["verdicts"]).into_iter().collect());
    // Every verdict settles something, somewhere, and every card but the
    // one nobody may answer from afar is answered from every surface.
    let settlements = tables["settlements"].as_array().unwrap();
    for verdict in &verdicts {
        assert!(
            settlements.iter().any(|it| it["verdict"] == **verdict),
            "{verdict}"
        );
    }
    for card in tables["cards"].as_array().unwrap() {
        for surface in words(&tables["surfaces"]) {
            let answers = settlements
                .iter()
                .any(|it| it["card"] == card["card"] && it["surface"] == surface);
            let afar = card["card"] == "news" && surface != "kernel";
            assert_eq!(answers, !afar, "{} from {surface}", card["card"]);
        }
    }
}

/// Who raises each kind of card, and no one else: a line is asked by
/// whoever makes the guarded call, an ask and a secret's line by a run
/// alone, and what is signed for and a restore's checklist by Sanctum itself.
/// Each line is asked on the card of its own kind, but for what of it is
/// allowed once at a time: what storage deletes, what an operation says of
/// itself, and having a version of a scroll used.
#[test]
fn each_card_is_raised_by_its_owner_and_each_line_asked_on_its_card() {
    let tables = tables();
    let raised: [(&str, &[&str]); 6] = [
        ("line", &["aqua", "canvas", "compendium", "opus"]),
        ("line_once", &["compendium", "opus"]),
        ("line_secret", &["opus"]),
        ("ask", &["opus"]),
        ("fresh_confirmation", &["sanctum"]),
        ("news", &["sanctum"]),
    ];
    assert_eq!(tables["cards"].as_array().unwrap().len(), raised.len());
    for (card, by) in raised {
        let of = row(&tables, "cards", "card", card);
        assert_eq!(words(&of["raised_by"]), by, "{card}");
    }
    let never = json!([]);
    let of_some = json!({
        "declared": "turn_card",
        "entries": [
            { "operation": "entry.activate", "kind": "s" },
            { "operation": "entry.activate", "elsewhere": "sends" },
        ],
    });
    let asked_on = [
        ("aloud", "line", &never),
        ("ask", "ask", &never),
        ("credential", "line", &never),
        ("http", "line", &never),
        ("operation", "line", &of_some),
        ("secret", "line_secret", &never),
        ("storage", "line", &json!(["delete"])),
        ("tool", "line", &never),
    ];
    assert_eq!(tables["lines"].as_array().unwrap().len(), asked_on.len());
    for (line, card, once_only) in asked_on {
        let of = row(&tables, "lines", "line", line);
        assert_eq!((&of["card"], &of["once_only"]), (&json!(card), once_only));
        // Only an ask is ever answered for any caller.
        assert_eq!(of["any_caller"].is_null(), line != "ask", "{line}");
        // An answer that names a caller names the tool, and no version of it.
        assert!(
            !words(&of["standing_answer"]).contains(&"manifest"),
            "{line}"
        );
    }
    // A version that nobody chose asks each time, whatever it asks.
    assert_eq!(tables["unchosen"], "line_once");
}

/// What is allowed once at a time is answered as a line is, on the same terms,
/// but for the answer that would stand, which no surface has, and for what a
/// chat may say: its person allows it where they signed in, and a chat only
/// denies it.
#[test]
fn what_is_asked_each_time_is_allowed_by_no_chat_and_never_for_good() {
    let tables = tables();
    let settlements = |card: &str| -> Vec<Value> {
        let all = tables["settlements"].as_array().unwrap().iter();
        let of_the_card = all.filter(|it| it["card"] == card).cloned();
        of_the_card
            .map(|mut it| {
                it["card"] = Value::Null;
                it
            })
            .collect()
    };
    let (mut lines, once) = (settlements("line"), settlements("line_once"));
    let before = lines.len();
    lines.retain(|it| it["verdict"] == "deny" || it["surface"] == "kernel");
    lines.retain(|it| it["verdict"] != "allow_always");
    assert_eq!((once.len(), &once), (before - 2, &lines));
    let allowed = once.iter().filter(|it| it["verdict"] != "deny");
    let from: Vec<_> = allowed.map(|it| (&it["surface"], &it["verdict"])).collect();
    assert_eq!(from, [(&json!("kernel"), &json!("allow_once"))]);
    // A person is told of it as a line, whose verdicts are fewer.
    assert_eq!(row(&tables, "cards", "card", "line_once")["kind"], "line");
}

/// Where a card may go from where it is, and nowhere else: it is settled
/// once, what it allowed is done once and only once it was settled, and a
/// card that was left waits for its person until they answer it or what it
/// showed is superseded.
#[test]
fn a_card_goes_only_where_its_machine_says() {
    let machine = &tables()["machines"]["card"];
    let moves: BTreeSet<(&str, &str, &str)> = machine["moves"]
        .as_array()
        .unwrap()
        .iter()
        .map(|it| {
            let word = |member: &str| it[member].as_str().unwrap();
            (word("from"), word("on"), word("to"))
        })
        .collect();
    let expected = [
        ("open", "settle", "settled"),
        ("open", "leave", "left"),
        ("open", "deadline", "expired"),
        ("open", "withdraw", "withdrawn"),
        ("left", "settle", "settled"),
        ("left", "withdraw", "withdrawn"),
        ("settled", "use", "spent"),
    ];
    assert_eq!(moves, expected.into());
    assert_eq!(machine["moves"].as_array().unwrap().len(), expected.len());
    assert_eq!(
        words(&machine["states"]),
        ["open", "left", "settled", "spent", "expired", "withdrawn"]
    );
    for (from, on, _) in &moves {
        // Nothing leaves an end, and no two moves start alike.
        assert!(!["spent", "expired", "withdrawn"].contains(from), "{from}");
        let alike = moves
            .iter()
            .filter(|(of, when, _)| of == from && when == on);
        assert_eq!(alike.count(), 1, "{from} {on}");
    }
}

/// The most bytes a value of `kind` is written in, with every character of
/// a text at `wide` bytes. JSON writes a control character in six, and no
/// character in more. A text that is held to base64url has none but those it
/// writes in one.
fn most(family: &Family, kind: &Type, wide: u64) -> u64 {
    match family.resolved(kind) {
        Type::Object(object) => {
            let fields = object.fields.iter();
            let held =
                fields.map(|field| field.name.len() as u64 + 4 + most(family, &field.kind, wide));
            2 + held.sum::<u64>()
        }
        Type::Text {
            max,
            is_base64url: true,
            ..
        } => 2 + max,
        Type::Text { max, .. } => 2 + max * wide,
        Type::Enum { values, .. } => 2 + values.iter().map(String::len).max().unwrap_or(0) as u64,
        Type::Integer { min, max, .. } => min.to_string().len().max(max.to_string().len()) as u64,
        Type::Boolean => 5,
        Type::List { items, max, .. } => 2 + max * (1 + most(family, items, wide)),
        Type::Document { max_bytes } => *max_bytes,
        Type::OneOf(cases) => {
            let cases = cases.iter();
            let held = cases.map(|(name, kind)| name.len() as u64 + 5 + most(family, kind, wide));
            held.max().unwrap_or(0)
        }
        Type::Ref(_) => unreachable!("a reference is resolved"),
    }
}

/// A card reaches every surface whatever it shows: one that holds as much
/// as its schema lets it, every character of it one that JSON writes in
/// six bytes, is carried in one frame of `/sync` with room for what a frame
/// says around its item. crates/sanctum writes such a card out and counts
/// it (`a_card_of_nothing_but_control_characters_fits_a_frame`).
#[test]
fn no_card_outgrows_a_frame_of_sync() {
    let suite = Suite::catalog();
    let frame = read("contracts/vectors/sync_wire.json")["limits"]["frame_bytes"]
        .as_u64()
        .unwrap();
    let families = suite.home.families();
    let system = families
        .iter()
        .find(|family| family.name == "system")
        .unwrap();
    let cards = system
        .streams
        .iter()
        .find(|stream| stream.name == "system.cards")
        .unwrap();
    let item = cards.sent();
    let (narrow, wide) = (most(system, &item, 1), most(system, &item, 6));
    // What is around an item in its frame: its kind, its stream and its place.
    let around = 256;
    assert!(narrow < wide && wide + around < frame, "{wide} of {frame}");
    // And the same of every stream there is, but for those whose owner counts
    // each item as it makes it, and says less where one would be too long
    // (crates/canvas/src/changes.rs and presence.rs).
    const COUNTED: [&str; 2] = ["canvas.changes", "canvas.presence"];
    let mut counted = Vec::new();
    for family in families {
        for stream in &family.streams {
            let item = stream.sent();
            let wide = most(family, &item, 6);
            if COUNTED.contains(&&*stream.name) {
                counted.push(&*stream.name);
                assert!(wide > frame, "{}: nothing is to be counted", stream.name);
                continue;
            }
            assert!(wide + around < frame, "{}: {wide} of {frame}", stream.name);
        }
    }
    assert_eq!(counted, COUNTED);
}
