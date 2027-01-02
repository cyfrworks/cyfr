// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person does with the entries they hold.

use std::sync::{Arc, Mutex};

use arca::{Quota, StorageCeiling};
use compendium::ops::entry::{Content, Follows, Kind, Origin};
use compendium::ops::source::Content as Written;
use compendium::ops::{
    EntryActivate, EntryActivateArgs, EntryDeactivate, EntryDeactivateArgs, EntryFork,
    EntryForkAnswer, EntryForkArgs, EntryHandlers, EntryInspect, EntryInspectAnswer,
    EntryInspectArgs, EntryRemove, EntryRemoveArgs, EntrySearch, EntrySearchAnswer,
    EntrySearchArgs, SourceHandlers, SourceWrite, SourceWriteAnswer, SourceWriteArgs,
};
use compendium::ports::Facts;
use compendium::testkit::{FakeBuilds, fill, keeps, seed_folder};
use compendium::{Compendium, Provenance, SHIPPED, Shipped};
use prima::json::Document;
use prima::limits::CapacityCeiling;
use prima::task::BoxFuture;
use prima::{AthanorId, Class, Refusal, RunId};
use sanctum::testing::{Outside, athanor_of, numbered, people, person};
use sanctum::{EntryFacts, RawCall};
use serde_json::json;
use tokio::sync::oneshot::{Receiver, Sender, channel};

use crate::seed::release;
use crate::support::{Home, entry, me};

fn whole(named: &str) -> EntryInspectArgs {
    EntryInspectArgs {
        entry: entry(named),
        after: None,
        digest: None,
        file: None,
        from: None,
        functions: None,
        log: None,
        release: None,
        webhook: None,
    }
}

async fn asks(home: &Home, args: EntryInspectArgs) -> Result<EntryInspectAnswer, Refusal> {
    let call = home.admit::<EntryInspect>(args).await;
    EntryHandlers::inspect(&*home.compendium, call).await
}

async fn inspect(home: &Home, named: &str) -> Result<EntryInspectAnswer, Refusal> {
    asks(home, whole(named)).await
}

async fn remove(home: &Home, named: &str) -> Result<(), Refusal> {
    let args = EntryRemoveArgs {
        entry: entry(named),
    };
    let call = home.admit::<EntryRemove>(args).await;
    EntryHandlers::remove(&*home.compendium, call)
        .await
        .map(drop)
}

async fn fork(home: &Home, from: &str, into: &str) -> Result<EntryForkAnswer, Refusal> {
    let args = EntryForkArgs {
        entry: entry(from),
        into: entry(into),
    };
    let call = home.admit::<EntryFork>(args).await;
    EntryHandlers::fork(&*home.compendium, call).await
}

/// The entries the release fills an athanor with, as a search lists them.
fn shipped_names() -> impl Iterator<Item = String> {
    SHIPPED.iter().map(|it| entry(it).unversioned().to_string())
}

async fn search(home: &Home, text: Option<&str>, kind: Option<Kind>) -> Vec<String> {
    let args = EntrySearchArgs {
        after: None,
        kind,
        text: text.map(str::to_owned),
    };
    let call = home.admit::<EntrySearch>(args).await;
    let answer = EntryHandlers::search(&*home.compendium, call)
        .await
        .unwrap();
    let EntrySearchAnswer::Entries { entries, more } = answer;
    assert!(!more);
    entries.into_iter().map(|it| it.entry.to_string()).collect()
}

/// A reagent of a test's own at `version`, in the athanor of `me`.
async fn holds(home: &Home, name: &str, version: &str, more: &str) {
    let root = release("entries", name, version, more);
    let named = entry(&format!("r:local.{name}:{version}"));
    let shipped = Shipped::read(&root, &named).unwrap();
    fill(&home.compendium, athanor_of(me()), &[shipped])
        .await
        .unwrap();
}

/// What the release fills an athanor with, and a tincture beside it.
async fn with_a_tincture() -> Home {
    let home = Home::filled().await;
    let weather = Shipped::read(&seed_folder(), &entry("t:local.weather-lookup:0.5.0"));
    let filled = home.fill(athanor_of(me()), &[weather.unwrap()]).await;
    assert_eq!(filled, Ok(1));
    home
}

#[tokio::test]
async fn an_entry_is_found_by_its_name_its_kind_and_what_it_says() {
    let home = with_a_tincture().await;
    let of_kind =
        |kind: &str| -> Vec<_> { shipped_names().filter(|it| it.starts_with(kind)).collect() };
    let (reagents, shipped) = (of_kind("r:"), of_kind("s:"));
    let tincture = "t:local.weather-lookup".to_owned();
    let all: Vec<_> = shipped_names().chain([tincture]).collect();
    assert_eq!(search(&home, None, None).await, all);
    assert_eq!(
        search(&home, Some("WEATHER city"), None).await,
        ["t:local.weather-lookup"]
    );
    assert_eq!(search(&home, None, Some(Kind::Reagent)).await, reagents);
    assert_eq!(search(&home, None, Some(Kind::Scroll)).await, shipped);
    let named = entry("s:local.pack:1.0.0");
    let root = crate::seed::scroll("pack", "1.0.0", &[("SKILL.md", b"a")]);
    let pack = Shipped::read(&root, &named).unwrap();
    assert_eq!(home.fill(athanor_of(me()), &[pack]).await, Ok(1));
    let scrolls = search(&home, None, Some(Kind::Scroll)).await;
    assert_eq!(scrolls, ["s:local.cyfr", "s:local.pack"]);
    assert_eq!(search(&home, None, Some(Kind::Reagent)).await, reagents);
    assert!(
        search(&home, Some("weather"), Some(Kind::Reagent))
            .await
            .is_empty()
    );

    // One that was written and never built is among them, in its place, and is
    // said to come from nowhere yet.
    home.write("r:local.github", 0, &[("a.txt", "a")])
        .await
        .unwrap();
    home.write("s:local.pack", 0, &[("SKILL.md", "a")])
        .await
        .unwrap();
    let mut all: Vec<_> = shipped_names()
        .chain(["r:local.github", "s:local.pack", "t:local.weather-lookup"].map(str::to_owned))
        .collect();
    all.sort_unstable();
    assert_eq!(search(&home, None, None).await, all);
    assert_eq!(
        search(&home, Some("github"), Some(Kind::Reagent)).await[0],
        "r:local.github"
    );
    let args = EntrySearchArgs {
        after: None,
        kind: None,
        text: Some("local.github".to_owned()),
    };
    let call = home.admit::<EntrySearch>(args).await;
    let found = EntryHandlers::search(&*home.compendium, call)
        .await
        .unwrap();
    let EntrySearchAnswer::Entries { entries, .. } = found;
    let origins: Vec<_> = entries.into_iter().map(|it| it.origin).collect();
    assert_eq!(origins, [None, Some(Origin::Seed)]);

    // Somebody else's athanor has none of them, and says so as of an entry
    // that never was.
    let other = person(people().seated[1]);
    let mut told = Vec::new();
    for named in ["r:local.http", "r:local.never"] {
        let call = home.admit_as::<EntryInspect>(&other, whole(named)).await;
        told.push(
            EntryHandlers::inspect(&*home.compendium, call)
                .await
                .unwrap_err(),
        );
    }
    assert_eq!(told[0], told[1]);
    assert_eq!(told[0].class, Class::NotFound);
}

/// Where an entry came from is where the version of it in use did, and where
/// none is, the one that was stored last: a list and its page say the same.
#[tokio::test]
async fn an_entry_came_from_where_its_version_in_use_did() {
    const MINE: &str = "r:local.mine";
    let home = Home::filled().await;
    fork(&home, "r:local.http:2.0.4", MINE).await.unwrap();
    let origins = async || {
        let EntryInspectAnswer::Entry { origin, .. } = inspect(&home, MINE).await.unwrap() else {
            panic!("an entry")
        };
        let args = EntrySearchArgs {
            after: None,
            kind: None,
            text: Some(MINE.to_owned()),
        };
        let call = home.admit::<EntrySearch>(args).await;
        let found = EntryHandlers::search(&*home.compendium, call).await;
        let EntrySearchAnswer::Entries { entries, .. } = found.unwrap();
        [origin, entries[0].origin]
    };
    assert_eq!(origins().await, [Some(Origin::Forked); 2]);

    let built = Provenance::Built {
        build: RunId::mint(1, numbered(1)),
        source_revision: 1,
        toolchain: "a toolchain".to_owned(),
        toolchain_digest: None,
        libraries: Vec::new(),
        others: Default::default(),
    };
    let next = entry("r:local.mine:2.1.0");
    let next = Shipped::read(&release("next", "mine", "2.1.0", ""), &next).unwrap();
    let kept = keeps(&home.compendium, athanor_of(me()), next, built);
    kept.await.unwrap();
    home.activate("r:local.mine:2.0.4").await.unwrap();
    assert_eq!(origins().await, [Some(Origin::Forked); 2]);
    home.activate("r:local.mine:2.1.0").await.unwrap();
    assert_eq!(origins().await, [Some(Origin::Built); 2]);
    home.deactivate(MINE).await.unwrap();
    assert_eq!(origins().await, [Some(Origin::Built); 2]);
}

#[tokio::test]
async fn an_entry_says_its_versions_its_functions_and_which_one_runs() {
    let home = Home::filled().await;
    let answer = inspect(&home, "r:local.http").await.unwrap();
    let EntryInspectAnswer::Entry {
        active,
        described,
        follows,
        origin,
        versions,
        offered,
        source,
        build,
        ..
    } = answer
    else {
        panic!("an entry")
    };
    assert_eq!(active.as_deref(), Some("2.0.4"));
    assert_eq!(
        (follows, origin),
        (Some(Follows::Release), Some(Origin::Seed))
    );
    assert_eq!(versions.len(), 1);
    assert!(offered.is_none() && source.is_none() && build.is_none());
    let described = described.unwrap();
    assert_eq!(described.version, "2.0.4");
    let args = EntryInspectArgs {
        functions: Some(true),
        ..whole("r:local.http")
    };
    let EntryInspectAnswer::Functions {
        version, document, ..
    } = asks(&home, args).await.unwrap()
    else {
        panic!("its functions")
    };
    assert_eq!(version, "2.0.4");
    let functions = document
        .value()
        .get("functions")
        .unwrap()
        .as_list()
        .unwrap();
    let names: Vec<_> = functions
        .iter()
        .map(|it| it.get("name").unwrap().as_text().unwrap())
        .collect();
    assert_eq!(
        names,
        [
            "api#fetch",
            "api#head",
            "api#links",
            "api#metadata",
            "api#read"
        ]
    );
    assert_eq!(described.digest, versions[0].digest);
}

#[tokio::test]
async fn a_chosen_version_runs_from_then_on_and_the_others_are_told_once() {
    let home = Home::new();
    for version in ["1.0.0", "1.1.0"] {
        holds(&home, "kept", version, "").await;
    }
    home.heard().await;
    let runs = async |home: &Home| {
        let read = home.read(athanor_of(me()), |compendium, rows| {
            let view = compendium.entries().inspect(rows, &entry("r:local.kept"))?;
            Ok(view.entry.version().unwrap().to_owned())
        });
        read.await.unwrap()
    };
    // The first is what it was filled with, and the second was held for it.
    assert_eq!(runs(&home).await, "1.0.0");
    let EntryInspectAnswer::Entry { offered, .. } = inspect(&home, "r:local.kept").await.unwrap()
    else {
        panic!("an entry")
    };
    assert_eq!(offered.as_deref(), Some("1.1.0"));

    assert_eq!(home.activate("r:local.kept:1.1.0").await, Ok(2));
    assert_eq!(runs(&home).await, "1.1.0");
    // Asked again, it is the same choice, and nobody is told twice.
    assert_eq!(home.activate("r:local.kept:1.1.0").await, Ok(2));
    let heard = home.heard().await;
    let [(kind, said)] = heard.as_slice() else {
        panic!("{heard:?}")
    };
    assert_eq!(kind, "compendium.entry.activated");
    assert_eq!(said["entry"], "r:local.kept:1.1.0");

    let refused = home.activate("r:local.kept:9.9.9").await.unwrap_err();
    assert_eq!(refused.class, Class::NotFound);
    let refused = home.activate("r:local.kept").await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "version_missing");
}

/// The entries this release ships, brought to an athanor that has an earlier
/// version of some of them.
#[tokio::test]
async fn this_release_is_followed_by_what_was_left_and_offered_beside_what_was_chosen() {
    let home = Home::new();
    let athanor = athanor_of(me());
    for (name, version) in [
        ("http", "2.0.3"),
        ("openai", "2.0.2"),
        ("github-actions", "1.0.0"),
        ("files", "1.0.2"),
    ] {
        holds(&home, name, version, "").await;
    }
    home.activate("r:local.github-actions:1.0.0").await.unwrap();
    fork(&home, "r:local.files", "r:local.mine").await.unwrap();

    let shipped = Shipped::all(&seed_folder()).unwrap();
    // At every opening of the same release: the second changes nothing.
    for stored in [SHIPPED.len(), 0] {
        let filling = home.compendium.seed().stage(athanor, &shipped).await;
        let (filling, compendium) = (filling.unwrap(), home.compendium.clone());
        let shipped = shipped.clone();
        let followed = home.sanctum.store().write(arca::Lane::Normal, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            compendium.seed().follow(tx, &grant, &shipped, filling)
        });
        assert_eq!(followed.await.unwrap().len(), stored);
        for (named, stands, beside) in [
            ("r:local.http", "2.0.4", None),
            ("r:local.openai", "2.1.1", None),
            ("r:local.github-actions", "1.0.0", Some("1.1.0")),
            ("r:local.files", "1.0.2", Some("1.1.1")),
        ] {
            let answer = inspect(&home, named).await.unwrap();
            let EntryInspectAnswer::Entry {
                active, offered, ..
            } = answer
            else {
                panic!("an entry")
            };
            assert_eq!(
                (active.as_deref(), offered.as_deref()),
                (Some(stands), beside),
                "{named}"
            );
        }
    }
}

#[tokio::test]
async fn a_release_advances_what_nobody_changed_and_offers_the_rest() {
    let home = Home::new();
    let defaults = r#","defaults":{"days":3}"#;
    for name in ["left", "chosen", "changed", "forked"] {
        holds(&home, name, "1.0.0", defaults).await;
    }
    home.activate("r:local.chosen:1.0.0").await.unwrap();
    let args = EntryActivateArgs {
        entry: entry("r:local.changed:1.0.0"),
        changes: Some(Document::parse(r#"{"days":5}"#).unwrap()),
    };
    let call = home.admit::<EntryActivate>(args).await;
    EntryHandlers::activate(&*home.compendium, call)
        .await
        .unwrap();
    // One of its person's own is made from it, and there is no source that
    // says so.
    let made = fork(&home, "r:local.forked", "r:local.mine").await.unwrap();
    assert!(matches!(made, EntryForkAnswer::Forked { source: None, .. }));
    home.heard().await;

    // The next release ships a newer version of each.
    let mut shipped = Vec::new();
    for name in ["left", "chosen", "changed", "forked"] {
        let root = release("entries", name, "1.1.0", defaults);
        shipped.push(Shipped::read(&root, &entry(&format!("r:local.{name}:1.1.0"))).unwrap());
    }
    let athanor = athanor_of(me());
    let filling = home
        .compendium
        .seed()
        .stage(athanor, &shipped)
        .await
        .unwrap();
    let compendium = home.compendium.clone();
    let followed = home.sanctum.store().write(arca::Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor);
        compendium.seed().follow(tx, &grant, &shipped, filling)
    });
    assert_eq!(followed.await.unwrap().len(), 4);
    let mut stands = Vec::new();
    for name in ["left", "chosen", "changed", "forked"] {
        let answer = inspect(&home, &format!("r:local.{name}")).await.unwrap();
        let EntryInspectAnswer::Entry {
            active,
            offered,
            changes,
            ..
        } = answer
        else {
            panic!("an entry")
        };
        stands.push((active.unwrap(), offered, changes.is_some()));
    }
    let offered = Some("1.1.0".to_owned());
    assert_eq!(
        stands,
        [
            ("1.1.0".to_owned(), None, false),
            ("1.0.0".to_owned(), offered.clone(), false),
            ("1.0.0".to_owned(), offered.clone(), true),
            ("1.0.0".to_owned(), offered, false),
        ]
    );
    let heard = home.heard().await;
    assert_eq!(heard.len(), 1, "{heard:?}");

    // What was changed of the defaults is kept by every later version.
    home.activate("r:local.changed:1.1.0").await.unwrap();
    let answer = inspect(&home, "r:local.changed").await.unwrap();
    let EntryInspectAnswer::Entry { changes, .. } = answer else {
        panic!("an entry")
    };
    assert_eq!(
        changes.unwrap().value().get("days").unwrap().as_integer(),
        Some(5)
    );
}

/// What was changed and does nothing in the version in use is said, with the
/// latest version that uses it. An address is so too where the version has it
/// and sends to a host of its own: nobody hears of that otherwise.
#[tokio::test]
async fn an_entry_says_what_was_changed_and_is_used_for_nothing() {
    let home = Home::new();
    let sends = |host: &str| {
        format!(
            r#","caps":{{"egress":{{"domains":["{host}"]}}}},"defaults":{{"at":"https://a.example","days":3}}"#
        )
    };
    holds(&home, "asks", "1.0.0", &sends("a.example")).await;
    holds(&home, "asks", "2.0.0", &sends("{at}")).await;
    holds(&home, "asks", "2.1.0", &sends("{at}")).await;
    holds(&home, "asks", "3.0.0", r#","defaults":{"weeks":3}"#).await;
    let says = async |version: &str, changes: &str| {
        let args = EntryActivateArgs {
            entry: entry(&format!("r:local.asks:{version}")),
            changes: Some(Document::parse(changes).unwrap()),
        };
        let call = home.admit::<EntryActivate>(args).await;
        let activated = EntryHandlers::activate(&*home.compendium, call).await;
        activated.unwrap();
        let answer = inspect(&home, "r:local.asks").await.unwrap();
        let EntryInspectAnswer::Entry { unused, .. } = answer else {
            panic!("an entry")
        };
        let unused = unused.unwrap_or_default().into_iter();
        let said = unused.map(|it| (it.default, it.address, it.version));
        said.collect::<Vec<_>>()
    };
    let at = r#"{"at":"https://gw.example","days":4}"#;
    let latest = |version: &str| Some(version.to_owned());
    let moved = ("at".to_owned(), true, latest("2.1.0"));
    assert_eq!(says("1.0.0", at).await, std::slice::from_ref(&moved));
    // One that ends in / is the same to a version that sends there, and one
    // that is no address is used by none.
    let ends = r#"{"at":"https://gw.example/","days":4}"#;
    assert_eq!(says("1.0.0", ends).await, [moved]);
    let read = |version: &str| {
        let named = entry(&format!("r:local.asks:{version}"));
        home.read(athanor_of(me()), move |compendium, rows| {
            compendium.entries().runnable(rows, &named)
        })
    };
    assert_eq!(says("2.0.0", ends).await, []);
    let runs = read("2.0.0").await.unwrap();
    assert_eq!(runs.addresses, ["https://gw.example"]);
    assert_eq!(
        runs.defaults.get("at").unwrap().as_text(),
        Some("https://gw.example")
    );
    let port = r#"{"at":"https://gw.example:8443"}"#;
    let nowhere = ("at".to_owned(), true, None);
    assert_eq!(says("1.0.0", port).await, [nowhere]);
    assert_eq!(says("2.0.0", at).await, []);
    assert_eq!(says("1.0.0", r#"{"days":4}"#).await, []);
    // One that has none of it, and the other way about.
    let days = ("days".to_owned(), false, latest("2.1.0"));
    assert_eq!(says("3.0.0", r#"{"days":4,"weeks":4}"#).await, [days]);
    let weeks = ("weeks".to_owned(), false, latest("3.0.0"));
    assert_eq!(says("2.0.0", r#"{"days":4,"weeks":4}"#).await, [weeks]);
}

/// Whoever asks for an entry that is there and switched off is told so, and of
/// one that never was that it is not there.
#[tokio::test]
async fn an_entry_that_is_switched_off_is_told_from_one_that_is_not_there() {
    let home = Home::new();
    holds(&home, "kept", "1.0.0", "").await;
    let args = EntryDeactivateArgs {
        entry: entry("r:local.kept"),
    };
    // Which version is in use, as the Gate and Aqua are told.
    let used = async || {
        let read = home.read(athanor_of(me()), |_, rows| {
            Facts.in_use(rows, &entry("r:local.kept"))
        });
        read.await.unwrap()
    };
    assert!(used().await.is_some());
    let call = home.admit::<EntryDeactivate>(args).await;
    let off = EntryHandlers::deactivate(&*home.compendium, call).await;
    off.unwrap();
    assert_eq!(used().await, None);
    for (named, why) in [
        ("r:local.kept", Some("entry_not_active")),
        ("r:local.kept:1.0.0", None),
        ("r:local.kept:2.0.0", Some("entry_not_found")),
        ("r:local.gone", Some("entry_not_found")),
    ] {
        let named = entry(named);
        let read = home.read(athanor_of(me()), move |compendium, rows| {
            compendium.entries().runnable(rows, &named).map(drop)
        });
        let said = read.await.err();
        assert_eq!(said.as_ref().map(|it| it.reason.as_str()), why);
    }
    inspect(&home, "r:local.kept").await.unwrap();
}

#[tokio::test]
async fn what_was_changed_waits_for_a_version_that_has_it() {
    let home = Home::new();
    holds(&home, "kept", "1.0.0", r#","defaults":{"days":3}"#).await;
    holds(&home, "kept", "2.0.0", r#","defaults":{"days":"three"}"#).await;
    holds(&home, "kept", "3.0.0", r#","defaults":{"weeks":3}"#).await;
    holds(&home, "kept", "4.0.0", r#","defaults":{"days":9}"#).await;
    let choose = async |version: &str, changes: Option<&str>| {
        let args = EntryActivateArgs {
            entry: entry(&format!("r:local.kept:{version}")),
            changes: changes.map(|text| Document::parse(text).unwrap()),
        };
        let call = home.admit::<EntryActivate>(args).await;
        let chosen = EntryHandlers::activate(&*home.compendium, call).await;
        chosen.map(drop)
    };
    choose("1.0.0", Some(r#"{"days":5}"#)).await.unwrap();
    let stands = async || {
        let answer = inspect(&home, "r:local.kept").await.unwrap();
        let EntryInspectAnswer::Entry {
            active, changes, ..
        } = answer
        else {
            panic!("an entry")
        };
        let changes = changes.map(|it| prima::json::write(it.value()));
        (active.unwrap(), changes)
    };
    let changed = Some(r#"{"days":5}"#.to_owned());
    let runs = async || {
        let read = home.read(athanor_of(me()), |compendium, rows| {
            let runs = compendium
                .entries()
                .runnable(rows, &entry("r:local.kept"))?;
            Ok((runs.defaults, runs.changes))
        });
        let (defaults, changes) = read.await.unwrap();
        (
            prima::json::write(&prima::json::Value::Object(defaults)),
            changes,
        )
    };
    // A default of another kind, or of another name, is none that they
    // changed. It stays for the next that has it.
    for (version, ships) in [
        ("2.0.0", r#"{"days":"three"}"#),
        ("3.0.0", r#"{"weeks":3}"#),
    ] {
        choose(version, None).await.unwrap();
        assert_eq!(stands().await, (version.to_owned(), changed.clone()));
        assert_eq!(runs().await, (ships.to_owned(), None), "{version}");
    }
    choose("4.0.0", None).await.unwrap();
    assert_eq!(stands().await, ("4.0.0".to_owned(), changed.clone()));
    assert_eq!(runs().await, (r#"{"days":5}"#.to_owned(), changed));
    // Said again with one that this version has, it stays too.
    let both = r#"{"days":5,"weeks":2}"#;
    choose("3.0.0", Some(both)).await.unwrap();
    assert_eq!(stands().await, ("3.0.0".to_owned(), Some(both.to_owned())));
    let refused = choose("3.0.0", Some(r#"{"days":6}"#)).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "default_unknown");
    choose("2.0.0", Some("{}")).await.unwrap();
    assert_eq!(stands().await, ("2.0.0".to_owned(), None));
}

#[tokio::test]
async fn a_default_the_version_does_not_have_is_not_changed() {
    let home = Home::filled().await;
    let args = EntryActivateArgs {
        entry: entry("r:local.http:2.0.4"),
        changes: Some(Document::parse(r#"{"days":5}"#).unwrap()),
    };
    let call = home.admit::<EntryActivate>(args).await;
    let refused = EntryHandlers::activate(&*home.compendium, call)
        .await
        .unwrap_err();
    assert_eq!(refused.reason.as_str(), "default_unknown");
}

/// An entry is removed on a disk that is nearly full, as a file is deleted there,
/// for as long as what is kept for taking authority away is untouched.
#[tokio::test]
async fn an_entry_is_removed_on_a_disk_that_is_nearly_full() {
    let parts = Home::parts();
    let clock = parts.clock.clone();
    let home = Home::of(Arc::new(FakeBuilds::default()), parts);
    let shipped = Shipped::all(&seed_folder()).unwrap();
    home.fill(athanor_of(me()), &shipped).await.unwrap();
    let leaves = |free| {
        clock.leave_free(free);
        arca::testkit::look_at_disk(home.sanctum.store());
    };
    leaves(arca::testkit::MARK / 2);
    let args = EntryRemoveArgs {
        entry: entry("r:local.http"),
    };
    let asked = RawCall::of(&args).unwrap();
    let refused = home.sanctum.gate().admit::<EntryRemove>(&home.me, asked);
    let refused = refused.await.map(drop).unwrap_err();
    assert_eq!(refused.refusal().reason.as_str(), "storage_depleted");
    leaves(arca::testkit::MARK - 1);
    remove(&home, "r:local.http").await.unwrap();
    let gone = inspect(&home, "r:local.http").await.unwrap_err();
    assert_eq!(gone.class, Class::NotFound);
}

#[tokio::test]
async fn a_removed_entry_is_gone_whole_and_can_come_back() {
    let home = Home::filled().await;
    home.heard().await;
    let refused = remove(&home, "r:local.http:2.0.4").await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "version_not_wanted");
    remove(&home, "r:local.http").await.unwrap();
    assert_eq!(
        home.heard().await,
        [(
            "compendium.entry.removed".to_owned(),
            json!({ "entry": "r:local.http" })
        )]
    );
    for named in ["r:local.http", "r:local.http:2.0.4"] {
        assert_eq!(
            inspect(&home, named).await.unwrap_err().class,
            Class::NotFound
        );
    }
    assert_eq!(
        remove(&home, "r:local.http").await.unwrap_err().class,
        Class::NotFound
    );
    // Its bytes are nobody's any more, and nothing else's went.
    home.sanctum.store().collect().await.unwrap();
    let others: Vec<_> = shipped_names().filter(|it| it != "r:local.http").collect();
    assert_eq!(search(&home, None, None).await, others);

    let shipped = Shipped::read(&seed_folder(), &entry("r:local.http:2.0.4")).unwrap();
    assert_eq!(home.fill(athanor_of(me()), &[shipped]).await, Ok(1));
    assert_eq!(home.heard().await.len(), 1);
    assert!(inspect(&home, "r:local.http:2.0.4").await.is_ok());
}

/// None of its versions runs, all of them are there, and what they changed of
/// its defaults is theirs again with whichever they choose next.
#[tokio::test]
async fn an_entry_that_is_switched_off_is_kept_whole_and_can_be_used_again() {
    let home = Home::new();
    let defaults = r#","defaults":{"days":3}"#;
    holds(&home, "kept", "1.0.0", defaults).await;
    holds(&home, "kept", "1.1.0", defaults).await;
    let choose = async |version: &str, changes: Option<&str>| {
        let args = EntryActivateArgs {
            entry: entry(&format!("r:local.kept:{version}")),
            changes: changes.map(|text| Document::parse(text).unwrap()),
        };
        let call = home.admit::<EntryActivate>(args).await;
        let chosen = EntryHandlers::activate(&*home.compendium, call).await;
        drop(chosen.unwrap());
    };
    choose("1.0.0", Some(r#"{"days":5}"#)).await;
    let source = [("a.txt", "a")];
    home.write("r:local.kept", 0, &source).await.unwrap();
    let stands = async || {
        let EntryInspectAnswer::Entry {
            active,
            changes,
            follows,
            offered,
            source,
            versions,
            ..
        } = inspect(&home, "r:local.kept").await.unwrap()
        else {
            panic!("an entry")
        };
        assert_eq!(follows.is_some(), active.is_some());
        assert_eq!((versions.len(), source.unwrap().revision), (2, 1));
        let changes = changes.map(|it| prima::json::write(it.value()));
        (active, offered, changes)
    };
    let (one, two) = (Some("1.0.0".to_owned()), Some("1.1.0".to_owned()));
    let changed = Some(r#"{"days":5}"#.to_owned());
    assert_eq!(stands().await, (one.clone(), two.clone(), changed.clone()));
    home.heard().await;

    home.deactivate("r:local.kept").await.unwrap();
    assert_eq!(stands().await, (None, None, changed.clone()));
    let off = json!({ "entry": "r:local.kept" });
    let heard = [("compendium.entry.deactivated".to_owned(), off)];
    assert_eq!(home.heard().await, heard);
    // Whoever runs whichever is active finds none, and one that is named is
    // there as any that is held.
    let runs = home.read(athanor_of(me()), |compendium, rows| {
        let entries = compendium.entries();
        let of = |named| entries.runnable(rows, &entry(named)).is_ok();
        Ok((of("r:local.kept"), of("r:local.kept:1.0.0")))
    });
    assert_eq!(runs.await, Ok((false, true)));
    // The same again changes nothing, and is owed to nobody.
    home.deactivate("r:local.kept").await.unwrap();
    assert!(home.heard().await.is_empty());
    assert_eq!(search(&home, None, None).await, ["r:local.kept"]);

    choose("1.1.0", None).await;
    assert_eq!(stands().await, (two.clone(), None, changed));
    // Taken back while it is off, it is so from then on.
    home.deactivate("r:local.kept").await.unwrap();
    choose("1.1.0", Some("{}")).await;
    assert_eq!(stands().await, (two.clone(), None, None));
    home.deactivate("r:local.kept").await.unwrap();
    choose("1.0.0", None).await;
    assert_eq!(stands().await, (one, two, None));

    // Each time one runs is another, however often none did between.
    let first = home.activate("r:local.kept:1.1.0").await.unwrap();
    home.deactivate("r:local.kept").await.unwrap();
    let next = home.activate("r:local.kept:1.1.0").await.unwrap();
    assert_eq!((first, next), (6, 7));

    let refused = home.deactivate("r:local.kept:1.0.0").await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "version_not_wanted");
    let refused = home.deactivate("r:local.never").await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "entry_not_found");
    // Somebody else's is told as one that never was.
    let args = EntryDeactivateArgs {
        entry: entry("r:local.kept"),
    };
    let other = person(people().seated[1]);
    let call = home.admit_as::<EntryDeactivate>(&other, args);
    let theirs = EntryHandlers::deactivate(&*home.compendium, call.await).await;
    assert_eq!(theirs.err(), Some(refused));
}

#[tokio::test]
async fn a_fork_is_its_persons_own_and_a_tinctures_can_be_changed() {
    let home = with_a_tincture().await;
    let made = fork(&home, "t:local.weather-lookup", "t:local.sky")
        .await
        .unwrap();
    let forked = EntryForkAnswer::Forked {
        entry: entry("t:local.sky:0.5.0"),
        source: Some(1),
    };
    assert!(made == forked);
    // The same again is the one that was made, and another's name is taken.
    assert!(
        fork(&home, "t:local.weather-lookup", "t:local.sky")
            .await
            .unwrap()
            == forked
    );
    let taken = fork(&home, "r:local.http", "r:local.openai")
        .await
        .unwrap_err();
    assert_eq!(taken.reason.as_str(), "entry_exists");
    for wrong in ["r:local.sky", "t:local.sky:1.0.0", "t:local.weather-lookup"] {
        let refused = fork(&home, "t:local.weather-lookup", wrong)
            .await
            .unwrap_err();
        assert_eq!(refused.reason.as_str(), "fork_name_wrong", "{wrong}");
    }
    let view = home.read(athanor_of(me()), |compendium, rows| {
        let entries = compendium.entries();
        entries.inspect(rows, &entry("t:local.sky:0.5.0"))
    });
    // Its manifest names it as its person's.
    assert_eq!(view.await.unwrap().entry, entry("t:local.sky:0.5.0"));

    let args = EntryInspectArgs {
        functions: Some(true),
        ..whole("t:local.sky:0.5.0")
    };
    let refused = asks(&home, args).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "no_functions");
    let args = EntryInspectArgs {
        file: Some("cyfr-manifest.json".to_owned()),
        ..whole("t:local.sky")
    };
    let EntryInspectAnswer::File {
        content: Content::Text(text),
        revision: 1,
        next: None,
        ..
    } = asks(&home, args).await.unwrap()
    else {
        panic!("a file")
    };
    assert!(text.contains(r#""name":"sky""#));

    // A reagent's bytes are the same, under another name, and nothing of it
    // is changed here.
    let made = fork(&home, "r:local.http:2.0.4", "r:local.web")
        .await
        .unwrap();
    assert!(matches!(made, EntryForkAnswer::Forked { source: None, .. }));
    let artifacts = home.read(athanor_of(me()), |compendium, rows| {
        let entries = compendium.entries();
        let of = |named| entries.runnable(rows, &entry(named)).map(|it| it.artifact);
        Ok((of("r:local.web:2.0.4")?, of("r:local.http")?))
    });
    let (mine, theirs) = artifacts.await.unwrap();
    assert_eq!(mine, theirs);
    remove(&home, "r:local.http").await.unwrap();
    home.sanctum.store().collect().await.unwrap();
    assert!(home.compendium.entries().artifact(&mine).await.is_ok());
}

#[tokio::test]
async fn a_source_is_written_at_the_revision_that_was_read() {
    let home = Home::new();
    let written = |revision| SourceWriteAnswer::Written { revision };
    let first = home.write("r:local.mine", 0, &[("a.txt", "one"), ("b.txt", "b")]);
    assert!(first.await.unwrap() == written(2));
    // The answer was lost and it is asked again, and somebody was behind.
    for _ in 0..2 {
        let next = home.write("r:local.mine", 2, &[("a.txt", "two")]);
        assert!(next.await.unwrap() == written(3));
    }
    let behind = home.write("r:local.mine", 2, &[("a.txt", "three")]);
    assert!(behind.await.unwrap() == SourceWriteAnswer::Changed { revision: 3 });
    // What a file holds already is not written again.
    let same = home.write("r:local.mine", 3, &[("a.txt", "two")]);
    assert!(same.await.unwrap() == written(3));
    // A file goes, once; one that never was does not.
    let more = home.write("r:local.mine", 3, &[("c.txt", "")]);
    assert!(more.await.unwrap() == written(4));
    for _ in 0..2 {
        let gone = home.write_one("r:local.mine", 4, "c.txt", None);
        assert!(gone.await.unwrap() == written(5));
    }
    let never = home.write_one("r:local.mine", 5, "c.txt", None).await;
    assert_eq!(never.unwrap_err().reason.as_str(), "file_not_found");
    let EntryInspectAnswer::Entry {
        source, versions, ..
    } = inspect(&home, "r:local.mine").await.unwrap()
    else {
        panic!("an entry")
    };
    let source = source.unwrap();
    let files: Vec<_> = source
        .files
        .iter()
        .map(|it| (it.path.as_str(), it.bytes))
        .collect();
    assert_eq!(
        (source.revision, files),
        (5, vec![("a.txt", 3), ("b.txt", 1)])
    );
    assert!(versions.is_empty());
    let versioned = home.write("r:local.mine:1.0.0", 0, &[("a.txt", "")]);
    let refused = versioned.await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "source_versioned");
    remove(&home, "r:local.mine").await.unwrap();
    // Nobody runs what was never built.
    assert!(home.heard().await.is_empty());
}

/// Has whoever is charged first wait until a test lets them go on.
struct Waits(Mutex<Option<(Sender<()>, Receiver<()>)>>);

impl Quota for Waits {
    fn ceiling(&self, _: AthanorId) -> BoxFuture<'_, Result<StorageCeiling, Refusal>> {
        let waits = self.0.lock().unwrap().take();
        Box::pin(async move {
            if let Some((came, go)) = waits {
                came.send(()).unwrap();
                go.await.unwrap();
            }
            Ok(CapacityCeiling::Unlimited.into())
        })
    }
}

/// So many bytes and no more, for everyone.
pub struct At(pub u64);

impl Quota for At {
    fn ceiling(&self, _: AthanorId) -> BoxFuture<'_, Result<StorageCeiling, Refusal>> {
        Box::pin(async { Ok(CapacityCeiling::At(self.0).into()) })
    }
}

/// What a version says of itself is stored for its person as its artifact is,
/// and they are charged for it: a copy there is no room for is refused before
/// anything is stored, and what is removed gives its room back.
#[tokio::test]
async fn what_a_version_says_of_itself_is_charged_with_what_it_is() {
    let home = Home::new();
    let root = release("entries", "kept", "1.0.0", "");
    let wit = root.join("entries/local/r/kept/1.0.0/wit/world.wit");
    let said = std::fs::read_to_string(&wit).unwrap();
    // It says a hundred thousand bytes more than it needs to.
    let more = format!("{said}// {}\n", "x".repeat(100_000));
    std::fs::write(&wit, more).unwrap();
    let shipped = Shipped::read(&root, &entry("r:local.kept:1.0.0")).unwrap();
    assert_eq!(home.fill(athanor_of(me()), &[shipped]).await, Ok(1));
    let size = home.read(athanor_of(me()), |compendium, rows| {
        let kept = compendium.entries().runnable(rows, &entry("r:local.kept"));
        Ok(kept?.artifact.size)
    });
    let size = size.await.unwrap();
    assert!(size < 10_000, "{size}");

    let forks = async |ceiling: u64, into: &str| {
        let builds = Arc::new(FakeBuilds::default());
        let quota = Arc::new(At(ceiling));
        let held = Compendium::new(
            home.sanctum.clone(),
            builds,
            Arc::new(Outside::default()),
            quota,
            Vec::new(),
        );
        let args = EntryForkArgs {
            entry: entry("r:local.kept"),
            into: entry(into),
        };
        let call = home.admit::<EntryFork>(args).await;
        let forked = EntryHandlers::fork(&held, call).await;
        forked
            .map(drop)
            .map_err(|why| why.reason.as_str().to_owned())
    };
    let full = Err("storage_quota_reached".to_owned());
    // Both artifacts are far within it, and what both say is not.
    assert_eq!(forks(150_000, "r:local.mine").await, full);
    assert!(inspect(&home, "r:local.mine").await.is_err());
    assert_eq!(forks(250_000, "r:local.mine").await, Ok(()));
    assert_eq!(forks(250_000, "r:local.yours").await, full);
    // The same again is the one that was made, for which there is no more room.
    assert_eq!(forks(250_000, "r:local.mine").await, Ok(()));
    assert_eq!(forks(1, "r:local.mine").await, Ok(()));
    assert_eq!(home.sanctum.store().collect().await, Ok(0));
    remove(&home, "r:local.mine").await.unwrap();
    home.sanctum.store().collect().await.unwrap();
    assert_eq!(forks(250_000, "r:local.yours").await, Ok(()));
}

/// What one version was given room for is taken up by none that says more of
/// itself, though it is of the same name and has the same component.
#[tokio::test]
async fn the_room_of_a_version_is_taken_up_by_no_other() {
    let home = Home::new();
    let athanor = athanor_of(me());
    let more = format!(r#","defaults":{{"note":"{}"}}"#, "x".repeat(20_000));
    let [small, large] = ["", more.as_str()].map(|more| {
        let root = release("mixed", "mixed", "1.0.0", more);
        Shipped::read(&root, &entry("r:local.mixed:1.0.0")).unwrap()
    });
    assert_eq!(small.artifact(), large.artifact());
    let follows = async |staged: &Shipped| {
        let seed = home.compendium.seed();
        let filling = seed
            .stage(athanor, std::slice::from_ref(staged))
            .await
            .unwrap();
        let (compendium, large) = (home.compendium.clone(), large.clone());
        let followed = home.sanctum.store().write(arca::Lane::Normal, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            compendium.seed().follow(tx, &grant, &[large], filling)
        });
        followed.await.map(|stored| stored.len())
    };
    let refused = follows(&small).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "seed_not_staged");
    assert!(inspect(&home, "r:local.mixed").await.is_err());
    assert_eq!(home.sanctum.store().collect().await, Ok(1));
    assert_eq!(follows(&large).await, Ok(1));
}

/// What a person changed of an entry's defaults is stored for them too, once,
/// whether a version of it runs or none does, and going back to what ships
/// gives the room back.
#[tokio::test]
async fn what_is_changed_of_an_entrys_defaults_is_charged() {
    let home = Home::new();
    let defaults = r#","defaults":{"note":"a"}"#;
    for name in ["kept", "other"] {
        holds(&home, name, "1.0.0", defaults).await;
    }
    let activates = async |name: &str, changes: serde_json::Value| {
        let builds = Arc::new(FakeBuilds::default());
        let quota = Arc::new(At(100_000));
        let held = Compendium::new(
            home.sanctum.clone(),
            builds,
            Arc::new(Outside::default()),
            quota,
            Vec::new(),
        );
        let changes = Document::parse(&changes.to_string()).unwrap();
        let args = EntryActivateArgs {
            entry: entry(&format!("r:local.{name}:1.0.0")),
            changes: Some(changes),
        };
        let call = home.admit::<EntryActivate>(args).await;
        let activated = EntryHandlers::activate(&held, call).await;
        activated
            .map(drop)
            .map_err(|why| why.reason.as_str().to_owned())
    };
    let changed = async |name: &str| {
        let answer = inspect(&home, &format!("r:local.{name}")).await.unwrap();
        let EntryInspectAnswer::Entry { changes, .. } = answer else {
            panic!("an entry")
        };
        changes.map(|it| prima::json::write(it.value()).len())
    };
    let note = |bytes: usize| json!({ "note": "x".repeat(bytes) });
    let full = Err("storage_quota_reached".to_owned());
    assert_eq!(activates("kept", note(60_000)).await, Ok(()));
    assert_eq!(activates("other", note(60_000)).await, full);
    assert_eq!(changed("other").await, None);
    home.deactivate("r:local.kept").await.unwrap();
    assert_eq!(changed("kept").await, Some(60_011));
    assert_eq!(activates("other", note(60_000)).await, full);
    // Whoever has too much may have less.
    assert_eq!(activates("kept", note(30_000)).await, Ok(()));
    assert_eq!(activates("other", note(50_000)).await, Ok(()));
    assert_eq!(activates("kept", json!({})).await, Ok(()));
    assert_eq!(changed("kept").await, None);
    assert_eq!(activates("other", note(60_000)).await, Ok(()));
}

/// Writes `path` of `r:local.mine` as it was read at `at`, and has `meanwhile`
/// be done after the source was read and before the write is stored. Without
/// `text` the file is removed.
async fn writes_behind(
    home: &Home,
    at: u64,
    path: &str,
    text: Option<&str>,
    meanwhile: impl Future<Output = ()>,
) -> SourceWriteAnswer {
    let ((came, comes), (go, goes)) = (channel(), channel());
    let quota = Arc::new(Waits(Mutex::new(Some((came, goes)))));
    let builds = Arc::new(FakeBuilds::default());
    let behind = Compendium::new(
        home.sanctum.clone(),
        builds,
        Arc::new(Outside::default()),
        quota,
        Vec::new(),
    );
    let args = SourceWriteArgs {
        entry: entry("r:local.mine"),
        at,
        path: path.to_owned(),
        content: text.map(|text| Written::Text(text.to_owned())),
        remove: text.is_none().then_some(true),
    };
    let call = home.admit::<SourceWrite>(args).await;
    let meanwhile = async {
        comes.await.unwrap();
        meanwhile.await;
        go.send(()).unwrap();
    };
    let (written, ()) = tokio::join!(SourceHandlers::write(&behind, call), meanwhile);
    written.unwrap()
}

/// Of two that write at once, each of what the other had not written yet when
/// it was read, the second is told by what the source holds once the first is
/// done: that it has what it asked for, or that it is another.
#[tokio::test]
async fn a_write_that_came_second_is_told_by_what_the_first_one_wrote() {
    let (written, changed) = (
        |revision| SourceWriteAnswer::Written { revision },
        |revision| SourceWriteAnswer::Changed { revision },
    );
    // A new source, a file that is changed, and one that goes.
    let cases = [
        (0, "a.txt", Some("same")),
        (2, "a.txt", Some("same")),
        (2, "b.txt", None),
    ];
    for (at, path, text) in cases {
        for (first, answer) in [(text, written(at + 1)), (Some("other"), changed(at + 1))] {
            let home = Home::new();
            if at > 0 {
                let files = [("a.txt", "a"), ("b.txt", "b")];
                home.write("r:local.mine", 0, &files).await.unwrap();
            }
            let content = first.map(|text| Written::Text(text.to_owned()));
            let meanwhile = async {
                let first = home.write_one("r:local.mine", at, path, content).await;
                assert!(first.unwrap() == written(at + 1));
            };
            let second = writes_behind(&home, at, path, text, meanwhile).await;
            assert!(second == answer, "{at} {path} {first:?}");
            // It wrote nothing, and what stands is the first one's.
            let args = EntryInspectArgs {
                file: Some(path.to_owned()),
                ..whole("r:local.mine")
            };
            let stands = match asks(&home, args).await {
                Ok(EntryInspectAnswer::File {
                    content: Content::Text(text),
                    revision,
                    ..
                }) => {
                    assert_eq!(revision, at + 1);
                    Some(text)
                }
                Ok(_) => panic!("a text"),
                Err(why) => {
                    assert_eq!(why.reason.as_str(), "file_not_found");
                    None
                }
            };
            assert_eq!(stands.as_deref(), first);
        }
    }
}

/// A source that went and came back while a file of it is written is another.
#[tokio::test]
async fn a_source_that_took_anothers_place_is_not_written_over() {
    let home = Home::new();
    home.write("r:local.mine", 0, &[("a.txt", "one")])
        .await
        .unwrap();
    let replaced = async {
        remove(&home, "r:local.mine").await.unwrap();
        let other = home.write("r:local.mine", 0, &[("c.txt", "three")]);
        other.await.unwrap();
    };
    let written = writes_behind(&home, 1, "b.txt", Some("two"), replaced).await;
    assert!(written == SourceWriteAnswer::Changed { revision: 2 });
    let EntryInspectAnswer::Entry { source, .. } = inspect(&home, "r:local.mine").await.unwrap()
    else {
        panic!("an entry")
    };
    let files = source.unwrap().files.into_iter().map(|it| it.path);
    assert_eq!(files.collect::<Vec<_>>(), ["c.txt"]);
}

/// Whoever was shown a source before it was removed writes over none that was
/// made by its name since, also where that was written as often.
#[tokio::test]
async fn a_source_that_was_made_again_is_at_no_revision_the_one_before_it_was() {
    let home = Home::new();
    let written = async |named: &str, at, path: &str, text: &str| {
        let answer = home.write(named, at, &[(path, text)]).await.unwrap();
        match answer {
            SourceWriteAnswer::Written { revision } => Ok(revision),
            SourceWriteAnswer::Changed { revision } => Err(revision),
            SourceWriteAnswer::Asked { .. } => panic!("nobody is asked"),
        }
    };
    let shown = written("r:local.mine", 0, "a.txt", "one").await.unwrap();
    remove(&home, "r:local.mine").await.unwrap();
    // Of a source that is gone there is nothing to write or to remove.
    assert_eq!(
        written("r:local.mine", shown, "a.txt", "late").await,
        Err(0)
    );
    let gone = home.write_one("r:local.mine", shown, "a.txt", None).await;
    assert!(gone.unwrap() == SourceWriteAnswer::Changed { revision: 0 });

    let made = written("r:local.mine", 0, "a.txt", "theirs").await.unwrap();
    assert!(made > shown);
    assert_eq!(
        written("r:local.mine", shown, "a.txt", "late").await,
        Err(made)
    );
    // Another entry's has a revision of its own too.
    let other = written("r:local.other", 0, "a.txt", "b").await.unwrap();
    assert!(other > made);
    assert_eq!(
        written("r:local.mine", other, "a.txt", "late").await,
        Err(made)
    );
    let args = EntryInspectArgs {
        file: Some("a.txt".to_owned()),
        ..whole("r:local.mine")
    };
    let EntryInspectAnswer::File {
        content, revision, ..
    } = asks(&home, args).await.unwrap()
    else {
        panic!("a file")
    };
    assert!(matches!(content, Content::Text(text) if text == "theirs"));
    assert_eq!(revision, made);
    // An answer that was lost is told by what the file holds.
    let next = written("r:local.mine", made, "a.txt", "mine")
        .await
        .unwrap();
    assert!(next > other);
    assert_eq!(
        written("r:local.mine", made, "a.txt", "mine").await,
        Ok(next)
    );
}

#[tokio::test]
async fn what_one_answer_has_no_room_for_comes_in_pieces() {
    let home = Home::new();
    // A character is never cut in two, and what is no text is still whole.
    let text = "é".repeat(40_000) + "end";
    let bytes: Vec<u8> = (0..70_000_u32).map(|at| at.to_le_bytes()[0]).collect();
    let files = [
        ("a", Written::Text(text.clone())),
        ("b", Written::Base64(prima::b64::encode(&bytes))),
        ("c", Written::Text(String::new())),
    ];
    for (at, (path, content)) in (0..).zip(files) {
        let written = home.write_one("t:local.mine", at, path, Some(content));
        written.await.unwrap();
    }
    for (path, expected) in [("a", text.as_bytes()), ("b", &bytes), ("c", b"")] {
        let (mut read, mut from) = (Vec::new(), None);
        loop {
            let args = EntryInspectArgs {
                file: Some(path.to_owned()),
                from,
                ..whole("t:local.mine")
            };
            let EntryInspectAnswer::File { content, next, .. } = asks(&home, args).await.unwrap()
            else {
                panic!("a piece of a file")
            };
            match content {
                Content::Text(text) => read.extend(text.into_bytes()),
                Content::Base64(text) => read.extend(prima::b64::decode(&text).unwrap()),
            }
            let Some(next) = next else { break };
            from = Some(next);
        }
        assert!(read == expected, "{path}");
    }
    // The first is within a character, and the others past the end.
    for (path, from) in [("a", 1), ("a", 80_003), ("b", 70_000), ("c", 1)] {
        let args = EntryInspectArgs {
            file: Some(path.to_owned()),
            from: Some(from),
            ..whole("t:local.mine")
        };
        let refused = asks(&home, args).await.unwrap_err();
        assert_eq!(refused.reason.as_str(), "piece_invalid", "{path} {from}");
    }

    let names: Vec<String> = (0..70).map(|at| format!("d/{at:02}")).collect();
    let more: Vec<_> = names.iter().map(|name| (name.as_str(), "")).collect();
    home.write("t:local.mine", 3, &more).await.unwrap();
    let (mut listed, mut after) = (Vec::new(), None);
    loop {
        let args = EntryInspectArgs {
            after,
            ..whole("t:local.mine")
        };
        let EntryInspectAnswer::Entry { source, .. } = asks(&home, args).await.unwrap() else {
            panic!("an entry")
        };
        let source = source.unwrap();
        listed.extend(source.files.into_iter().map(|it| it.path));
        if !source.more {
            break;
        }
        assert_eq!(listed.len(), 64);
        after = listed.last().cloned();
    }
    assert_eq!(listed[..3], ["a", "b", "c"]);
    assert_eq!(listed[3..], names);
}
