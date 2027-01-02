// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Adding a program, changing it, looking at it and removing it.

use arca::testkit::by_hand;
use opus::testkit::locus::backends::Operation;
use prima::dest::{Destination, HostPattern, Method, PathPrefix, Scheme};
use prima::placement::Placement;
use prima::teller::CredentialKind;
use sanctum::ops::{VaultHandlers, VaultPut};
use sanctum::testing::{answers_kept, enters_anew, neighbour, revokes, store};
use sanctum::{VaultEntry, unrepeatable};

use super::*;
use crate::support::Folder;

#[tokio::test]
async fn a_program_is_added_listed_changed_and_removed() {
    let home = Home::open().await;
    let args = json!({
        "program": "github", "way": "mcp", "command": "run --token $TOKEN",
        "environment": [
            { "name": "TOKEN", "is": { "credential": { "entry": EntryId::mint(1, [1; 10]) } } },
            { "name": "TZ", "is": { "text": "UTC" } },
        ],
        "folder": { "scratch": {} }, "hosts": ["api.github.com"],
    });
    let made = home.creates(&args).await.unwrap();
    assert_eq!(
        (&made["created"]["program"], &made["created"]["revision"]),
        (&json!("github"), &json!(1))
    );
    let warnings = made["created"]["warnings"].as_array().unwrap();
    assert!(
        warnings[0].as_str().unwrap().contains("TOKEN"),
        "{warnings:?}"
    );
    home.creates(&shell()).await.unwrap();
    let [github, shell_] = home.lists().await.try_into().unwrap();
    // The names of its variables alone: never what they hold.
    assert_eq!(
        github,
        json!({
            "program": "github", "way": "mcp", "revision": 1, "command": "run --token $TOKEN",
            "folder": { "scratch": {} }, "environment": ["TOKEN", "TZ"], "keys": [],
            "hosts": ["api.github.com"], "sessions": [], "ended": [],
        })
    );
    assert_eq!(shell_["program"], "shell");

    let taken = home.creates(&args).await.unwrap_err();
    assert_eq!(refused(&taken), (Class::Conflict, "program_exists"));
    // It is changed from what its person saw, and from nothing else.
    let mut changed = json!({ "program": "github", "seen": 2, "command": "run",
        "folder": { "scratch": {} } });
    let no = home.update(raw(&changed)).await.unwrap_err();
    assert_eq!(refused(&no), (Class::Conflict, "program_changed"));
    changed["seen"] = 1.into();
    let made = home.update(raw(&changed)).await.unwrap();
    assert_eq!(
        made["updated"],
        json!({ "program": "github", "revision": 3 })
    );
    let listed = &home.lists().await[0];
    // What is left out is as it is for a new one, and how it is used stays.
    assert_eq!(
        (&listed["environment"], &listed["hosts"]),
        (&json!([]), &Value::Null)
    );
    assert_eq!(listed["way"], "mcp");

    assert_eq!(
        home.deletes("github").await.unwrap()["deleted"]["program"],
        "github"
    );
    assert_eq!(home.lists().await.len(), 1);
    let no = home.deletes_at("github", 3).await.unwrap_err();
    assert_eq!(refused(&no), (Class::NotFound, "program_not_found"));
    changed["seen"] = 2.into();
    assert_eq!(
        home.update(raw(&changed)).await.unwrap_err().class(),
        Class::NotFound
    );
}

/// A program that is removed and added anew under its name is another: nothing
/// that was opened for the first changes it.
#[tokio::test]
async fn nothing_that_was_opened_for_a_program_changes_the_next_of_its_name() {
    let home = Home::open().await;
    let made = home.creates(&shell()).await.unwrap();
    let old = json!({ "program": "shell", "seen": made["created"]["revision"], "command": "sh",
        "folder": { "scratch": {} } });
    home.deletes("shell").await.unwrap();
    let again = home.creates(&shell()).await.unwrap();
    let revision = &again["created"]["revision"];
    assert_ne!(revision, &made["created"]["revision"]);
    let no = home.update(raw(&old)).await.unwrap_err();
    assert_eq!(refused(&no), (Class::Conflict, "program_changed"));
    let left = &home.lists().await[0];
    assert_eq!(
        (&left["revision"], &left["command"]),
        (revision, &shell()["command"])
    );
}

/// Whoever removes a program removes the one they saw: one that was added since
/// under its name stays as it is, with its folder and what runs of it.
#[tokio::test]
async fn a_program_is_removed_only_as_it_was_seen() {
    let home = Home::open().await;
    let mut args = shell();
    args["folder"] = json!({ "kept": { "megabytes": 64 } });
    let revision = |made: Value| made["created"]["revision"].as_u64().unwrap();
    let first = revision(home.creates(&args).await.unwrap());
    home.deletes_at("shell", first).await.unwrap();
    let second = revision(home.creates(&args).await.unwrap());
    home.opens("shell").await.unwrap();
    let folder = home.keeps("shell").await.unwrap()["folder"]["folder"].clone();
    let before = home.lists().await;

    let no = home.deletes_at("shell", first).await.unwrap_err();
    assert_eq!(refused(&no), (Class::Conflict, "program_changed"));
    assert_eq!(home.lists().await, before);
    let kept = home.keeps("shell").await.unwrap();
    assert_eq!(kept["folder"]["folder"], folder);

    home.deletes_at("shell", second).await.unwrap();
    assert!(home.lists().await.is_empty());
}

#[tokio::test]
async fn a_program_that_cannot_be_run_is_not_added() {
    let home = Home::open().await;
    for (member, value, reason) in [
        ("program", json!("My shell"), "program_name"),
        (
            "command",
            json!("run vault:key"),
            "program_command_credential",
        ),
        ("hosts", json!(["*.example.com"]), "program_hosts"),
        // No host at all is no list of them, and is not every one.
        ("hosts", json!([]), "argument_out_of_bounds"),
        (
            "environment",
            json!([{ "name": "PATH", "is": { "text": "x" } }]),
            "program_variable_reserved",
        ),
        (
            "environment",
            json!([{ "name": "KEY", "is": { "text": "x" } }]),
            "program_variable_text",
        ),
    ] {
        let mut args = shell();
        args[member] = value;
        let no = home.creates(&args).await.unwrap_err();
        assert_eq!(refused(&no), (Class::InvalidArgument, reason));
    }
    assert!(home.lists().await.is_empty());
}

#[tokio::test]
async fn a_person_has_only_so_many_programs() {
    let home = Home::open().await;
    let named = |at: usize| {
        let mut args = shell();
        args["program"] = format!("p{at}").into();
        args
    };
    for at in 0..32 {
        home.creates(&named(at)).await.unwrap();
    }
    let no = home.creates(&named(32)).await.unwrap_err();
    assert_eq!(refused(&no), (Class::Conflict, "program_limit"));
    assert_eq!(home.lists().await.len(), 32);
}

/// What a program may do no more is taken away though it was given nothing of
/// anybody's vault, and is counted once in the change that does.
#[tokio::test]
async fn a_change_that_leaves_a_program_less_is_counted() {
    let home = Home::open().await;
    home.creates(&shell()).await.unwrap();
    let count = async || home.sanctum.store().mark().await.unwrap().authority_rev;
    let (kept, scratch) = (
        json!({ "kept": { "megabytes": 64 } }),
        json!({ "scratch": {} }),
    );
    for (seen, (what, command, folder, hosts, takes)) in (1..).zip([
        ("nothing", "the-shell", &kept, None, false),
        (
            "hosts",
            "the-shell",
            &kept,
            Some(vec!["a.example", "b.example"]),
            true,
        ),
        ("a host", "the-shell", &kept, Some(vec!["a.example"]), true),
        ("no host", "the-shell", &kept, None, false),
        ("what it ran", "another", &kept, None, true),
        ("its folder", "another", &scratch, None, true),
        ("no folder", "another", &kept, None, false),
    ]) {
        let mut args = json!({
            "program": "shell", "seen": seen, "command": command, "folder": folder,
        });
        if let Some(hosts) = hosts {
            args["hosts"] = json!(hosts);
        }
        let counted = count().await;
        home.update(raw(&args)).await.unwrap();
        assert_eq!(count().await, counted + u64::from(takes), "{what}");
    }
}

/// Asked again under its key it is answered as it was, and done once.
#[tokio::test]
async fn what_was_made_under_a_key_is_answered_as_it_was() {
    let home = Home::open().await;
    let made = home.create(keyed("k1", &shell())).await.unwrap();
    assert_eq!(home.create(keyed("k1", &shell())).await.unwrap(), made);
    let changes = json!({ "program": "shell", "seen": 1, "command": "other",
        "folder": { "scratch": {} } });
    let changed = home.update(keyed("k2", &changes)).await.unwrap();
    assert_eq!(home.update(keyed("k2", &changes)).await.unwrap(), changed);
    assert_eq!(home.lists().await[0]["revision"], 2);
    // The row says no more what the first call made.
    let gone = home.create(keyed("k1", &shell())).await.unwrap_err();
    assert_eq!(gone.class(), Class::Uncertain);
}

/// What ran of a program ends as it is changed, and the next is the program
/// it is now, in the folder it kept.
#[tokio::test]
async fn a_program_that_is_changed_ends_what_runs_of_it() {
    let home = Home::open().await;
    for command in ["the-shell", "another"] {
        home.backends.plays(command, || echoes);
    }
    home.creates(&shell()).await.unwrap();
    let speaks = home.speaks();
    let session = home.opens("shell").await.unwrap();
    let mut shown = home.watches("shell", session, None).await.unwrap();
    assert_eq!(shows(&mut shown).await, "$ ");
    let before = home.backends.running().remove(0).1;
    let changes = json!({ "program": "shell", "seen": 1, "command": "another",
        "folder": { "kept": { "megabytes": 128 } } });
    home.update(raw(&changes)).await.unwrap();
    assert_eq!(shows(&mut shown).await, "ended: The program was changed.");
    let no = home.types("shell", session, "x").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Conflict, "session_ended"));
    home.backends.until_running(0).await;

    home.opens("shell").await.unwrap();
    let after = home.backends.running().remove(0).1;
    assert_eq!(
        (&*before.command, &*after.command),
        ("the-shell", "another")
    );
    assert_eq!(before.of.epoch + 1, after.of.epoch);
    assert_eq!(before.process.home_id, after.process.home_id);
    speaks.cancel();
}

/// Its folder goes once nothing keeps it, however long the service takes to
/// say so.
#[tokio::test]
async fn a_program_s_folder_is_removed_once_the_program_is() {
    let home = Home::open().await;
    home.creates(&shell()).await.unwrap();
    let other = json!({ "program": "other", "way": "terminal", "command": "x",
        "folder": { "kept": { "megabytes": 1 } } });
    home.creates(&other).await.unwrap();
    for name in ["shell", "other"] {
        home.opens(name).await.unwrap();
    }
    let speaks = home.speaks();
    home.backends.loses(Operation::RetireHome);
    home.deletes("shell").await.unwrap();
    // The program that is left keeps its own.
    let [(_, start)] = <[_; 1]>::try_from(home.backends.until_running(1).await).unwrap();
    let kept = start.process.home_id.unwrap();
    home.until_folders(&[&kept]).await;
    // One that keeps none any more leaves the folder it had.
    let changes =
        json!({ "program": "other", "seen": 2, "command": "x", "folder": { "scratch": {} } });
    home.update(raw(&changes)).await.unwrap();
    home.until_folders(&[]).await;
    speaks.cancel();
}

/// A folder that is emptied is another one: what ran in it ends, what comes
/// next finds it empty, and what was in it goes at the service. The program is
/// as it was, and its person signs for nothing. It is the folder they looked at
/// and no other that is emptied, however often that is said.
#[tokio::test]
async fn a_program_s_folder_is_emptied_and_the_program_goes_on() {
    let home = Home::open().await;
    home.backends.plays("the-shell", || echoes);
    home.creates(&shell()).await.unwrap();
    let speaks = home.speaks();
    let full = async || home.keeps("shell").await.unwrap()["folder"]["bytes"].take();
    assert_eq!(full().await, Value::Null, "nothing of it runs");
    let session = home.opens("shell").await.unwrap();
    let mut shown = home.watches("shell", session, None).await.unwrap();
    assert_eq!(shows(&mut shown).await, "$ ");
    let folder = || home.backends.running().remove(0).1.process.home_id.unwrap();
    let had = folder();
    home.backends.measures(&had, 7_000_000);
    assert_eq!(full().await, 7_000_000);

    let was = home.inspects("shell").await.unwrap();
    // What it had is still to be let go of, and none of it is said of the next.
    home.backends.holds(Operation::Release);
    home.empties("shell", &had).await.unwrap();
    assert_eq!(full().await, Value::Null);
    home.backends.lets_go(Operation::Release);
    assert_eq!(
        shows(&mut shown).await,
        "ended: The program's folder was emptied."
    );
    assert_eq!(home.inspects("shell").await.unwrap(), was);
    home.backends.until_running(0).await;
    home.opens("shell").await.unwrap();
    let has = folder();
    assert_ne!(has, had);
    home.until_folders(&[&has]).await;
    assert_eq!(full().await, Value::Null);
    let no = home.empties("shell", &had).await.unwrap_err();
    assert_eq!(refused(&no), (Class::Conflict, "program_folder_changed"));
    assert_eq!(folder(), has, "what runs in it goes on");
    speaks.cancel();

    let bare = json!({ "program": "bare", "way": "terminal", "command": "x",
        "folder": { "scratch": {} } });
    home.creates(&bare).await.unwrap();
    let why = (Class::Conflict, "program_keeps_no_folder");
    assert_eq!(refused(&home.empties("bare", &has).await.unwrap_err()), why);
    assert_eq!(refused(&home.keeps("bare").await.unwrap_err()), why);
}

/// A removal only takes away, and so does emptying a folder: each is done
/// though the home takes on nothing.
#[tokio::test]
async fn a_program_and_its_folder_are_removed_though_the_disk_is_nearly_full() {
    let home = Home::open().await;
    home.creates(&shell()).await.unwrap();
    let keeps = async || home.keeps("shell").await.unwrap()["folder"]["folder"].take();
    home.clock.leave_free(0);
    arca::testkit::look_at_disk(home.sanctum.store());
    let mut second = shell();
    second["program"] = "second".into();
    assert_eq!(
        home.creates(&second).await.unwrap_err().class(),
        Class::Unavailable
    );
    let had = keeps().await;
    let emptied = home.empties("shell", had.as_str().unwrap()).await;
    emptied.unwrap();
    assert_ne!(keeps().await, had);
    home.deletes("shell").await.unwrap();
    assert!(home.lists().await.is_empty());
}

// --- With the Gate a home has ---

/// Where the credential of these tests goes.
pub(super) fn destination() -> Destination {
    Destination {
        hosts: vec![HostPattern::parse("api.example").unwrap()],
        scheme: Scheme::Https,
        port: 443,
        methods: vec![Method::Get, Method::Post],
        paths: Vec::new(),
    }
}

/// The key `number` of somebody's vault, which code may read.
fn readable(number: u8) -> VaultEntry {
    VaultEntry {
        entry: EntryId::mint(1, [number; 10]),
        revision: 1,
        name: format!("Key {number}"),
        destination: destination(),
        placement: Some(Placement::declared("x-api-key: {}")),
        disclosable: true,
        live: true,
        entered: 1,
        expires_at: None,
    }
}

impl Home {
    /// Has its person keep the key `number`, and answers it.
    async fn keeps_a_key(&self, number: u8) -> EntryId {
        let kept = readable(number);
        let entry = kept.entry;
        store(&self.sanctum, self.me, CredentialKind::ApiKey, kept).await;
        entry
    }

    /// Signs for `call`, which is refused until it was, and has it made.
    pub(super) async fn signs_for(&self, args: &Value, seen: bool) -> Value {
        let asks = async |raw: RawCall| {
            if seen {
                self.update(raw).await
            } else {
                self.create(raw).await
            }
        };
        let card = asks(raw(args)).await.unwrap_err().card().unwrap();
        signs(&self.sanctum, &self.who, card).await;
        let signed = RawCall {
            confirmation: Some(card),
            ..raw(args)
        };
        asks(signed).await.unwrap()
    }
}

/// A change replaces the whole of a program, so what it begins from says the
/// whole of it: sent back as it was said, it takes and gives nothing.
#[tokio::test]
async fn a_program_said_back_as_it_was_inspected_stays_as_it_is() {
    let home = Home::open().await;
    let entry = EntryId::mint(1, [1; 10]);
    let bare = json!({
        "program": "bare", "way": "terminal", "command": "bash", "environment": [], "keys": [],
        "folder": { "scratch": {} },
    });
    let full = json!({
        "program": "full", "way": "brain", "command": "cyfr-claude-code claude",
        "environment": [
            { "name": "TZ", "is": { "text": "UTC" } },
            { "name": "TOKEN", "is": { "credential": { "entry": entry, "field": "token" } } },
        ],
        "keys": [{ "provider": "anthropic", "url": "https://api.anthropic.com", "entry": entry }],
        "folder": { "kept": { "megabytes": 64 } }, "hosts": ["api.example"],
    });
    // Each change, of whichever program, is at a revision of its own.
    for (mut args, revision) in [(bare, 1), (full, 3)] {
        home.creates(&args).await.unwrap();
        let name = args["program"].as_str().unwrap().to_owned();
        args["revision"] = json!(revision);
        let inspected = home.inspects(&name).await.unwrap();
        assert_eq!(inspected, json!({ "program": args }));

        let mut again = inspected["program"].clone();
        let whole = again.as_object_mut().unwrap();
        let seen = whole.remove("revision").unwrap();
        whole.remove("way");
        whole.insert("seen".to_owned(), seen);
        home.update(raw(&again)).await.unwrap();
        args["revision"] = json!(revision + 1);
        let inspected = home.inspects(&name).await.unwrap();
        assert_eq!(inspected, json!({ "program": args }));
    }
    let no = home.inspects("none").await.unwrap_err();
    assert_eq!(refused(&no), (Class::NotFound, "program_not_found"));
}

impl Home {
    /// What the card of `args` says first, before what its other arguments
    /// say, each by its label.
    async fn shows_first(&self, args: &Value) -> Vec<(String, String)> {
        let asked = match args.get("seen") {
            Some(_) => self.update(raw(args)).await,
            None => self.create(raw(args)).await,
        };
        let card = asked.unwrap_err().card();
        let card = card.unwrap_or_else(|| panic!("no card asks for {args}"));
        let facts = raised(&self.sanctum, &self.who, card).await.facts;
        let first = facts.into_iter().take_while(|fact| fact.label != "Name");
        first.map(|fact| (fact.label, fact.value)).collect()
    }
}

/// Whoever signs for a program is told of a key that may not go with all that the
/// program asks, and of one that may nothing is said.
#[tokio::test]
async fn a_program_s_card_says_what_a_key_is_only_good_for() {
    let label = "Key that can't make every request";
    for (paths, says) in [
        (vec![], None),
        (
            vec!["/v1/messages", "/v1/files"],
            Some(
                "Use “Key 7” at api.example, only for requests to \
                 /v1/messages and /v1/messages/count_tokens",
            ),
        ),
    ] {
        let home = Home::live().await;
        let mut kept = readable(7);
        let paths = paths.into_iter().map(|it| PathPrefix::parse(it).unwrap());
        kept.destination.paths = paths.collect();
        let entry = kept.entry;
        store(&home.sanctum, home.me, CredentialKind::ApiKey, kept).await;
        let args = json!({
            "program": "claude", "way": "brain", "command": "cyfr-claude-code claude",
            "environment": [], "folder": { "scratch": {} }, "hosts": ["a.example"],
            "keys": [{ "provider": "anthropic", "entry": entry, "url": "https://api.example" }],
        });
        let shown = home.shows_first(&args).await;
        let said = shown.iter().find(|(it, _)| it == label);
        assert_eq!(said.map(|(_, value)| &**value), says);
        // What its person signed for is what is kept of it.
        home.signs_for(&args, false).await;
        // Another key in its place is for what the program asks by then.
        for (paths, label) in [
            (json!([]), "Keeps working with the new one"),
            (json!(["/v1/messages/count_tokens", "/v1/models"]), STOPS),
        ] {
            let put = json!({
                "entry": entry, "revision": 2, "name": "Key 7", "kind": "api_key",
                "disclosable": true, "placement": "x-api-key: {}",
                "destination": {
                    "hosts": ["api.example"], "scheme": "https", "port": 443,
                    "methods": ["GET", "POST"], "paths": paths,
                },
                "sealed": {
                    "kid": "intake-1", "enc": "e".repeat(87), "ciphertext": "c".repeat(40)
                },
            });
            let vault = home.sanctum.clone();
            let asked = home.sanctum.gate().answer::<VaultPut>(
                &home.who,
                raw(&put),
                move |call| Box::pin(async move { VaultHandlers::put(&*vault, call).await }),
                unrepeatable,
            );
            let card = asked.await.unwrap_err().card().unwrap();
            let facts = raised(&home.sanctum, &home.who, card).await.facts;
            let its = facts
                .iter()
                .find(|it| it.value.contains("Program claude: "));
            assert_eq!(its.map(|it| &*it.label), Some(label), "{facts:?}");
        }
    }
}

const STOPS: &str = "Stops until you set it up again";

/// Whoever signs for a program is told what it runs and where it may reach,
/// also where they named no host, and of a change what is new, before all that
/// was there, and how each part of it was.
#[tokio::test]
async fn a_card_says_what_a_change_of_a_program_adds_and_how_it_was() {
    let home = Home::live().await;
    let facts = |said: &[(&str, &str)]| -> Vec<(String, String)> {
        let owned = |(label, said): &(&str, &str)| ((*label).to_owned(), (*said).to_owned());
        said.iter().map(owned).collect()
    };
    const EVERY: (&str, &str) = ("Can connect to", "Every public host");
    const RUNS: (&str, &str) = ("Command", "the-shell");
    const NO_VARIABLE: (&str, &str) = ("Environment variables", "None");
    const NO_KEY: (&str, &str) = ("Provider keys", "None");
    const KEPT: (&str, &str) = ("Folder", "Kept, up to 64 megabytes");
    let bare = [RUNS, NO_VARIABLE, NO_KEY, EVERY, KEPT];
    assert_eq!(home.shows_first(&shell()).await, facts(&bare));
    let mut named = shell();
    named["hosts"] = json!(["a.example"]);
    named["environment"] = json!([{ "name": "TZ", "is": { "text": "UTC" } }]);
    let zone = r#"TZ: "UTC""#;
    let whole = [
        RUNS,
        ("Environment variables", zone),
        NO_KEY,
        ("Can connect to", "a.example"),
        KEPT,
    ];
    assert_eq!(home.shows_first(&named).await, facts(&whole));
    home.signs_for(&named, false).await;

    let was = home.inspects("shell").await.unwrap()["program"].clone();
    let entry = home.keeps_a_key(1).await;
    let key = format!("KEY: credential “Key 1” ({entry})");
    let given = json!([
        named["environment"][0],
        { "name": "KEY", "is": { "credential": { "entry": entry } } }
    ]);
    let changes: Vec<(Value, Vec<(&str, &str)>)> = vec![
        (json!({}), whole.to_vec()),
        (
            json!({ "hosts": ["b.example", "a.example"] }),
            vec![
                ("Can now connect to", "b.example"),
                RUNS,
                whole[1],
                NO_KEY,
                whole[3],
                KEPT,
                ("Until now", "Can connect to: a.example"),
            ],
        ),
        (
            json!({ "hosts": null }),
            vec![
                ("Can now connect to", "Every public host"),
                RUNS,
                whole[1],
                NO_KEY,
                KEPT,
                ("Until now", "Can connect to: a.example"),
            ],
        ),
        (
            json!({ "command": "sh", "environment": given }),
            vec![
                ("New command", "sh"),
                ("New environment variables", &key),
                whole[1],
                NO_KEY,
                whole[3],
                KEPT,
                ("Until now", r#"Command: "the-shell""#),
            ],
        ),
        (
            json!({ "environment": [], "folder": { "kept": { "megabytes": 9 } } }),
            vec![
                ("Folder", "Kept, up to 9 megabytes"),
                RUNS,
                NO_VARIABLE,
                NO_KEY,
                whole[3],
                (
                    "Until now",
                    "Also had the environment variables: TZ; Folder: 64 megabytes kept",
                ),
            ],
        ),
        // What goes with the folder is said before it does.
        (
            json!({ "folder": { "scratch": {} } }),
            vec![
                (
                    "Folder",
                    "None from now on. The folder it has is deleted with everything in it, also what it installed and its sign-in.",
                ),
                RUNS,
                whole[1],
                NO_KEY,
                whole[3],
                ("Until now", "Folder: 64 megabytes kept"),
            ],
        ),
    ];
    for (members, said) in changes {
        let mut args = json!({
            "program": "shell", "seen": 1, "command": was["command"],
            "environment": was["environment"], "folder": was["folder"], "hosts": was["hosts"],
        });
        for (name, value) in members.as_object().unwrap() {
            args[name] = value.clone();
        }
        if args["hosts"].is_null() {
            args.as_object_mut().unwrap().remove("hosts");
        }
        assert_eq!(home.shows_first(&args).await, facts(&said), "{args}");
    }
}

/// What stands behind a name that stays is told apart from what stood there:
/// where a key is sent, and which credential or text a variable holds. A
/// credential its person changed since is given again, under whatever name,
/// and that too stands before what stays.
#[tokio::test]
async fn a_card_says_what_stood_behind_a_name_and_what_is_given_again() {
    let home = Home::live().await;
    let [one, model, other] = [1, 2, 3].map(|n: u8| EntryId::mint(1, [n; 10]));
    let kinds = [
        (CredentialKind::Bundle, None),
        (CredentialKind::ApiKey, Some("x-api-key: {}")),
        (CredentialKind::Bundle, None),
    ];
    for (entry, (kind, placed)) in [one, model, other].into_iter().zip(kinds) {
        let entry = VaultEntry {
            entry,
            revision: 1,
            name: format!("Its {entry}"),
            destination: destination(),
            placement: placed.map(Placement::declared),
            disclosable: true,
            live: true,
            entered: 1,
            expires_at: None,
        };
        store(&home.sanctum, home.me, kind, entry).await;
    }
    let holds = |name: &str, entry: EntryId| json!({ "name": name, "is": { "credential": { "entry": entry, "field": "a; b" } } });
    let zone = |of: &str| json!({ "name": "TZ", "is": { "text": of } });
    let key =
        |entry: EntryId, url: &str| json!({ "provider": "anthropic", "entry": entry, "url": url });
    let (near, far) = ("https://api.example", "https://api.example/v1");
    let of = |environment: Value, keys: Value| {
        json!({
            "program": "claude", "command": "cyfr-claude-code claude", "environment": environment,
            "keys": keys, "folder": { "scratch": {} }, "hosts": ["a.example"],
        })
    };
    let mut made = of(
        json!([zone("UTC"), holds("TOKEN", one)]),
        json!([key(model, near)]),
    );
    made["way"] = "brain".into();
    home.signs_for(&made, false).await;
    let shows = async |environment: Value, keys: Value| {
        let mut args = of(environment, keys);
        args["seen"] = 1.into();
        home.shows_first(&args).await
    };
    let called = |entry: EntryId| format!("credential “Its {entry}” ({entry})");
    let of_its = |it: &Value| called(EntryId::parse(it["entry"].as_str().unwrap()).unwrap());
    let variable = |it: Value| {
        let (name, is) = (it["name"].as_str().unwrap(), &it["is"]);
        match is.get("credential") {
            None => format!("{name}: {}", is["text"]),
            Some(shown) => format!("{name}: field \"a; b\" of {}", of_its(shown)),
        }
    };
    let goes = |it: Value| {
        let url = it["url"].as_str().unwrap();
        format!("Anthropic: {}, sent to {url}", of_its(&it))
    };
    let (ones, models) = (called(one), called(model));
    let fact = |label: &str, value: String| (label.to_owned(), value);
    let runs = fact("Command", "cyfr-claude-code claude".to_owned());
    let reach = fact("Can connect to", "a.example".to_owned());
    let folder = fact(
        "Folder",
        "None: what it writes is deleted as each session ends".to_owned(),
    );

    let (moved, renewed) = (key(model, far), holds("TOKEN", other));
    let shown = shows(json!([zone("CET"), renewed]), json!([moved])).await;
    let new = format!("{}, {}", variable(zone("CET")), variable(renewed.clone()));
    let was = format!(
        r#"TZ: "UTC"; TOKEN: {ones}, its field "a; b"; The key for Anthropic: {models}, sent to {near}"#
    );
    let expected = [
        fact("New environment variables", new),
        fact("New provider keys", goes(moved.clone())),
        runs.clone(),
        reach.clone(),
        folder.clone(),
        fact("Until now", was),
    ];
    assert_eq!(shown, expected);

    for changed in [one, model] {
        enters_anew(&home.sanctum, changed).await;
    }
    let renamed = holds("API_TOKEN", one);
    let new = holds("OTHER", other);
    let shown = shows(json!([zone("UTC"), renamed, new]), json!([moved])).await;
    let again = "Environment variables given again, after you took them back or changed them";
    let expected = [
        fact("New environment variables", variable(new.clone())),
        fact(again, variable(renamed.clone())),
        fact(
            "Provider keys given again, after you took them back or changed them",
            goes(moved.clone()),
        ),
        runs.clone(),
        fact("Environment variables", variable(zone("UTC"))),
        reach.clone(),
        folder.clone(),
        fact(
            "Until now",
            format!(
                "Also had the environment variables: TOKEN; The key for Anthropic: {models}, sent to {near}"
            ),
        ),
    ];
    assert_eq!(shown, expected);

    // One that is left out is given to nobody.
    let shown = shows(json!([zone("UTC")]), json!([])).await;
    let expected = [
        runs,
        fact("Environment variables", variable(zone("UTC"))),
        fact("Provider keys", "None".to_owned()),
        reach,
        folder,
        fact(
            "Until now",
            "Also had the environment variables: TOKEN; Also had a key for: Anthropic".to_owned(),
        ),
    ];
    assert_eq!(shown, expected);
}

/// Nobody is asked to sign for a program that would be refused once they had.
#[tokio::test]
async fn nobody_signs_for_a_program_that_cannot_be_run() {
    let home = Home::live().await;
    let mut wrong = shell();
    wrong["hosts"] = json!(["https://a.example"]);
    let no = home.creates(&wrong).await.unwrap_err();
    assert_eq!(refused(&no), (Class::InvalidArgument, "program_hosts"));
    home.signs_for(&shell(), false).await;
    let of = |seen: u64, command: &str| {
        json!({ "program": "shell", "seen": seen, "command": command,
            "folder": { "scratch": {} } })
    };
    let late = home.update(raw(&of(2, "sh"))).await.unwrap_err();
    assert_eq!(refused(&late), (Class::Conflict, "program_changed"));
    let wrong = home.update(raw(&of(1, "run vault:key"))).await.unwrap_err();
    assert_eq!(
        refused(&wrong),
        (Class::InvalidArgument, "program_command_credential")
    );
}

/// What a program cannot be given is said as it is named, added or changed,
/// and nobody signs for it first: in its environment one that code may read,
/// and for a provider one that is sent there as that reads it.
#[tokio::test]
async fn a_program_with_a_credential_that_does_not_fit_is_refused_before_anybody_signs() {
    let home = Home::live().await;
    let other = neighbour(&home.sanctum, 1).await;
    let ended = VaultEntry {
        live: false,
        ..readable(2)
    };
    let unread = VaultEntry {
        disclosable: false,
        ..readable(3)
    };
    let elsewhere = VaultEntry {
        placement: Some(Placement::declared("authorization: Bearer {}")),
        ..readable(6)
    };
    let bundle = readable(7);
    let key = CredentialKind::ApiKey;
    for (whose, kind, kept) in [
        (home.me, CredentialKind::Bundle, bundle.clone()),
        (home.me, key, readable(1)),
        (home.me, key, ended),
        (home.me, key, unread),
        (other, key, readable(4)),
        (home.me, CredentialKind::Chat, readable(5)),
        (home.me, key, elsewhere),
    ] {
        store(&home.sanctum, whose, kind, kept).await;
    }
    let shows = |number: u8| {
        let shown = json!({ "entry": EntryId::mint(1, [number; 10]) });
        json!({ "environment": [{ "name": "TOKEN", "is": { "credential": shown } }] })
    };
    let asks = |number: u8, url: &str| {
        let entry = EntryId::mint(1, [number; 10]);
        json!({ "keys": [{ "provider": "anthropic", "url": url, "entry": entry }] })
    };
    let there = "https://api.example";
    let with = |given: &Value| {
        let mut args = json!({ "program": "claude", "command": "cyfr-claude-code claude",
            "folder": { "scratch": {} } });
        let given = given.as_object().unwrap().clone();
        args.as_object_mut().unwrap().extend(given);
        args
    };
    let adds = |name: &str, given: &Value| {
        let mut args = with(given);
        (args["program"], args["way"]) = (name.into(), "brain".into());
        args
    };
    home.signs_for(&adds("claude", &json!({})), false).await;
    let bundled = json!({ "entry": bundle.entry });
    let of_bundle = |shown: &Value| json!({ "environment": [{ "name": "TOKEN", "is": { "credential": shown } }] });
    // Number 9 is nobody's.
    let hidden = [2, 3, 4, 5, 9].map(|number| (shows(number), "no_credential_fits"));
    let unsent = [2, 4, 5, 9].map(|number| (asks(number, there), "no_credential_fits"));
    let elsewhere = [
        (asks(1, "https://else.example"), "no_credential_fits"),
        (asks(6, there), "credential_placed_elsewhere"),
        (asks(1, "https://localhost"), "program_key_address_refused"),
        // Which of its secrets a program is given is said, or none is.
        (of_bundle(&bundled), "credential_field_unsaid"),
        (
            of_bundle(&json!({ "entry": EntryId::mint(1, [1; 10]), "field": "token" })),
            "credential_field_unknown",
        ),
    ];
    for (given, expected) in hidden.into_iter().chain(unsent).chain(elsewhere) {
        let no = home.creates(&adds("other", &given)).await.unwrap_err();
        assert_eq!(refused(&no).1, expected, "{given}");
        let mut changed = with(&given);
        changed["seen"] = 1.into();
        let no = home.update(raw(&changed)).await.unwrap_err();
        assert_eq!(refused(&no).1, expected, "{given}");
    }
    // What fits is asked about: of a bundle one that is named, whatever it is
    // called.
    let mut named = bundled;
    named["field"] = "value".into();
    let fits = [
        shows(1),
        shows(6),
        asks(1, there),
        asks(3, there),
        of_bundle(&named),
    ];
    for given in fits {
        let asked = home.creates(&adds("other", &given)).await.unwrap_err();
        assert!(asked.card().is_some(), "{given}");
    }
}

/// A name that is taken and a program too many are said before anybody signs.
#[tokio::test]
async fn nobody_signs_for_a_program_there_is_no_place_for() {
    let home = Home::live().await;
    let named = |at: usize| {
        let mut args = shell();
        args["program"] = format!("p{at}").into();
        args
    };
    home.signs_for(&named(0), false).await;
    let no = home.creates(&named(0)).await.unwrap_err();
    assert_eq!(refused(&no), (Class::Conflict, "program_exists"));
    for at in 1..32 {
        home.signs_for(&named(at), false).await;
    }
    let no = home.creates(&named(32)).await.unwrap_err();
    assert_eq!(refused(&no), (Class::Conflict, "program_limit"));
}

/// However much a program is given and may reach, and might before, its card
/// has room for what is new and wider beside it.
#[tokio::test]
async fn the_longest_change_of_a_program_is_shown_whole() {
    let home = Home::live().await;
    let hosts = |letter: &str| -> Vec<String> {
        let label = letter.repeat(60);
        let long = format!("{label}.{label}.{label}.{label}");
        (10..22).map(|n| format!("{n}.{long}.ex")).collect()
    };
    let texts = [
        "NODE_ENV",
        "LOG_LEVEL",
        "TZ",
        "LANG",
        "LC_ALL",
        "NO_COLOR",
        "DEBUG",
    ];
    let texts = |letter: &str| {
        texts.map(|name| json!({ "name": name, "is": { "text": letter.repeat(400) } }))
    };
    let mut made = shell();
    made["environment"] = json!(texts("s"));
    made["hosts"] = json!(hosts("a"));
    home.signs_for(&made, false).await;
    for number in 10..17 {
        let kept = VaultEntry {
            placement: None,
            ..readable(number)
        };
        store(&home.sanctum, home.me, CredentialKind::Bundle, kept).await;
    }
    let shown = (10..17).map(|n: u8| {
        let shown = json!({ "entry": EntryId::mint(1, [n; 10]), "field": "f".repeat(64) });
        json!({ "name": format!("N{n}{}", "N".repeat(61)), "is": { "credential": shown } })
    });
    let environment: Vec<Value> = texts("t").into_iter().chain(shown).collect();
    let args = json!({
        "program": "shell", "seen": 1, "command": "c".repeat(512), "environment": environment,
        "folder": { "kept": { "megabytes": 2_048 } }, "hosts": hosts("b"),
    });
    let facts = home.shows_first(&args).await;
    let whole = |label: &str| facts.iter().filter(|(of, _)| of == label).count();
    assert_eq!(whole("New environment variables"), environment.len());
    assert_eq!(whole("Can now connect to"), 12);
    // With its command, that it has no key, its folder and its name that is 30.
    assert_eq!(whole("Until now"), 2);
}

/// A program that was signed for once can be signed for as it is once more,
/// though every credential of it was changed since.
#[tokio::test]
async fn what_fits_a_card_once_fits_it_as_it_is_given_again() {
    let home = Home::live().await;
    let ids: Vec<_> = (10..19).map(|n: u8| EntryId::mint(1, [n; 10])).collect();
    for entry in &ids {
        let entry = VaultEntry {
            entry: *entry,
            revision: 1,
            name: format!("Key {entry}"),
            destination: destination(),
            placement: Some(Placement::declared("authorization: Bearer {}")),
            disclosable: true,
            live: true,
            entered: 1,
            expires_at: None,
        };
        store(&home.sanctum, home.me, CredentialKind::ApiKey, entry).await;
    }
    let shown = ids.iter().enumerate().map(|(n, entry)| {
        json!({ "name": format!("N{n}{}", "N".repeat(62)), "is": { "credential": { "entry": entry } } })
    });
    let hosts: Vec<_> = (10..22)
        .map(|n| format!("{n}.{}.example", "h".repeat(40)))
        .collect();
    let mut args = json!({
        "program": "shell", "way": "terminal", "command": "sh",
        "environment": shown.collect::<Vec<_>>(), "folder": { "scratch": {} }, "hosts": hosts,
    });
    home.signs_for(&args, false).await;
    for entry in ids {
        enters_anew(&home.sanctum, entry).await;
    }
    args.as_object_mut().unwrap().remove("way");
    args["seen"] = 1.into();
    let facts = home.shows_first(&args).await;
    let again = facts
        .iter()
        .filter(|(label, _)| label.starts_with("Environment variables given again"));
    assert_eq!(again.count(), 9);
    home.signs_for(&args, true).await;
}

/// With the Gate a home has: a program is given the credential its person
/// signed for with it, by the definition they signed for and by no other,
/// and none once they changed it, took it back or removed it.
#[tokio::test]
async fn a_program_is_given_what_its_person_signed_for_and_nothing_since() {
    let home = Home::live().await;
    let entry = VaultEntry {
        entry: EntryId::mint(1, [1; 10]),
        revision: 1,
        name: "GitHub".to_owned(),
        destination: destination(),
        placement: Some(Placement::declared("authorization: Bearer {}")),
        disclosable: true,
        live: true,
        entered: 1,
        expires_at: None,
    };
    let key = entry.entry;
    store(&home.sanctum, home.me, CredentialKind::ApiKey, entry).await;
    let of = |command: &str| {
        json!({
            "program": "github", "way": "terminal", "command": command,
            "environment": [{ "name": "TOKEN", "is": { "credential": { "entry": key } } }],
            "folder": { "scratch": {} },
        })
    };
    home.signs_for(&of("first"), false).await;
    assert_eq!(answers_kept(&home.sanctum, home.me).await, 1);
    home.opens("github").await.unwrap();
    let start: Start = home.backends.running().remove(0).1;
    assert_eq!(start.environment["TOKEN"], teller::secret(1));
    // It was shown to this version of the program, and that is written down.
    let to = sanctum::Reader::Session(prima::teller::SessionOwner {
        athanor: athanor_kept(&home.sanctum, home.me).await,
        server: start.of.owner.server.clone(),
        generation: start.of.generation,
        epoch: start.of.epoch,
        boot: home.backends.boot(),
    });
    assert_eq!(
        sanctum::testing::disclosed(&home.sanctum, to).await.len(),
        1
    );

    // As it is changed they sign for it anew, and what they signed for
    // before gives nothing any more.
    let mut changed = of("second");
    changed.as_object_mut().unwrap().remove("way");
    changed["seen"] = 1.into();
    // What is entered in the credential's place since is another, and is given
    // by no card of before.
    let asks = async |call: RawCall| home.update(call).await.unwrap_err().card().unwrap();
    let before = asks(raw(&changed)).await;
    signs(&home.sanctum, &home.who, before).await;
    enters_anew(&home.sanctum, key).await;
    let signed = RawCall {
        confirmation: Some(before),
        ..raw(&changed)
    };
    let another = asks(signed).await;
    assert_ne!(another, before);
    let facts = raised(&home.sanctum, &home.who, another).await.facts;
    let again = facts
        .iter()
        .find(|fact| fact.label.starts_with("Environment variables given again"));
    let token = format!("TOKEN: credential “GitHub” ({key})");
    assert_eq!(again.map(|fact| &fact.value), Some(&token));
    home.signs_for(&changed, true).await;
    assert_eq!(answers_kept(&home.sanctum, home.me).await, 1);
    home.opens("github").await.unwrap();

    // The credential ended, once its person had signed for a change: the
    // program is not run without it.
    changed["seen"] = 2.into();
    let before = asks(raw(&changed)).await;
    signs(&home.sanctum, &home.who, before).await;
    revokes(&home.sanctum, key).await;
    let signed = RawCall {
        confirmation: Some(before),
        ..raw(&changed)
    };
    let no = home.update(signed).await.unwrap_err();
    assert_eq!(refused(&no), (Class::NotFound, "no_credential_fits"));
    home.deletes("github").await.unwrap();
    assert_eq!(answers_kept(&home.sanctum, home.me).await, 0);
}

/// What a person signed for is one program by its name, and each credential
/// with the field of it that is shown beside it, as it is made and as it is
/// changed. Nothing else is given by that signature.
#[tokio::test]
async fn a_signature_is_for_one_program_and_for_each_field_it_shows() {
    let home = Home::live().await;
    let key = EntryId::mint(1, [1; 10]);
    let entry = VaultEntry {
        entry: key,
        revision: 1,
        name: "Database".to_owned(),
        destination: destination(),
        placement: Some(Placement::declared("authorization: Bearer {}")),
        disclosable: true,
        live: true,
        entered: 1,
        expires_at: None,
    };
    store(&home.sanctum, home.me, CredentialKind::Bundle, entry).await;
    let of = |name: &str, field: Option<&str>| {
        let mut credential = json!({ "entry": key });
        if let Some(field) = field {
            credential["field"] = field.into();
        }
        json!({
            "program": name, "way": "terminal", "command": "psql",
            "environment": [{ "name": "PGPASSWORD", "is": { "credential": credential } }],
            "folder": { "scratch": {} },
        })
    };
    let signs = async |raw: RawCall, seen: bool| {
        let asked = if seen {
            home.update(raw).await
        } else {
            home.create(raw).await
        };
        let card = asked.unwrap_err().card().unwrap();
        signs(&home.sanctum, &home.who, card).await;
        card
    };
    let with = |card, args: &Value| RawCall {
        confirmation: Some(card),
        ..raw(args)
    };
    let password = of("reports", Some("password"));
    let card = signs(raw(&password), false).await;
    // The same signature makes no other program, and shows no other field.
    for other in [of("exports", Some("password")), of("reports", Some("user"))] {
        let no = home.create(with(card, &other)).await.unwrap_err();
        assert_ne!(no.class(), Class::Internal, "{no}");
    }
    assert!(home.lists().await.is_empty());
    assert_eq!(answers_kept(&home.sanctum, home.me).await, 0);
    let card = signs(raw(&password), false).await;
    home.create(with(card, &password)).await.unwrap();
    assert_eq!(answers_kept(&home.sanctum, home.me).await, 1);
    // A change is signed for as the whole of what is given from then on.
    let mut changed = of("reports", Some("user"));
    changed.as_object_mut().unwrap().remove("way");
    changed["seen"] = 1.into();
    let card = signs(raw(&changed), true).await;
    home.update(with(card, &changed)).await.unwrap();
    assert_eq!(answers_kept(&home.sanctum, home.me).await, 1);
}

/// A credential that ended since is given to nobody, and whoever opens the
/// program is told to confirm it again.
#[tokio::test]
async fn a_program_whose_credential_ended_is_not_run() {
    let home = Home::live().await;
    let key = EntryId::mint(1, [1; 10]);
    let entry = VaultEntry {
        entry: key,
        revision: 1,
        name: "GitHub".to_owned(),
        destination: destination(),
        placement: Some(Placement::declared("authorization: Bearer {}")),
        disclosable: true,
        live: true,
        entered: 1,
        expires_at: None,
    };
    store(&home.sanctum, home.me, CredentialKind::ApiKey, entry).await;
    let args = json!({
        "program": "github", "way": "terminal", "command": "first",
        "environment": [{ "name": "TOKEN", "is": { "credential": { "entry": key } } }],
        "folder": { "scratch": {} },
    });
    home.signs_for(&args, false).await;
    revokes(&home.sanctum, key).await;
    let no = home.opens("github").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Forbidden, "definition_not_confirmed"));
    // Nothing was begun of it.
    let listed = &home.lists().await[0];
    assert_eq!([&listed["sessions"], &listed["ended"]], [&json!([]); 2]);
    assert!(home.backends.running().is_empty());
}

/// A row may say a way that no program can be used. Its home opens and lists it
/// beside the others, as one with no way; nobody opens or changes it, and its
/// person removes it.
#[tokio::test]
async fn a_program_that_can_no_longer_be_used_is_there_to_be_removed() {
    let folder = Folder::new();
    let backends = FakeBackends::serve().await;
    let at = backends.address();
    let home = Home::within(&folder, backends, at.clone()).await;
    let mut web = shell();
    web["program"] = "web".into();
    for program in [&shell(), &web] {
        home.signs_for(program, false).await;
    }
    let backends = home.gives_up().await;
    let was = "UPDATE opus_programs SET way = 'browser' WHERE name = 'web'";
    by_hand(&folder, was);

    let home = Home::within(&folder, backends, at).await;
    home.opus.settle().await.unwrap();
    let [other, unused] = home.lists().await.try_into().unwrap();
    assert_eq!(other["way"], "terminal");
    assert_eq!(
        (&unused["program"], unused.get("way"), &unused["command"]),
        (&json!("web"), None, &json!("the-shell"))
    );
    let no = home.opens("web").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Conflict, "program_no_use"));
    let changed = json!({ "program": "web", "seen": 1, "command": "run",
        "folder": { "scratch": {} } });
    // Nobody is asked to sign for a change of it.
    for no in [home.update(raw(&changed)).await, home.inspects("web").await] {
        let no = no.unwrap_err();
        assert_eq!(refused(&no), (Class::Conflict, "program_no_use"));
    }
    assert_eq!(home.lists().await[1], unused);

    home.deletes("web").await.unwrap();
    let left = home.lists().await;
    assert_eq!(left.len(), 1);
    assert_eq!(left[0]["program"], "shell");
}
