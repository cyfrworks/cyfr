// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Build orders, from a source to a version or to why there is none.

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use arca::testkit::Clock;
use arca::{AthanorRead, Lane};
use compendium::ops::build::{Build, BuildState};
use compendium::ops::entry::BuildState as BuildStands;
use compendium::ops::source::Content;
use compendium::ops::{
    BuildCompile, BuildCompileAnswer, BuildCompileArgs, BuildHandlers, BuildToolchains,
    BuildToolchainsAnswer, BuildToolchainsArgs, BuildValidate, BuildValidateAnswer,
    BuildValidateArgs, EntryHandlers, EntryInspect, EntryInspectAnswer, EntryInspectArgs,
    SourceHandlers, SourceWrite, SourceWriteAnswer, SourceWriteArgs,
};
use compendium::ports::{Facts, Fences};
use compendium::testkit::FakeBuilds;
use compendium::{
    BuildOrder, BuildOutput, BuildRefusal, BuildRunner, Compendium, Provenance, Shipped, Toolchain,
};
use prima::task::BoxFuture;
use prima::{Class, Operation, Refusal, RunId};
use sanctum::testing::{
    Directory, FakeCustody, Inline, LiveGate, NoQuota, Parts, alice, athanor_of, closes_account,
    people, person,
};
use sanctum::{Admitted, Caller, Execution, ExecutionFences, RawCall, Sanctum};
use serde::Serialize;
use tokio::sync::Notify;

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
async fn stands(home: &Home, named: &str) -> (Option<(BuildState, Option<String>)>, usize) {
    let args = EntryInspectArgs {
        entry: entry(named),
        after: None,
        digest: None,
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
        digest: None,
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
        digest: None,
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

    fn toolchains(&self) -> BoxFuture<'_, Result<Vec<Toolchain>, BuildRefusal>> {
        self.0.toolchains()
    }
}

/// Another Compendium over the same rows, as the next opening has it.
fn next(sanctum: &Arc<Sanctum>, builds: Arc<dyn BuildRunner>) -> Compendium {
    Compendium::new(sanctum.clone(), builds, Arc::new(NoQuota), Vec::new())
}

/// Says so of what it builds with, and builds nothing.
struct Offers(Result<Vec<Toolchain>, BuildRefusal>);

impl BuildRunner for Offers {
    fn run(&self, _order: BuildOrder) -> BoxFuture<'_, Result<BuildOutput, BuildRefusal>> {
        Box::pin(async { Err(BuildRefusal::Unavailable) })
    }

    fn toolchains(&self) -> BoxFuture<'_, Result<Vec<Toolchain>, BuildRefusal>> {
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
    let BuildToolchainsAnswer::Toolchains { toolchains } = asked(Ok(Vec::new())).await.unwrap();
    assert!(toolchains.is_empty());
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

    fn toolchains(&self) -> BoxFuture<'_, Result<Vec<Toolchain>, BuildRefusal>> {
        self.0.toolchains()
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
        next(&home.sanctum, builds.clone()).start();
        home.tasks.settle().await;
        assert!(home.heard().await.is_empty());
        assert_eq!(lost.load(Ordering::SeqCst), 0, "they were asked about");

        next(&home.sanctum, builds.clone()).start();
        let ran = home.tasks.settle().await;
        assert_eq!(ran, ["compendium.recover", "compendium.build"]);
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
        next(&home.sanctum, builds).start();
        assert_eq!(home.tasks.settle().await, ["compendium.recover"]);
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

    fn toolchains(&self) -> BoxFuture<'_, Result<Vec<Toolchain>, BuildRefusal>> {
        self.0.toolchains()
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
        lost.store(before, Ordering::SeqCst);
        // Refused twice as it is run, and let in again from then on.
        let ran = home.tasks.settle().await;
        let twice = ["compendium.recover", "compendium.build", "compendium.build"];
        assert_eq!(ran, twice);
        assert_eq!(builds.1.load(Ordering::SeqCst), runs);

        next(&home.sanctum, builds.clone()).start();
        home.tasks.settle().await;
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

    fn toolchains(&self) -> BoxFuture<'_, Result<Vec<Toolchain>, BuildRefusal>> {
        self.0.toolchains()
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
        next(&home.sanctum, builds.clone()).start();
        let ran = home.tasks.settle().await;
        assert_eq!(ran, ["compendium.recover", "compendium.build"]);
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
        let compendium = Compendium::new(sanctum.clone(), builds, Arc::new(NoQuota), Vec::new());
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

    /// Her account is closed, and served again: she signs in anew.
    async fn comes_back(&mut self) {
        let sanctum = self.sanctum.clone();
        let closed = self.sanctum.store().write(Lane::Control, move |tx| {
            closes_account(&sanctum, tx, &alice().identifier)
        });
        closed.await.unwrap();
        self.who = signs_in(&self.sanctum, &alice()).await;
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
        (build.state, build.reason, versions.len())
    }
}

/// A build that was ordered before its person's account was closed, whether it
/// waits or runs as that happens, ends once she is back and stores nothing. One
/// she orders then is built.
#[tokio::test]
async fn a_build_from_before_its_person_s_account_was_closed_stores_nothing() {
    for runs in [false, true] {
        let of = FakeBuilds::sources(&sources(MANIFEST));
        let made = FakeBuilds::default().builds(of, Ok(output("built")));
        let builds = Arc::new(Held(made, AtomicUsize::new(0), Default::default()));
        let mut home = Live::new(builds.clone()).await;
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
        home.compiles().await;
        let (tasks, [held, goes]) = (home.tasks.clone(), &builds.2);
        if runs {
            let meanwhile = async {
                held.notified().await;
                home.comes_back().await;
                goes.notify_one();
            };
            tokio::join!(tasks.settle(), meanwhile);
        } else {
            home.comes_back().await;
            // Were it run, it would not be held back.
            goes.notify_one();
            tasks.settle().await;
        }
        assert_eq!(builds.1.load(Ordering::SeqCst), usize::from(runs));
        let (state, why, versions) = home.stands().await;
        assert!(state == BuildStands::Refused);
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
