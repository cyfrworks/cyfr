// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Build orders, from a source to a version or to why there is none.

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use compendium::ops::build::{Build, BuildState};
use compendium::ops::source::Content;
use compendium::ops::{
    BuildCompile, BuildCompileAnswer, BuildCompileArgs, BuildHandlers, BuildToolchains,
    BuildToolchainsAnswer, BuildToolchainsArgs, BuildValidate, BuildValidateAnswer,
    BuildValidateArgs, EntryHandlers, EntryInspect, EntryInspectAnswer, EntryInspectArgs,
    SourceHandlers, SourceWrite, SourceWriteAnswer, SourceWriteArgs,
};
use compendium::testkit::FakeBuilds;
use compendium::{
    BuildOrder, BuildOutput, BuildRefusal, BuildRunner, Compendium, Provenance, Toolchain,
};
use prima::task::BoxFuture;
use prima::{Class, Refusal, RunId};
use sanctum::testing::{FakeCustody, NoQuota, athanor_of, people, person};
use sanctum::{RawCall, Sanctum};

use crate::seed::{EMPTY_WIT, component};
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
    let BuildCompileAnswer::Build(build) = BuildHandlers::compile(&*home.compendium, call).await?;
    Ok(build)
}

/// What stands of the last build of an entry, and the versions there are.
async fn stands(home: &Home, named: &str) -> (Option<(BuildState, Option<String>)>, usize) {
    let args = EntryInspectArgs {
        entry: entry(named),
        after: None,
        file: None,
        from: None,
        functions: None,
        log: None,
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
        (state, it.reason)
    });
    (state, versions.len())
}

async fn log(home: &Home, build: RunId) -> String {
    let args = EntryInspectArgs {
        entry: entry("r:local.made"),
        after: None,
        file: None,
        from: None,
        functions: None,
        log: Some(build),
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
    } = read.await.unwrap().provenance
    else {
        panic!("it was built")
    };
    assert_eq!(
        (build, source_revision, toolchain.as_str()),
        (of, 2, "rust")
    );
    assert!(toolchain_digest.is_some() && libraries.is_empty());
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
        file: None,
        from: None,
        functions: None,
        log: None,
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
        let ordered = BuildHandlers::compile(&*home.compendium, call)
            .await
            .unwrap();
        let BuildCompileAnswer::Build(build) = ordered;
        ids.push(build.build);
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
            .unwrap();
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
        let BuildCompileAnswer::Build(build) = serde_json::from_str(answer.get()).unwrap();
        build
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

    fn toolchains(&self) -> BoxFuture<'_, Result<Vec<Toolchain>, BuildRefusal>> {
        self.0.toolchains()
    }
}

/// Another Compendium over the same rows, as the next opening has it.
fn next(sanctum: &Arc<Sanctum>, builds: Arc<dyn BuildRunner>) -> Compendium {
    Compendium::new(sanctum.clone(), builds, Arc::new(NoQuota), Vec::new())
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

    next(&home.sanctum, builds.clone()).start();
    let ran = home.tasks.settle().await;
    assert_eq!(ran, ["compendium.recover", "compendium.build"]);
    let (state, versions) = stands(&home, "r:local.made").await;
    assert!(state.unwrap() == (BuildState::Built, None));
    assert_eq!((versions, home.heard().await.len()), (1, 1));
    // Nothing is left for the opening after it.
    next(&home.sanctum, builds).start();
    assert_eq!(home.tasks.settle().await, ["compendium.recover"]);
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
