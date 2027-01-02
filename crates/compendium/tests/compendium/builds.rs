// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Build orders, from a source to a version or to why there is none.

use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, OnceLock};

use arca::testkit::Clock;
use arca::{AthanorRead, Lane, Quota, StorageCeiling};
use compendium::ops::build::{Build, BuildState};
use compendium::ops::entry::{BuildState as BuildStands, Why};
use compendium::ops::source::Content;
use compendium::ops::{
    BuildCompile, BuildCompileAnswer, BuildCompileArgs, BuildHandlers, BuildToolchains,
    BuildToolchainsAnswer, BuildToolchainsArgs, BuildValidate, BuildValidateAnswer,
    BuildValidateArgs, EntryFork, EntryForkAnswer, EntryForkArgs, EntryHandlers, EntryInspect,
    EntryInspectAnswer, EntryInspectArgs, SourceHandlers, SourceWrite, SourceWriteAnswer,
    SourceWriteArgs,
};
use compendium::ports::{Facts, Fences};
use compendium::testkit::FakeBuilds;
use compendium::{
    BuildOrder, BuildOutput, BuildRefusal, BuildRunner, Compendium, Provenance, Shipped, Toolchain,
};
use prima::limits::CapacityCeiling;
use prima::task::{BoxFuture, Canceller, Exit};
use prima::{AthanorId, Class, Operation, Refusal, RunId};
use sanctum::testing::{
    self, Directory, FakeCustody, Inline, LiveGate, NoQuota, Outside, Parts, alice, athanor_of,
    closes_account, people, person,
};
use sanctum::{Admitted, Caller, Execution, ExecutionFences, RawCall, Sanctum};
use serde::Serialize;
use tokio::sync::Notify;

use crate::entries::At;
use crate::seed::{EMPTY_WIT, component, signs_in};
use crate::support::{Home, entry, me};

const MANIFEST: &str = r#"{"name":"made","publisher":"local","version":"1.0.0"}"#;
const CARGO: &str = "[package]\nname = \"made\"\n";

fn sources(manifest: &str) -> Vec<(String, Vec<u8>)> {
    let file = |path: &str, text: &str| (path.to_owned(), text.as_bytes().to_vec());
    vec![
        file("Cargo.toml", CARGO),
        file("cyfr-manifest.json", manifest),
    ]
}

fn output(mark: &str) -> Vec<(String, Vec<u8>)> {
    vec![
        ("reagent.wasm".to_owned(), component(mark)),
        ("Cargo.lock".to_owned(), b"lock".to_vec()),
        ("wit/world.wit".to_owned(), EMPTY_WIT.as_bytes().to_vec()),
    ]
}

/// A home whose builder answers `made` for the source of `r:local.made`.
async fn building(made: Result<Vec<(String, Vec<u8>)>, BuildRefusal>) -> Home {
    let sources = FakeBuilds::sources(&sources(MANIFEST));
    let builds = FakeBuilds::default().builds(sources, made);
    let home = Home::with(builds, &FakeCustody::default());
    let files = [("Cargo.toml", CARGO), ("cyfr-manifest.json", MANIFEST)];
    home.write("r:local.made", 0, &files).await.unwrap();
    home
}

async fn compile(home: &Home, named: &str, libraries: &[&str]) -> Result<Build, Refusal> {
    let args = BuildCompileArgs {
        entry: entry(named),
        libraries: Some(libraries.iter().map(|it| entry(it)).collect()),
    };
    let call = home.admit::<BuildCompile>(args).await;
    let answer = BuildHandlers::compile(&*home.compendium, call).await?;
    Ok(ordered(answer))
}

/// The build that was ordered, by a person, whom nobody asks.
fn ordered(answer: BuildCompileAnswer) -> Build {
    match answer {
        BuildCompileAnswer::Build(build) => build,
        BuildCompileAnswer::Asked { card } => panic!("{card} is asked"),
    }
}

/// What stands of the last build of an entry, and the versions there are.
/// By the name everybody knows it by.
fn why(why: Why) -> String {
    let named = serde_json::to_value(why).unwrap();
    named.as_str().unwrap().to_owned()
}

async fn stands(home: &Home, named: &str) -> (Option<(BuildState, Option<String>)>, usize) {
    let args = EntryInspectArgs {
        entry: entry(named),
        after: None,
        digest: None,
        file: None,
        from: None,
        functions: None,
        log: None,
        release: None,
        webhook: None,
    };
    let call = home.admit::<EntryInspect>(args).await;
    let answer = EntryHandlers::inspect(&*home.compendium, call)
        .await
        .unwrap();
    let EntryInspectAnswer::Entry {
        build, versions, ..
    } = answer
    else {
        panic!("an entry")
    };
    let state = build.map(|it| {
        use compendium::ops::entry::BuildState as State;
        let state = match it.state {
            State::Queued => BuildState::Queued,
            State::Running => BuildState::Running,
            State::Built => BuildState::Built,
            State::Refused => BuildState::Refused,
        };
        (state, it.reason.map(why))
    });
    (state, versions.len())
}

async fn log(home: &Home, build: RunId) -> String {
    let args = EntryInspectArgs {
        entry: entry("r:local.made"),
        after: None,
        digest: None,
        file: None,
        from: None,
        functions: None,
        log: Some(build),
        release: None,
        webhook: None,
    };
    let call = home.admit::<EntryInspect>(args).await;
    let answer = EntryHandlers::inspect(&*home.compendium, call)
        .await
        .unwrap();
    let EntryInspectAnswer::Log { text, .. } = answer else {
        panic!("a log")
    };
    text
}

#[tokio::test]
async fn a_build_is_ordered_runs_by_itself_and_stores_its_version() {
    let home = building(Ok(output("built"))).await;
    let build = compile(&home, "r:local.made", &[]).await.unwrap();
    assert!(build.state == BuildState::Queued);
    assert_eq!(build.entry, entry("r:local.made:1.0.0"));
    assert!(stands(&home, "r:local.made").await.0.unwrap().0 == BuildState::Queued);
    assert_eq!(home.tasks.settle().await, ["compendium.build"]);
    let (state, versions) = stands(&home, "r:local.made").await;
    assert!(state.unwrap() == (BuildState::Built, None));
    assert_eq!(versions, 1);
    let of = build.build;
    let read = home.read(athanor_of(me()), move |compendium, rows| {
        let entries = compendium.entries();
        // It is stored, and does not run until somebody chooses it.
        assert!(entries.runnable(rows, &entry("r:local.made")).is_err());
        entries.inspect(rows, &entry("r:local.made:1.0.0"))
    });
    let Provenance::Built {
        build,
        source_revision,
        toolchain,
        toolchain_digest,
        libraries,
        others,
    } = read.await.unwrap().provenance
    else {
        panic!("it was built")
    };
    assert_eq!(
        (build, source_revision, toolchain.as_str()),
        (of, 2, "rust")
    );
    assert!(toolchain_digest.is_some() && libraries.is_empty() && others.is_empty());
    assert_eq!(log(&home, of).await, "built 2 files\n");

    let heard = home.heard().await;
    let [(kind, said)] = heard.as_slice() else {
        panic!("{heard:?}")
    };
    assert_eq!(kind, "compendium.build.ended");
    assert_eq!(said["build"], of.to_string());
    assert_eq!(
        (&said["entry"], &said["built"]),
        (&"r:local.made:1.0.0".into(), &true.into())
    );
    // One version is made once.
    let refused = compile(&home, "r:local.made", &[])
        .await
        .map(drop)
        .unwrap_err();
    assert_eq!(refused.reason.as_str(), "version_exists");
}

/// A name and a version are one athanor's own: another builds the same with
/// other bytes, and neither is told of the other's by anything it asks.
#[tokio::test]
async fn two_athanors_build_the_same_version_with_other_bytes() {
    let [mine, theirs] = ["mine", "theirs"].map(|mark| {
        let cargo = format!("{CARGO}# {mark}\n");
        let files = [
            ("Cargo.toml", cargo.as_str()),
            ("cyfr-manifest.json", MANIFEST),
        ];
        files.map(|(path, text)| (path.to_owned(), text.as_bytes().to_vec()))
    });
    let builds = FakeBuilds::default()
        .builds(FakeBuilds::sources(&mine), Ok(output("mine")))
        .builds(FakeBuilds::sources(&theirs), Ok(output("theirs")));
    let home = Home::with(builds, &FakeCustody::default());
    let people = [me(), people().seated[1]];
    let whole = |named: &str| EntryInspectArgs {
        entry: entry(named),
        after: None,
        digest: None,
        file: None,
        from: None,
        functions: None,
        log: None,
        release: None,
        webhook: None,
    };
    let mut ids = Vec::new();
    for (of, files) in people.into_iter().zip([&mine, &theirs]) {
        let caller = person(of);
        // Whatever stands elsewhere, here there is no such entry, as there
        // is none of a name nobody has.
        let mut told = Vec::new();
        for named in ["r:local.made", "r:local.made:1.0.0", "r:local.never:1.0.0"] {
            let call = home.admit_as::<EntryInspect>(&caller, whole(named)).await;
            told.push(EntryHandlers::inspect(&*home.compendium, call).await.err());
        }
        assert!(told[0].is_some() && told.iter().all(|it| *it == told[0]));
        for (at, (path, bytes)) in (0..).zip(files) {
            let args = SourceWriteArgs {
                entry: entry("r:local.made"),
                at,
                path: path.clone(),
                content: Some(Content::Text(String::from_utf8(bytes.clone()).unwrap())),
                remove: None,
            };
            let call = home.admit_as::<SourceWrite>(&caller, args).await;
            let written = SourceHandlers::write(&*home.compendium, call).await;
            assert!(written.unwrap() == SourceWriteAnswer::Written { revision: at + 1 });
        }
        let args = BuildCompileArgs {
            entry: entry("r:local.made"),
            libraries: None,
        };
        let call = home.admit_as::<BuildCompile>(&caller, args).await;
        let answer = BuildHandlers::compile(&*home.compendium, call).await;
        ids.push(ordered(answer.unwrap()).build);
        home.tasks.settle().await;
    }
    let mut stored = Vec::new();
    for (of, other) in [(0, 1), (1, 0)] {
        let held = home.read(athanor_of(people[of]), |compendium, rows| {
            let entries = compendium.entries();
            entries.runnable(rows, &entry("r:local.made:1.0.0"))
        });
        let held = held.await.unwrap().artifact;
        stored.push((held.digest, home.compendium.entries().artifact(&held).await));
        // The other's build is no build here.
        let args = EntryInspectArgs {
            log: Some(ids[other]),
            ..whole("r:local.made")
        };
        let call = home
            .admit_as::<EntryInspect>(&person(people[of]), args)
            .await;
        let refused = EntryHandlers::inspect(&*home.compendium, call).await.err();
        assert_eq!(refused.unwrap().class, Class::NotFound);
    }
    assert_ne!(stored[0].0, stored[1].0);
    let bytes: Vec<_> = stored
        .into_iter()
        .map(|(_, bytes)| bytes.unwrap())
        .collect();
    assert_eq!(bytes, [component("mine"), component("theirs")]);
}

#[tokio::test]
async fn a_build_that_fails_says_why_and_stores_nothing() {
    let failed = BuildRefusal::Failed {
        log: "error[E0425]".to_owned(),
    };
    for (made, reason, said) in [
        (Err(failed), "failed", "error[E0425]"),
        (Err(BuildRefusal::Memory), "memory", ""),
        // A stranger's bytes like any other: no component, a WIT of another,
        // and a file nobody asked for.
        (
            Ok(vec![("reagent.wasm".to_owned(), b"no".to_vec())]),
            "reagent_invalid",
            "built 2 files\n",
        ),
        (
            Ok(output("x")[..2].to_vec()),
            "wit_invalid",
            "built 2 files\n",
        ),
        (
            Ok([output("x"), vec![("target/x".to_owned(), Vec::new())]].concat()),
            "output_invalid",
            "built 2 files\n",
        ),
    ] {
        let home = building(made).await;
        let build = compile(&home, "r:local.made", &[]).await.unwrap().build;
        home.tasks.settle().await;
        let (state, versions) = stands(&home, "r:local.made").await;
        let expected = (BuildState::Refused, Some(reason.to_owned()));
        assert!(state.unwrap() == expected, "{reason}");
        assert_eq!((versions, log(&home, build).await.as_str()), (0, said));
        let heard = home.heard().await;
        assert_eq!((heard.len(), &heard[0].1["built"]), (1, &false.into()));
        // The same version can be tried again.
        assert!(compile(&home, "r:local.made", &[]).await.is_ok());
    }
}

#[tokio::test]
async fn an_order_is_held_to_its_source_and_to_what_can_be_built_in() {
    let home = building(Ok(output("built"))).await;
    let refused = async |named: &str, libraries: &[&str]| {
        let refused = compile(&home, named, libraries).await.map(drop);
        refused.unwrap_err().reason.as_str().to_owned()
    };
    assert_eq!(refused("r:local.none", &[]).await, "entry_not_found");
    assert_eq!(refused("r:local.made:1.0.0", &[]).await, "source_versioned");
    assert_eq!(
        refused("r:local.made", &["r:local.http:2.0.4"]).await,
        "entry_not_found"
    );
    for wrong in [&["r:local.http"][..], &["t:local.canvas:0.15.6"]] {
        assert_eq!(refused("r:local.made", wrong).await, "library_invalid");
    }
    home.write("r:local.bare", 0, &[("a.rs", "")])
        .await
        .unwrap();
    assert_eq!(refused("r:local.bare", &[]).await, "manifest_missing");
    home.write("r:local.other", 0, &[("cyfr-manifest.json", MANIFEST)])
        .await
        .unwrap();
    assert_eq!(refused("r:local.other", &[]).await, "manifest_misnamed");

    // Whoever asks first is told the same without ordering anything.
    let validate = async |named: &str| {
        let args = BuildValidateArgs {
            entry: entry(named),
        };
        let call = home.admit::<BuildValidate>(args).await;
        BuildHandlers::validate(&*home.compendium, call).await
    };
    let valid = BuildValidateAnswer::Valid {
        entry: entry("r:local.made:1.0.0"),
        toolchain: "rust".to_owned(),
    };
    assert!(validate("r:local.made").await.unwrap() == valid);
    let BuildValidateAnswer::Invalid { reason, .. } = validate("r:local.bare").await.unwrap()
    else {
        panic!("it has no manifest")
    };
    assert_eq!(reason, "manifest_missing");
    let none = validate("r:local.none").await.map(drop).unwrap_err();
    assert_eq!(none.class, Class::NotFound);

    let call = home.admit::<BuildToolchains>(BuildToolchainsArgs {}).await;
    let BuildToolchainsAnswer::Toolchains { toolchains } =
        BuildHandlers::toolchains(&*home.compendium, call)
            .await
            .unwrap()
    else {
        panic!("it is known")
    };
    assert_eq!(toolchains.len(), 2);
    assert!(home.tasks.settle().await.is_empty());
}

#[tokio::test]
async fn a_library_is_built_in_by_what_it_hashes_to() {
    let home = building(Ok(output("built"))).await;
    let root = crate::seed::release("library", "lib", "1.0.0", "");
    let library = compendium::Shipped::read(&root, &entry("r:local.lib:1.0.0")).unwrap();
    home.fill(athanor_of(me()), std::slice::from_ref(&library))
        .await
        .unwrap();
    compile(&home, "r:local.made", &["r:local.lib:1.0.0"])
        .await
        .unwrap();
    home.tasks.settle().await;
    let read = home.read(athanor_of(me()), |compendium, rows| {
        compendium
            .entries()
            .inspect(rows, &entry("r:local.made:1.0.0"))
    });
    let Provenance::Built { libraries, .. } = read.await.unwrap().provenance else {
        panic!("it was built")
    };
    let embedded = compendium::Embedded {
        entry: library.entry().clone(),
        digest: library.artifact(),
    };
    assert_eq!(libraries, [embedded]);
}

/// A version that was built here with somebody else's library says whose code it has,
/// and so does a fork of theirs, and what is built with either: whoever is asked about
/// one is told, and it is not the tool that was made here alone.
#[tokio::test]
async fn what_is_made_here_of_the_code_of_others_says_whose_that_is() {
    let maker = compendium::Maker {
        registry: "https://registry.example".to_owned(),
        signer: Some(prima::digest::Digest::of(b"a key")),
    };
    for library in ["r:local.lib:1.0.0", "r:local.mine:1.0.0"] {
        let home = building(Ok(output("built"))).await;
        let root = crate::seed::release("library", "lib", "1.0.0", "");
        let theirs = compendium::Shipped::read(&root, &entry("r:local.lib:1.0.0")).unwrap();
        let from = Provenance::Pulled {
            registry: maker.registry.clone(),
            repository: "local/r/lib".to_owned(),
            digest: prima::digest::Digest::of(b"an image"),
            signature: Some("a bundle".to_owned()),
            signer: maker.signer,
        };
        let kept = compendium::testkit::keeps(&home.compendium, athanor_of(me()), theirs, from);
        kept.await.unwrap();
        let args = EntryForkArgs {
            entry: entry("r:local.lib:1.0.0"),
            into: entry("r:local.mine"),
        };
        let call = home.admit::<EntryFork>(args).await;
        EntryHandlers::fork(&*home.compendium, call).await.unwrap();
        compile(&home, "r:local.made", &[library]).await.unwrap();
        home.tasks.settle().await;

        for named in ["r:local.made", "r:local.mine", "r:local.lib"] {
            let of = entry(&format!("{named}:1.0.0"));
            let read = home.read(athanor_of(me()), move |compendium, rows| {
                compendium.entries().inspect(rows, &of)
            });
            let args = EntryInspectArgs {
                entry: entry(named),
                after: None,
                digest: None,
                file: None,
                from: None,
                functions: None,
                log: None,
                release: None,
                webhook: None,
            };
            let call = home.admit::<EntryInspect>(args).await;
            let told = EntryHandlers::inspect(&*home.compendium, call).await;
            let EntryInspectAnswer::Entry { versions, .. } = told.unwrap() else {
                panic!("it is there")
            };
            match read.await.unwrap().provenance {
                Provenance::Built { others, .. } | Provenance::Forked { others, .. } => {
                    assert_eq!(
                        Vec::from_iter(others),
                        std::slice::from_ref(&maker),
                        "{named} of {library}"
                    );
                    assert_eq!(versions[0].others, Some(vec![maker.to_string()]), "{named}");
                }
                // Theirs is from a registry, and says so itself.
                _ => assert_eq!((named, &versions[0].others), ("r:local.lib", &None)),
            }
        }
    }
}

/// What a run is told of it is counted from the bytes that were stored: no
/// order here named a library, and a fork's row says nothing of any.
#[tokio::test]
async fn a_reagent_is_run_with_as_many_built_in_as_its_bytes_have() {
    let embed = std::path::Path::new(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../tests/wasm/embed"
    ));
    let read = |path: &str| std::fs::read(embed.join(path)).unwrap();
    let outputs = [
        ("reagent.wasm", read("embedder.wasm")),
        ("Cargo.lock", b"lock".to_vec()),
        ("wit/embedder.wit", read("embedder/wit/embedder.wit")),
        (
            "wit/deps/embeds-1/indicators.wit",
            read("indicators/wit/indicators.wit"),
        ),
        ("wit/deps/embeds-2/stats.wit", read("stats/wit/stats.wit")),
    ];
    let outputs = outputs.map(|(path, bytes)| (path.to_owned(), bytes));
    let home = building(Ok(outputs.to_vec())).await;
    compile(&home, "r:local.made", &[]).await.unwrap();
    home.tasks.settle().await;
    let args = EntryForkArgs {
        entry: entry("r:local.made:1.0.0"),
        into: entry("r:local.mine"),
    };
    let call = home.admit::<EntryFork>(args).await;
    EntryHandlers::fork(&*home.compendium, call).await.unwrap();
    let plain = crate::seed::release("plain", "plain", "1.0.0", "");
    let plain = compendium::Shipped::read(&plain, &entry("r:local.plain:1.0.0")).unwrap();
    home.fill(athanor_of(me()), &[plain]).await.unwrap();
    for (named, built_in) in [("made", 2), ("mine", 2), ("plain", 0)] {
        let runs = home.read(athanor_of(me()), move |compendium, rows| {
            let named = entry(&format!("r:local.{named}:1.0.0"));
            compendium.entries().runnable(rows, &named)
        });
        assert_eq!(runs.await.unwrap().libraries, built_in, "{named}");
    }
}

#[tokio::test]
async fn a_tincture_that_nothing_makes_is_its_source() {
    let home = Home::new();
    let manifest = r#"{"name":"board","publisher":"local","version":"0.1.0","tincture":{"entry":"index.html"}}"#;
    let files = [
        ("cyfr-manifest.json", manifest),
        ("index.html", "<p>"),
        ("notes.ts", ""),
    ];
    home.write("t:local.board", 0, &files).await.unwrap();
    compile(&home, "t:local.board", &[]).await.unwrap();
    home.tasks.settle().await;
    let (state, versions) = stands(&home, "t:local.board").await;
    assert!(state.unwrap().0 == BuildState::Built);
    assert_eq!(versions, 1);
}

/// Who makes a tincture of their own from one a tool built has the source the
/// tool builds from while there is that one, and else the pages as they are,
/// which are built by nothing. Either is built again.
#[tokio::test]
async fn a_tincture_made_from_a_built_one_can_be_built() {
    let manifest = |name: &str, version: &str, tool: &str| {
        format!(
            r#"{{"name":"{name}","publisher":"local","tincture":{{{tool}"entry":"dist/index.html"}},"version":"{version}"}}"#
        )
    };
    let tool = r#""build":{"tool":"vite"},"#;
    let sources = |name: &str, version: &str| {
        [
            ("cyfr-manifest.json", manifest(name, version, tool)),
            ("package.json", "{}".to_owned()),
            ("src/main.ts", "let a: number;".to_owned()),
        ]
        .map(|(path, text)| (path.to_owned(), text.into_bytes()))
    };
    let pages = || Ok(vec![("dist/index.html".to_owned(), b"<p>".to_vec())]);
    let builds = FakeBuilds::default()
        .builds(FakeBuilds::sources(&sources("board", "0.1.0")), pages())
        .builds(FakeBuilds::sources(&sources("mine", "0.2.0")), pages());
    let home = Home::with(builds, &FakeCustody::default());
    let first = manifest("board", "0.1.0", tool);
    let files = [
        ("cyfr-manifest.json", first.as_str()),
        ("package.json", "{}"),
        ("src/main.ts", "let a: number;"),
    ];
    home.write("t:local.board", 0, &files).await.unwrap();
    compile(&home, "t:local.board", &[]).await.unwrap();
    home.tasks.settle().await;

    let forks = async |into: &str| {
        let args = EntryForkArgs {
            entry: entry("t:local.board:0.1.0"),
            into: entry(into),
        };
        let call = home.admit::<EntryFork>(args).await;
        let made = EntryHandlers::fork(&*home.compendium, call).await.unwrap();
        let EntryForkAnswer::Forked { source, .. } = made else {
            panic!("it is made")
        };
        source.unwrap()
    };
    let holds = async |named: &str| {
        let args = EntryInspectArgs {
            entry: entry(named),
            after: None,
            digest: None,
            file: None,
            from: None,
            functions: None,
            log: None,
            release: None,
            webhook: None,
        };
        let call = home.admit::<EntryInspect>(args).await;
        let answer = EntryHandlers::inspect(&*home.compendium, call).await;
        let EntryInspectAnswer::Entry { source, .. } = answer.unwrap() else {
            panic!("an entry")
        };
        let files = source.unwrap().files.into_iter();
        files.map(|file| file.path).collect::<Vec<_>>()
    };
    // Its own manifest at another version, as the copy has it.
    let rebuilds = async |named: &str, at: u64, has_tool: bool| {
        let asks = serde_json::json!({ "entry": named, "file": "cyfr-manifest.json" });
        let asks = serde_json::from_value(asks).unwrap();
        let call = home.admit::<EntryInspect>(asks).await;
        let read = EntryHandlers::inspect(&*home.compendium, call).await;
        let read = serde_json::to_value(read.unwrap()).unwrap();
        let manifest = read["file"]["content"]["text"].as_str().unwrap();
        assert_eq!(manifest.contains(r#""build""#), has_tool, "{manifest}");
        let manifest = manifest.replace("0.1.0", "0.2.0");
        let files = [("cyfr-manifest.json", manifest.as_str())];
        home.write(named, at, &files).await.unwrap();
        compile(&home, named, &[]).await.unwrap();
        home.tasks.settle().await;
        let (state, versions) = stands(&home, named).await;
        assert!(state.unwrap() == (BuildState::Built, None), "{named}");
        assert_eq!(versions, 2, "{named}");
    };

    let at = forks("t:local.mine").await;
    let whole = ["cyfr-manifest.json", "package.json", "src/main.ts"];
    assert_eq!(holds("t:local.mine").await, whole);
    rebuilds("t:local.mine", at, true).await;

    // What it was built from is there no more.
    let files = [("src/main.ts", "let b: string;")];
    home.write("t:local.board", 3, &files).await.unwrap();
    let at = forks("t:local.pages").await;
    let pages = ["cyfr-manifest.json", "dist/index.html", "package.json"];
    assert_eq!(holds("t:local.pages").await, pages);
    rebuilds("t:local.pages", at, false).await;
}

#[tokio::test]
async fn the_same_order_under_its_key_is_the_one_that_was_made() {
    let home = building(Ok(output("built"))).await;
    let me = sanctum::testing::person(me());
    let asks = async || {
        let args = BuildCompileArgs {
            entry: entry("r:local.made"),
            libraries: None,
        };
        let call = RawCall {
            idem: Some("one".to_owned()),
            ..RawCall::of(&args).unwrap()
        };
        let (first, again) = (home.compendium.clone(), home.compendium.clone());
        let answer = home.sanctum.gate().answer::<BuildCompile>(
            &me,
            call,
            |call| Box::pin(async move { BuildHandlers::compile(&*first, call).await }),
            |call| Box::pin(async move { BuildHandlers::compile_repeat(&*again, call).await }),
        );
        let answer = answer.await.unwrap();
        ordered(serde_json::from_str(answer.get()).unwrap())
    };
    let first = asks().await;
    home.tasks.settle().await;
    let again = asks().await;
    assert_eq!(first.build, again.build);
    assert!(again.state == BuildState::Built);
    assert!(home.tasks.settle().await.is_empty());
}

/// A builder that never answers the first order it is given, as one whose
/// home ended under it.
struct Ends(FakeBuilds, AtomicUsize);

impl BuildRunner for Ends {
    fn run(&self, order: BuildOrder) -> BoxFuture<'_, Result<BuildOutput, BuildRefusal>> {
        if self.1.fetch_add(1, Ordering::Relaxed) == 0 {
            return Box::pin(std::future::pending());
        }
        self.0.run(order)
    }

    fn toolchains(
        &self,
        athanor: AthanorId,
    ) -> BoxFuture<'_, Result<Option<Vec<Toolchain>>, BuildRefusal>> {
        self.0.toolchains(athanor)
    }
}

/// Another Compendium over the same rows, as the next opening has it.
fn next(sanctum: &Arc<Sanctum>, builds: Arc<dyn BuildRunner>) -> Compendium {
    Compendium::new(
        sanctum.clone(),
        builds,
        Arc::new(Outside::default()),
        Arc::new(NoQuota),
        Vec::new(),
    )
}

/// The work that goes on with what is left unended, of whoever started last.
fn goes_on(home: &Home) -> (Canceller, BoxFuture<'static, Exit>) {
    home.tasks.take("compendium.builds").unwrap()
}

/// Has it look once for what is open, and end.
async fn looks(home: &Home) {
    let (stops, work) = goes_on(home);
    stops.cancel();
    assert_eq!(work.await, Exit::Done);
}

/// The next opening goes on with what the one before it left. Answers what it
/// ran for that.
async fn opens(home: &Home, builds: Arc<dyn BuildRunner>) -> Vec<&'static str> {
    next(&home.sanctum, builds).start();
    looks(home).await;
    home.tasks.settle().await
}

/// Says so of what it builds with, and builds nothing.
struct Offers(Result<Option<Vec<Toolchain>>, BuildRefusal>);

impl BuildRunner for Offers {
    fn run(&self, _order: BuildOrder) -> BoxFuture<'_, Result<BuildOutput, BuildRefusal>> {
        Box::pin(async { Err(BuildRefusal::Unavailable) })
    }

    fn toolchains(
        &self,
        _athanor: AthanorId,
    ) -> BoxFuture<'_, Result<Option<Vec<Toolchain>>, BuildRefusal>> {
        let offered = self.0.clone();
        Box::pin(async { offered })
    }
}

/// A home that has no builder builds with nothing, and that is an answer. One
/// that has a builder which does not say is told that something is wrong.
#[tokio::test]
async fn a_home_with_no_builder_is_not_one_whose_builder_is_away() {
    let home = Home::new();
    let asked = async |offers| {
        let compendium = next(&home.sanctum, Arc::new(Offers(offers)));
        let call = home.admit::<BuildToolchains>(BuildToolchainsArgs {}).await;
        BuildHandlers::toolchains(&compendium, call).await
    };
    let BuildToolchainsAnswer::Toolchains { toolchains } =
        asked(Ok(Some(Vec::new()))).await.unwrap()
    else {
        panic!("it is known")
    };
    assert!(toolchains.is_empty());
    // Nor is one of which it is not settled yet who builds for this person.
    let unknown = asked(Ok(None)).await.unwrap();
    assert!(matches!(unknown, BuildToolchainsAnswer::Unknown {}));
    for why in [BuildRefusal::Unavailable, BuildRefusal::Timeout] {
        let refused = asked(Err(why)).await.map(drop).unwrap_err();
        let told = (refused.class, refused.reason.as_str());
        assert_eq!(told, (Class::Unavailable, "builds_unavailable"));
    }
}

#[tokio::test]
async fn an_order_the_last_opening_left_running_is_run_again() {
    let home = building(Ok(output("built"))).await;
    let sources = FakeBuilds::sources(&sources(MANIFEST));
    let made = FakeBuilds::default().builds(sources, Ok(output("built")));
    let builds = Arc::new(Ends(made, AtomicUsize::new(0)));
    let first = next(&home.sanctum, builds.clone());
    let args = BuildCompileArgs {
        entry: entry("r:local.made"),
        libraries: None,
    };
    let call = home.admit::<BuildCompile>(args).await;
    BuildHandlers::compile(&first, call).await.unwrap();
    let ran = home.tasks.settle();
    let within = std::time::Duration::from_millis(50);
    assert!(tokio::time::timeout(within, ran).await.is_err());
    assert!(stands(&home, "r:local.made").await.0.unwrap().0 == BuildState::Running);
    drop(first);

    let ran = opens(&home, builds.clone()).await;
    assert_eq!(ran, ["compendium.build"]);
    let (state, versions) = stands(&home, "r:local.made").await;
    assert!(state.unwrap() == (BuildState::Built, None));
    assert_eq!((versions, home.heard().await.len()), (1, 1));
    // Nothing is left for the opening after it.
    assert!(opens(&home, builds).await.is_empty());
}

/// Has the disk fill up while a build runs.
struct Fills(FakeBuilds, Clock, OnceLock<Arc<Sanctum>>);

impl BuildRunner for Fills {
    fn run(&self, order: BuildOrder) -> BoxFuture<'_, Result<BuildOutput, BuildRefusal>> {
        self.1.leave_free(0);
        arca::testkit::look_at_disk(self.2.get().unwrap().store());
        self.0.run(order)
    }

    fn toolchains(
        &self,
        athanor: AthanorId,
    ) -> BoxFuture<'_, Result<Option<Vec<Toolchain>>, BuildRefusal>> {
        self.0.toolchains(athanor)
    }
}

/// A home with no room left ends the builds that run in it, each with why it
/// made nothing, and whoever waits for one is told.
#[tokio::test]
async fn a_build_ends_on_a_disk_that_filled_up_meanwhile() {
    let failed = || BuildRefusal::Failed {
        log: "why".to_owned(),
    };
    for (made, why) in [
        (Err(failed()), "failed"),
        (Ok(output("built")), "storage_depleted"),
    ] {
        let of = FakeBuilds::sources(&sources(MANIFEST));
        let parts = Home::parts();
        let made = FakeBuilds::default().builds(of, made);
        let builds = Arc::new(Fills(made, parts.clock.clone(), OnceLock::new()));
        let home = Home::of(builds.clone(), parts);
        assert!(builds.2.set(home.sanctum.clone()).is_ok());
        let files = [("Cargo.toml", CARGO), ("cyfr-manifest.json", MANIFEST)];
        home.write("r:local.made", 0, &files).await.unwrap();
        compile(&home, "r:local.made", &[]).await.unwrap();
        home.tasks.settle().await;
        let (state, versions) = stands(&home, "r:local.made").await;
        assert!(state.unwrap() == (BuildState::Refused, Some(why.to_owned())));
        assert_eq!(versions, 0, "{why}");
        // Whoever waits for it is told once the home takes something on again.
        builds.1.leave_free(1 << 40);
        arca::testkit::look_at_disk(home.sanctum.store());
        assert_eq!(home.heard().await.len(), 1, "{why}");
    }
}

/// Two that were ordered of one source make one version, for which there is room
/// once. Both are built, and only what is not there yet is refused for want of
/// room.
#[tokio::test]
async fn a_build_whose_version_is_there_by_then_takes_no_room() {
    let next = MANIFEST.replace("1.0.0", "1.1.0");
    let large = |mark: &str| {
        let mut made = output(mark);
        let wit = made.iter_mut().find(|(path, _)| path.ends_with(".wit"));
        let more = format!("// {}\n", "x".repeat(100_000));
        wit.unwrap().1.extend(more.into_bytes());
        Ok(made)
    };
    let builds = FakeBuilds::default()
        .builds(FakeBuilds::sources(&sources(MANIFEST)), large("built"))
        .builds(FakeBuilds::sources(&sources(&next)), large("next"));
    let builds = Arc::new(builds);
    let parts = Home::parts();
    let clock = parts.clock.clone();
    let home = Home::of(builds.clone(), parts);
    let files = [("Cargo.toml", CARGO), ("cyfr-manifest.json", MANIFEST)];
    home.write("r:local.made", 0, &files).await.unwrap();
    let quota = Arc::new(At(150_000));
    let held = Compendium::new(
        home.sanctum.clone(),
        builds,
        Arc::new(Outside::default()),
        quota,
        Vec::new(),
    );
    let orders = async || {
        clock.advance_ms(1);
        let args = BuildCompileArgs {
            entry: entry("r:local.made"),
            libraries: None,
        };
        let call = home.admit::<BuildCompile>(args).await;
        BuildHandlers::compile(&held, call).await.map(drop).unwrap();
    };
    orders().await;
    orders().await;
    home.tasks.settle().await;
    let built = |heard: Vec<(String, serde_json::Value)>| {
        let said = heard.into_iter().map(|(_, said)| said["built"].clone());
        said.collect::<Vec<_>>()
    };
    assert_eq!(built(home.heard().await), [true, true]);
    let (state, versions) = stands(&home, "r:local.made").await;
    assert!(state.unwrap() == (BuildState::Built, None));
    assert_eq!(versions, 1);

    let files = [("cyfr-manifest.json", next.as_str())];
    home.write("r:local.made", 2, &files).await.unwrap();
    orders().await;
    home.tasks.settle().await;
    assert_eq!(built(home.heard().await), [false]);
    let full = Some("storage_quota_reached".to_owned());
    let (state, versions) = stands(&home, "r:local.made").await;
    assert!(state.unwrap() == (BuildState::Refused, full));
    assert_eq!(versions, 1);
}

/// What is left of the room as a build ends.
#[derive(Clone, Copy, PartialEq)]
enum Gone {
    Disk,
    Allowance,
}

/// Has the room go as it was asked for so many times: with the last of them
/// there is room for what came before it, and no more for anything.
struct FillsAt {
    asks: AtomicUsize,
    what: Gone,
    spent: Arc<AtomicBool>,
    clock: Clock,
    sanctum: Arc<Sanctum>,
}

impl Quota for FillsAt {
    fn ceiling(&self, _: AthanorId) -> BoxFuture<'_, Result<StorageCeiling, Refusal>> {
        if self.asks.fetch_sub(1, Ordering::SeqCst) == 1 {
            match self.what {
                Gone::Disk => {
                    self.clock.leave_free(0);
                    arca::testkit::look_at_disk(self.sanctum.store());
                }
                Gone::Allowance => self.spent.store(true, Ordering::SeqCst),
            }
        }
        // What was found before is held to what there is as it is stored.
        let spent = self.spent.clone();
        let ceiling = StorageCeiling::in_transaction(move |_| {
            Ok(match spent.load(Ordering::SeqCst) {
                true => CapacityCeiling::At(1),
                false => CapacityCeiling::Unlimited,
            })
        });
        Box::pin(async { Ok(ceiling) })
    }
}

/// The room goes once there was enough for what a build made, as its log is
/// kept. The build ends all the same, and is run once.
#[tokio::test(start_paused = true)]
async fn a_build_whose_room_went_as_it_ended_is_not_run_again() {
    for (what, why) in [
        (Gone::Disk, "storage_depleted"),
        (Gone::Allowance, "storage_quota_reached"),
    ] {
        let of = FakeBuilds::sources(&sources(MANIFEST));
        let made = FakeBuilds::default().builds(of, Ok(output("built")));
        let builds = Arc::new(Counts(Arc::new(made), AtomicUsize::new(0)));
        let parts = Home::parts();
        let clock = parts.clock.clone();
        let home = Home::of(builds.clone(), parts);
        let files = [("Cargo.toml", CARGO), ("cyfr-manifest.json", MANIFEST)];
        home.write("r:local.made", 0, &files).await.unwrap();
        let quota = Arc::new(FillsAt {
            // The copy of its sources, what it made and what its row keeps,
            // and its log.
            asks: AtomicUsize::new(4),
            what,
            spent: Arc::new(AtomicBool::new(false)),
            clock: clock.clone(),
            sanctum: home.sanctum.clone(),
        });
        let fills = Compendium::new(
            home.sanctum.clone(),
            builds.clone(),
            Arc::new(Outside::default()),
            quota.clone(),
            Vec::new(),
        );
        fills.start();
        let (_stops, mut work) = goes_on(&home);
        looked(&mut work).await;
        let args = BuildCompileArgs {
            entry: entry("r:local.made"),
            libraries: None,
        };
        let call = home.admit::<BuildCompile>(args).await;
        BuildHandlers::compile(&fills, call).await.unwrap();
        home.tasks.settle().await;
        let full = home.sanctum.store().reserve() == arca::ReserveState::Depleted;
        assert_eq!(full, what == Gone::Disk);
        assert_eq!(quota.spent.load(Ordering::SeqCst), what == Gone::Allowance);
        let (state, versions) = stands(&home, "r:local.made").await;
        assert!(state.unwrap() == (BuildState::Refused, Some(why.to_owned())));

        clock.leave_free(1 << 40);
        arca::testkit::look_at_disk(home.sanctum.store());
        for _ in 0..3 {
            waits(&mut work).await;
            assert!(home.tasks.settle().await.is_empty());
        }
        let heard = home.heard().await;
        assert_eq!((versions, heard.len()), (0, 1), "{why}");
        assert_eq!(heard[0].1["built"], false);
        assert_eq!(builds.1.load(Ordering::SeqCst), 1, "{why}");
    }
}

type Work = BoxFuture<'static, Exit>;

/// Has the work look at what is open, which it does as it is first polled.
async fn looked(work: &mut Work) {
    let moment = std::time::Duration::from_millis(1);
    assert!(tokio::time::timeout(moment, work).await.is_err());
}

/// Lets as much time pass as it waits before it looks again.
async fn waits(work: &mut Work) {
    let within = std::time::Duration::from_secs(31);
    assert!(tokio::time::timeout(within, work).await.is_err());
}

/// An order the home had no room to take up is taken up once it has, in the
/// same opening and with nothing else to have it look.
#[tokio::test(start_paused = true)]
async fn a_build_that_could_not_begin_is_gone_on_with_in_the_same_opening() {
    let of = FakeBuilds::sources(&sources(MANIFEST));
    let builds = FakeBuilds::default().builds(of, Ok(output("built")));
    let parts = Home::parts();
    let clock = parts.clock.clone();
    let home = Home::of(Arc::new(builds), parts);
    let files = [("Cargo.toml", CARGO), ("cyfr-manifest.json", MANIFEST)];
    home.write("r:local.made", 0, &files).await.unwrap();
    home.compendium.start();
    let (_stops, mut work) = goes_on(&home);
    // What it looks for as the home starts is over before there is an order.
    looked(&mut work).await;
    assert!(home.tasks.settle().await.is_empty());

    compile(&home, "r:local.made", &[]).await.unwrap();
    let leaves = |free| {
        clock.leave_free(free);
        arca::testkit::look_at_disk(home.sanctum.store());
    };
    leaves(0);
    home.tasks.settle().await;
    assert!(stands(&home, "r:local.made").await.0.unwrap().0 == BuildState::Queued);
    leaves(1 << 40);
    looked(&mut work).await;
    assert!(home.tasks.settle().await.is_empty(), "it waits a while");
    waits(&mut work).await;
    assert_eq!(home.tasks.settle().await, ["compendium.build"]);
    assert!(stands(&home, "r:local.made").await.0.unwrap().0 == BuildState::Built);
    assert_eq!(home.heard().await.len(), 1);
}

/// The home runs out of time at the one that is asked for whether a build may
/// go on, once.
struct Late(AtomicUsize);

impl ExecutionFences for Late {
    fn holds(&self, rows: &AthanorRead<'_, '_>, execution: Execution) -> Result<bool, Refusal> {
        if self.0.fetch_sub(1, Ordering::SeqCst) == 1 {
            return Err(arca::StoreError::Timeout.into());
        }
        Fences.holds(rows, execution)
    }
}

/// A write that ran out of time wrote nothing and says nothing of the build,
/// whether it was to begin it or to end it: it is gone on with by itself, and
/// comes to one version and one word of it.
#[tokio::test(start_paused = true)]
async fn a_build_the_home_had_no_time_for_is_gone_on_with_by_itself() {
    for at in [1, 2] {
        let of = FakeBuilds::sources(&sources(MANIFEST));
        let builds = FakeBuilds::default().builds(of, Ok(output("built")));
        let parts = Parts {
            fences: Arc::new(Late(AtomicUsize::new(at))),
            ..Home::parts()
        };
        let home = Home::of(Arc::new(builds), parts);
        let files = [("Cargo.toml", CARGO), ("cyfr-manifest.json", MANIFEST)];
        home.write("r:local.made", 0, &files).await.unwrap();
        home.compendium.start();
        let (_stops, mut work) = goes_on(&home);
        looked(&mut work).await;
        compile(&home, "r:local.made", &[]).await.unwrap();
        home.tasks.settle().await;
        assert!(home.heard().await.is_empty(), "{at}");
        let stood = stands(&home, "r:local.made").await.0.unwrap().0;
        let open = [BuildState::Queued, BuildState::Running][at - 1];
        assert!(stood == open, "{at}");

        looked(&mut work).await;
        waits(&mut work).await;
        assert_eq!(home.tasks.settle().await, ["compendium.build"]);
        let (state, versions) = stands(&home, "r:local.made").await;
        assert!(state.unwrap() == (BuildState::Built, None), "{at}");
        assert_eq!((versions, home.heard().await.len()), (1, 1), "{at}");
    }
}

/// Whoever is let in again hears what became of the build they ordered before
/// they were shut out, in the same opening, once. It is not run for that.
#[tokio::test]
async fn a_build_that_lapsed_ends_as_its_person_is_let_in_again() {
    let of = FakeBuilds::sources(&sources(MANIFEST));
    let made = FakeBuilds::default().builds(of, Ok(output("built")));
    let builds = Arc::new(Counts(Arc::new(made), AtomicUsize::new(0)));
    let home = Home::live(builds.clone(), Home::parts());
    testing::known(&home.sanctum, &[&home.me]).await;
    let files = [("Cargo.toml", CARGO), ("cyfr-manifest.json", MANIFEST)];
    home.write("r:local.made", 0, &files).await.unwrap();
    compile(&home, "r:local.made", &[]).await.unwrap();
    testing::deny(&home.sanctum, me()).await;
    home.tasks.settle().await;
    home.compendium.start();
    let (_stops, mut work) = goes_on(&home);
    looked(&mut work).await;
    home.tasks.settle().await;
    let ended = |heard: Vec<(String, serde_json::Value)>| {
        let ends = heard
            .into_iter()
            .filter(|(kind, _)| kind == "compendium.build.ended");
        ends.map(|(_, said)| said["built"].clone())
            .collect::<Vec<_>>()
    };
    assert!(ended(home.heard().await).is_empty());

    testing::readmit(&home.sanctum, me()).await;
    looked(&mut work).await;
    home.tasks.settle().await;
    let (state, versions) = stands(&home, "r:local.made").await;
    assert!(state.unwrap() == (BuildState::Refused, Some("abandoned".to_owned())));
    assert_eq!(ended(home.heard().await), [false]);
    // It is over, whoever's place in the home changes after.
    testing::deny(&home.sanctum, me()).await;
    testing::readmit(&home.sanctum, me()).await;
    looked(&mut work).await;
    assert!(home.tasks.settle().await.is_empty());
    assert!(ended(home.heard().await).is_empty());
    assert_eq!((versions, builds.1.load(Ordering::SeqCst)), (0, 0));
}

#[tokio::test]
async fn an_entry_is_not_removed_while_it_is_built() {
    let home = building(Ok(output("built"))).await;
    compile(&home, "r:local.made", &[]).await.unwrap();
    let args = compendium::ops::EntryRemoveArgs {
        entry: entry("r:local.made"),
    };
    let call = home
        .admit::<compendium::ops::EntryRemove>(args.clone())
        .await;
    let refused = home.compendium.entries().remove(call).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "entry_building");
    home.tasks.settle().await;
    let call = home.admit::<compendium::ops::EntryRemove>(args).await;
    assert!(home.compendium.entries().remove(call).await.is_ok());
}

/// Whether a build may go on, as its owner's rows say, but for as many times
/// as a test says it may not.
struct Loses(Arc<AtomicUsize>);

impl ExecutionFences for Loses {
    fn holds(&self, rows: &AthanorRead<'_, '_>, execution: Execution) -> Result<bool, Refusal> {
        let less = |times: usize| times.checked_sub(1);
        let lost = self.0.try_update(Ordering::SeqCst, Ordering::SeqCst, less);
        Ok(lost.is_err() && Fences.holds(rows, execution)?)
    }
}

/// Has the right of whoever ordered it end while a build runs.
struct Meanwhile(FakeBuilds, Arc<AtomicUsize>, usize);

impl BuildRunner for Meanwhile {
    fn run(&self, order: BuildOrder) -> BoxFuture<'_, Result<BuildOutput, BuildRefusal>> {
        self.1.store(self.2, Ordering::SeqCst);
        self.0.run(order)
    }

    fn toolchains(
        &self,
        athanor: AthanorId,
    ) -> BoxFuture<'_, Result<Option<Vec<Toolchain>>, BuildRefusal>> {
        self.0.toolchains(athanor)
    }
}

async fn remove(home: &Home, named: &str) -> Result<(), Refusal> {
    let args = compendium::ops::EntryRemoveArgs {
        entry: entry(named),
    };
    let call = home.admit::<compendium::ops::EntryRemove>(args).await;
    home.compendium.entries().remove(call).await.map(drop)
}

/// A right ends before a build begins or while it runs, with a key (which
/// refuses the build once, and its person's own rows are still theirs) or
/// with its person (which refuses that too, until they are let in again).
#[tokio::test]
async fn a_build_whose_right_ended_ends_and_holds_nobody_up() {
    for (before, meanwhile) in [(1, 0), (2, 0), (0, 1), (0, 2)] {
        let lost = Arc::new(AtomicUsize::new(0));
        let of = FakeBuilds::sources(&sources(MANIFEST));
        let made = FakeBuilds::default().builds(of, Ok(output("built")));
        let parts = Parts {
            fences: Arc::new(Loses(lost.clone())),
            ..Home::parts()
        };
        let clock = parts.clock.clone();
        let home = Home::of(Arc::new(Meanwhile(made, lost.clone(), meanwhile)), parts);
        let files = [("Cargo.toml", CARGO), ("cyfr-manifest.json", MANIFEST)];
        home.write("r:local.made", 0, &files).await.unwrap();

        // More of them than may be open at once.
        let mut ordered = Vec::new();
        for _ in 0..6 {
            clock.advance_ms(1);
            ordered.push(compile(&home, "r:local.made", &[]).await.unwrap().build);
            lost.store(before, Ordering::SeqCst);
            home.tasks.settle().await;
            lost.store(0, Ordering::SeqCst);
        }
        // Nothing it made is kept, and the entry can go.
        assert_eq!(stands(&home, "r:local.made").await.1, 0);
        if before.max(meanwhile) == 1 {
            let abandoned = BuildState::Refused;
            let (state, _) = stands(&home, "r:local.made").await;
            assert!(state.unwrap() == (abandoned, Some("abandoned".to_owned())));
        }
        remove(&home, "r:local.made").await.unwrap();
        // Whoever waits for any of them was told how it ended, once.
        let heard = home.heard().await;
        let told: Vec<_> = heard
            .iter()
            .map(|(_, said)| said["build"].clone())
            .collect();
        assert_eq!(
            told,
            ordered.iter().map(RunId::to_string).collect::<Vec<_>>()
        );
        for (kind, said) in &heard {
            assert_eq!(kind, "compendium.build.ended");
            assert_eq!(said["built"], false);
        }
    }
}

/// Whoever ordered it is let in no more, neither as it ends nor by the next
/// opening. Once they are, the opening after it ends the build by itself, and
/// says so once.
#[tokio::test]
async fn a_build_of_somebody_shut_out_ends_with_the_first_opening_that_lets_them_in() {
    for (before, meanwhile) in [(2, 0), (0, 2)] {
        let lost = Arc::new(AtomicUsize::new(0));
        let of = FakeBuilds::sources(&sources(MANIFEST));
        let made = FakeBuilds::default().builds(of, Ok(output("built")));
        let parts = Parts {
            fences: Arc::new(Loses(lost.clone())),
            ..Home::parts()
        };
        let builds = Arc::new(Meanwhile(made, lost.clone(), meanwhile));
        let home = Home::of(builds.clone(), parts);
        let files = [("Cargo.toml", CARGO), ("cyfr-manifest.json", MANIFEST)];
        home.write("r:local.made", 0, &files).await.unwrap();
        compile(&home, "r:local.made", &[]).await.unwrap();
        lost.store(before, Ordering::SeqCst);
        home.tasks.settle().await;
        assert!(home.heard().await.is_empty());

        // Still shut out.
        lost.store(1, Ordering::SeqCst);
        opens(&home, builds.clone()).await;
        assert!(home.heard().await.is_empty());
        assert_eq!(lost.load(Ordering::SeqCst), 0, "they were asked about");

        let ran = opens(&home, builds.clone()).await;
        assert_eq!(ran, ["compendium.build"]);
        let (state, versions) = stands(&home, "r:local.made").await;
        assert!(state.unwrap() == (BuildState::Refused, Some("abandoned".to_owned())));
        assert_eq!(versions, 0);
        let heard = home.heard().await;
        let [(kind, said)] = heard.as_slice() else {
            panic!("{heard:?}")
        };
        assert_eq!(kind, "compendium.build.ended");
        assert_eq!(said["built"], false);
        // Nothing is left for the opening after it.
        assert!(opens(&home, builds).await.is_empty());
        assert!(home.heard().await.is_empty());
    }
}

/// How often a build was run.
struct Counts(Arc<dyn BuildRunner>, AtomicUsize);

impl BuildRunner for Counts {
    fn run(&self, order: BuildOrder) -> BoxFuture<'_, Result<BuildOutput, BuildRefusal>> {
        self.1.fetch_add(1, Ordering::SeqCst);
        self.0.run(order)
    }

    fn toolchains(
        &self,
        athanor: AthanorId,
    ) -> BoxFuture<'_, Result<Option<Vec<Toolchain>>, BuildRefusal>> {
        self.0.toolchains(athanor)
    }
}

/// What an opening finds as it starts can be ordered in that very opening, by
/// a call that came before it looked. The build lapses before it is come to
/// the second time, and is not run then: it ends.
#[tokio::test]
async fn a_build_that_lapsed_is_not_run_by_whoever_found_it_before_it_did() {
    for (before, meanwhile, runs) in [(2, 0, 0), (0, 2, 1)] {
        let lost = Arc::new(AtomicUsize::new(0));
        let of = FakeBuilds::sources(&sources(MANIFEST));
        let made = FakeBuilds::default().builds(of, Ok(output("built")));
        let made = Meanwhile(made, lost.clone(), meanwhile);
        let builds = Arc::new(Counts(Arc::new(made), AtomicUsize::new(0)));
        let parts = Parts {
            fences: Arc::new(Loses(lost.clone())),
            ..Home::parts()
        };
        let home = Home::of(builds.clone(), parts);
        let files = [("Cargo.toml", CARGO), ("cyfr-manifest.json", MANIFEST)];
        home.write("r:local.made", 0, &files).await.unwrap();
        home.compendium.start();
        compile(&home, "r:local.made", &[]).await.unwrap();
        looks(&home).await;
        lost.store(before, Ordering::SeqCst);
        // Refused twice as it is run, and let in again from then on.
        let ran = home.tasks.settle().await;
        assert_eq!(ran, ["compendium.build", "compendium.build"]);
        assert_eq!(builds.1.load(Ordering::SeqCst), runs);

        opens(&home, builds.clone()).await;
        assert_eq!(builds.1.load(Ordering::SeqCst), runs);
        let (state, versions) = stands(&home, "r:local.made").await;
        assert!(state.unwrap() == (BuildState::Refused, Some("abandoned".to_owned())));
        assert_eq!(versions, 0);
        let heard = home.heard().await;
        let [(kind, said)] = heard.as_slice() else {
            panic!("{heard:?}")
        };
        assert_eq!(kind, "compendium.build.ended");
        assert_eq!(said["built"], false);
    }
}

/// Of two who come to one build at once, one runs it.
#[tokio::test]
async fn a_build_is_run_by_one_at_a_time() {
    let of = FakeBuilds::sources(&sources(MANIFEST));
    let made = FakeBuilds::default().builds(of, Ok(output("built")));
    let builds = Arc::new(Held(made, AtomicUsize::new(0), Default::default()));
    let home = Home::of(builds.clone(), Home::parts());
    let files = [("Cargo.toml", CARGO), ("cyfr-manifest.json", MANIFEST)];
    home.write("r:local.made", 0, &files).await.unwrap();
    home.compendium.start();
    compile(&home, "r:local.made", &[]).await.unwrap();
    looks(&home).await;
    let [held, goes] = &builds.2;
    let meanwhile = async {
        held.notified().await;
        // What the opening found is come to while the call's own is run.
        assert_eq!(home.tasks.settle().await, ["compendium.build"]);
        assert_eq!(builds.1.load(Ordering::SeqCst), 1);
        assert!(stands(&home, "r:local.made").await.0.unwrap().0 == BuildState::Running);
        goes.notify_one();
    };
    tokio::join!(home.tasks.settle(), meanwhile);
    assert_eq!(builds.1.load(Ordering::SeqCst), 1);
    let (state, versions) = stands(&home, "r:local.made").await;
    assert!(state.unwrap() == (BuildState::Built, None));
    assert_eq!((versions, home.heard().await.len()), (1, 1));
}

/// Holds back the first build it is given until a test lets it go.
struct Held(FakeBuilds, AtomicUsize, [Notify; 2]);

impl BuildRunner for Held {
    fn run(&self, order: BuildOrder) -> BoxFuture<'_, Result<BuildOutput, BuildRefusal>> {
        let is_first = self.1.fetch_add(1, Ordering::SeqCst) == 0;
        let ran = self.0.run(order);
        Box::pin(async move {
            if is_first {
                self.2[0].notify_one();
                self.2[1].notified().await;
            }
            ran.await
        })
    }

    fn toolchains(
        &self,
        athanor: AthanorId,
    ) -> BoxFuture<'_, Result<Option<Vec<Toolchain>>, BuildRefusal>> {
        self.0.toolchains(athanor)
    }
}

/// Of two builds of an entry the one ordered last ends first. The other holds
/// the entry all the same, and once the entry is gone nothing brings it back.
#[tokio::test]
async fn no_build_brings_back_an_entry_that_was_removed() {
    let of = FakeBuilds::sources(&sources(MANIFEST));
    let made = FakeBuilds::default().builds(of, Ok(output("built")));
    let builds = Arc::new(Held(made, AtomicUsize::new(0), Default::default()));
    let parts = Home::parts();
    let clock = parts.clock.clone();
    let home = Home::of(builds.clone(), parts);
    let files = [("Cargo.toml", CARGO), ("cyfr-manifest.json", MANIFEST)];
    home.write("r:local.made", 0, &files).await.unwrap();
    compile(&home, "r:local.made", &[]).await.unwrap();
    let [held, goes] = &builds.2;
    let meanwhile = async {
        held.notified().await;
        // The one ordered last is told by when it was.
        clock.advance_ms(1);
        compile(&home, "r:local.made", &[]).await.unwrap();
        assert_eq!(home.tasks.settle().await, ["compendium.build"]);
        let (last, versions) = stands(&home, "r:local.made").await;
        assert!(last.unwrap().0 == BuildState::Built && versions == 1);
        let refused = remove(&home, "r:local.made").await.unwrap_err();
        assert_eq!(refused.reason.as_str(), "entry_building");

        // The first is run again and ends, as the next opening has it, and
        // the entry goes. What the first came to all along is of nothing.
        let ran = opens(&home, builds.clone()).await;
        assert_eq!(ran, ["compendium.build"]);
        remove(&home, "r:local.made").await.unwrap();
        goes.notify_one();
    };
    tokio::join!(home.tasks.settle(), meanwhile);
    let read = home.read(athanor_of(me()), |compendium, rows| {
        compendium
            .entries()
            .inspect(rows, &entry("r:local.made:1.0.0"))
    });
    assert_eq!(read.await.unwrap_err().class, Class::NotFound);
}

/// A person may have made the very version a release ships. Theirs stays, and
/// the rest of the release is stored all the same.
#[tokio::test]
async fn a_version_of_ones_own_does_not_stop_a_release() {
    let home = building(Ok(output("built"))).await;
    compile(&home, "r:local.made", &[]).await.unwrap();
    home.tasks.settle().await;
    let athanor = athanor_of(me());
    let follow = async |shipped: Vec<Shipped>| {
        let filling = home.compendium.seed().stage(athanor, &shipped).await;
        let (filling, compendium) = (filling.unwrap(), home.compendium.clone());
        let followed = home.sanctum.store().write(arca::Lane::Normal, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            compendium.seed().follow(tx, &grant, &shipped, filling)
        });
        followed.await
    };
    let read = |of: &str, named: &str| {
        let root = crate::seed::release(of, named, "1.0.0", "");
        Shipped::read(&root, &entry(&format!("r:local.{named}:1.0.0"))).unwrap()
    };
    let release = vec![read("next", "made"), read("next", "new")];
    let stored = follow(release).await.unwrap();
    let new = compendium::VersionId::of(&entry("r:local.new:1.0.0")).unwrap();
    assert_eq!(stored, [new]);
    let held = home.read(athanor, |compendium, rows| {
        let entries = compendium.entries();
        let made = entries.inspect(rows, &entry("r:local.made:1.0.0"))?;
        let artifact = entries
            .runnable(rows, &entry("r:local.made:1.0.0"))?
            .artifact;
        entries.inspect(rows, &entry("r:local.new:1.0.0"))?;
        Ok((made.provenance, artifact.digest))
    });
    let (provenance, artifact) = held.await.unwrap();
    assert!(matches!(provenance, Provenance::Built { .. }));
    assert_eq!(artifact, prima::digest::Digest::of(&component("built")));
    // What a release shipped before is never another thing in the next.
    let refused = follow(vec![read("other", "new")]).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "version_immutable");
}

/// A home whose Gate decides by its own rows, and whoever signs in to it.
struct Live {
    sanctum: Arc<Sanctum>,
    compendium: Arc<Compendium>,
    tasks: Arc<Inline>,
    clock: Clock,
    who: Caller,
}

impl Live {
    async fn new(builds: Arc<dyn BuildRunner>) -> Self {
        let tasks = Arc::new(Inline::default());
        let parts = Parts {
            entries: Arc::new(Facts),
            fences: Arc::new(Fences),
            directory: Arc::new(Directory::holding(&[&alice()])),
            catalog: compendium::ops::declare(prima::Catalog::default()),
            tasks: tasks.clone(),
            ..Parts::default()
        };
        let clock = parts.clock.clone();
        let sanctum = Arc::new(LiveGate.sanctum(parts.with_domains(&[compendium::DOMAIN])));
        let (outside, quota) = (Arc::new(Outside::default()), Arc::new(NoQuota));
        let compendium = Compendium::new(sanctum.clone(), builds, outside, quota, Vec::new());
        let who = signs_in(&sanctum, &alice()).await;
        Self {
            sanctum,
            compendium: Arc::new(compendium),
            tasks,
            clock,
            who,
        }
    }

    async fn admits<O: Operation<Args: Serialize>>(&self, args: O::Args) -> Admitted<O> {
        let raw = RawCall::of(&args).unwrap();
        let admitted = self.sanctum.gate().admit(&self.who, raw).await;
        admitted.unwrap_or_else(|why| panic!("{}: {why}", O::NAME))
    }

    /// Orders a build, some time after whatever was ordered before.
    async fn compiles(&self) {
        self.clock.advance_ms(1);
        let args = BuildCompileArgs {
            entry: entry("r:local.made"),
            libraries: None,
        };
        let call = self.admits::<BuildCompile>(args).await;
        ordered(
            BuildHandlers::compile(&*self.compendium, call)
                .await
                .unwrap(),
        );
    }

    /// Her account is closed.
    async fn is_closed(&self) {
        let sanctum = self.sanctum.clone();
        let closed = self.sanctum.store().write(Lane::Control, move |tx| {
            closes_account(&sanctum, tx, &alice().identifier)
        });
        closed.await.unwrap();
    }

    /// It is served again, and she signs in anew.
    async fn comes_back(&mut self) {
        self.who = signs_in(&self.sanctum, &alice()).await;
    }

    /// A home with the source of `r:local.made`, whose first build is held back
    /// as `Held` says.
    async fn writes(builds: Arc<Held>) -> Self {
        let home = Self::new(builds).await;
        let files = [("Cargo.toml", CARGO), ("cyfr-manifest.json", MANIFEST)];
        for (at, (path, text)) in (0..).zip(files) {
            let args = SourceWriteArgs {
                entry: entry("r:local.made"),
                at,
                path: path.to_owned(),
                content: Some(Content::Text(text.to_owned())),
                remove: None,
            };
            let call = home.admits::<SourceWrite>(args).await;
            let written = SourceHandlers::write(&*home.compendium, call).await;
            assert!(written.is_ok());
        }
        home
    }

    /// How the last build stands and why, and how many versions there are.
    async fn stands(&self) -> (BuildStands, Option<String>, usize) {
        let args = EntryInspectArgs {
            entry: entry("r:local.made"),
            after: None,
            digest: None,
            file: None,
            from: None,
            functions: None,
            log: None,
            release: None,
            webhook: None,
        };
        let call = self.admits::<EntryInspect>(args).await;
        let answer = EntryHandlers::inspect(&*self.compendium, call).await;
        let EntryInspectAnswer::Entry {
            build, versions, ..
        } = answer.unwrap()
        else {
            panic!("an entry")
        };
        let build = build.expect("it was ordered");
        (build.state, build.reason.map(why), versions.len())
    }
}

fn held() -> Arc<Held> {
    let of = FakeBuilds::sources(&sources(MANIFEST));
    let made = FakeBuilds::default().builds(of, Ok(output("built")));
    Arc::new(Held(made, AtomicUsize::new(0), Default::default()))
}

/// A build that was ordered before its person's account was closed, whether it
/// waits or runs as that happens, ends and stores nothing: at once, also while
/// the account is closed still, and as well where it is come to only once she is
/// back. One she orders then is built.
#[tokio::test]
async fn a_build_from_before_its_person_s_account_was_closed_stores_nothing() {
    for (runs, is_back) in [(false, true), (true, true), (false, false), (true, false)] {
        let builds = held();
        let mut home = Live::writes(builds.clone()).await;
        home.compiles().await;
        let (tasks, [held, goes]) = (home.tasks.clone(), &builds.2);
        if runs {
            let meanwhile = async {
                held.notified().await;
                home.is_closed().await;
                if is_back {
                    home.comes_back().await;
                }
                goes.notify_one();
            };
            tokio::join!(tasks.settle(), meanwhile);
        } else {
            home.is_closed().await;
            if is_back {
                home.comes_back().await;
            }
            // Were it run, it would not be held back.
            goes.notify_one();
            tasks.settle().await;
        }
        home.comes_back().await;
        assert_eq!(builds.1.load(Ordering::SeqCst), usize::from(runs));
        let (state, why, versions) = home.stands().await;
        assert!(state == BuildStands::Refused, "{runs} {is_back}");
        assert_eq!((why.as_deref(), versions), (Some("abandoned"), 0));

        // The first that is run is held back, which this may be.
        goes.notify_one();
        home.compiles().await;
        tasks.settle().await;
        let (state, _, versions) = home.stands().await;
        assert!(state == BuildStands::Built);
        assert_eq!(versions, 1);
    }
}

/// As many as may be open at once were ordered before, and nobody has come to
/// any of them yet: they take no place of one she orders once she is back, and
/// whoever comes to them then runs none. Those she orders now take theirs.
#[tokio::test]
async fn builds_from_before_a_closing_take_no_place() {
    let builds = held();
    let mut home = Live::writes(builds.clone()).await;
    let full = async |home: &Live| {
        let args = BuildCompileArgs {
            entry: entry("r:local.made"),
            libraries: None,
        };
        let call = home.admits::<BuildCompile>(args).await;
        let refused = BuildHandlers::compile(&*home.compendium, call).await;
        let refused = refused.map(drop).unwrap_err();
        assert_eq!(refused.reason.as_str(), "builds_open");
    };
    for _ in 0..4 {
        home.compiles().await;
    }
    full(&home).await;
    home.is_closed().await;
    home.comes_back().await;
    for _ in 0..4 {
        home.compiles().await;
    }
    full(&home).await;
    builds.2[1].notify_one();
    home.tasks.settle().await;
    // The first of hers makes the version, and the others find it there.
    assert_eq!(builds.1.load(Ordering::SeqCst), 4);
    let (_, _, versions) = home.stands().await;
    assert_eq!(versions, 1);
}
