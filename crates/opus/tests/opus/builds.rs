// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Builds on the builds role of a Locus: what a home asks it and takes from
//! it, and an order of Compendium's from its source to its version.

use std::fmt::{Debug, Display};
use std::sync::Arc;
use std::time::Duration;

use compendium::ops::build::{Build, BuildState};
use compendium::ops::source::Content;
use compendium::ops::{
    BuildCompile, BuildCompileAnswer, BuildCompileArgs, BuildHandlers, BuildToolchains,
    BuildToolchainsAnswer, BuildToolchainsArgs, EntryHandlers, EntryInspect, EntryInspectAnswer,
    EntryInspectArgs, SourceHandlers, SourceWrite, SourceWriteAnswer, SourceWriteArgs,
};
use compendium::{
    BuildOrder, BuildRefusal, BuildRunner, Compendium, Embedded, Library, Provenance,
};
use opus::ports::BuildClient;
use opus::testkit::locus::builds::{BuildsRole, Reply};
use opus::testkit::locus::homes::{Homes, home};
use opus::testkit::locus::runtime::Runtime;
use opus::{LocusClient, LocusEndpoint};
use prima::digest::Digest;
use prima::entry::EntryKind;
use prima::locus::worker::Root;
use prima::testkit::vectors;
use prima::{AthanorId, Catalog, EntryRef, HomeId, Operation, RunId, Secret};
use sanctum::testing::{AllowGate, Inline, NoQuota, Outside, Parts, athanor_of, people, person};
use sanctum::{Admitted, RawCall, Sanctum};
use serde::Serialize;
use tokio::time::Instant;

use crate::support;

type Files = Vec<(String, Vec<u8>)>;

/// A component that does nothing, and the WIT that says so.
const COMPONENT: &[u8] = b"\0asm\x0d\0\x01\0";
const EMPTY: &str = "package local:empty;\nworld empty {}\n";
const MANIFEST: &str = r#"{"name":"made","publisher":"local","version":"1.0.0"}"#;
const CARGO: &str = "[package]\nname = \"made\"\n";

static_assertions::assert_not_impl_any!(LocusEndpoint: Debug, Display, Serialize);

fn entry(text: &str) -> EntryRef {
    EntryRef::parse(text).unwrap()
}

fn files(listed: &[(&str, &[u8])]) -> Files {
    let file = |(path, bytes): &(&str, &[u8])| ((*path).to_owned(), bytes.to_vec());
    listed.iter().map(file).collect()
}

/// What a build of a reagent makes.
pub(crate) fn made() -> Files {
    files(&[
        ("reagent.wasm", COMPONENT),
        ("Cargo.lock", b"lock"),
        ("wit/world.wit", EMPTY.as_bytes()),
    ])
}

/// Whose builds they are.
fn whose() -> AthanorId {
    athanor_of(people().seated[0])
}

pub(crate) fn order(kind: EntryKind) -> BuildOrder {
    BuildOrder {
        build: RunId::mint(1, [1; 10]),
        athanor: whose(),
        kind,
        toolchain: match kind {
            EntryKind::Reagent => "rust".to_owned(),
            EntryKind::Tincture => "javascript".to_owned(),
            EntryKind::Scroll => "static".to_owned(),
        },
        sources: Digest::of(b"sources"),
        files: files(&[("Cargo.toml", CARGO.as_bytes()), ("src/lib.rs", b"")]),
        libraries: Vec::new(),
    }
}

/// A Locus whose builds role is at `builds`, or that has none.
fn locus(builds: Option<String>) -> LocusEndpoint {
    LocusEndpoint {
        dial: Arc::new(Runtime::nowhere()),
        service: support::SERVICE.to_owned(),
        root: support::root(),
        builds,
        backends: None,
    }
}

fn client(endpoint: Option<LocusEndpoint>) -> BuildClient {
    BuildClient::new(Arc::new(LocusClient::new(home(), endpoint)))
}

#[tokio::test]
async fn an_order_reaches_the_role_whole_and_its_files_come_back() {
    let role = BuildsRole::start().await;
    let reply = Reply::built(made()).saying("compiling", "Compiling made v1.0.0");
    role.replies(reply.saying("output", "Finished"));
    let library = Library {
        entry: entry("r:local.lib:1.0.0"),
        digest: Digest::of(b"lib"),
        component: b"lib".to_vec(),
        wit: files(&[
            ("lib.wit", b"package a:b;"),
            ("deps/c/c.wit", b"package c:d;"),
        ]),
    };
    let asked = BuildOrder {
        libraries: vec![library.clone()],
        ..order(EntryKind::Reagent)
    };
    let before = support::now_ms();
    let output = role.client(home()).run(asked.clone()).await.unwrap();
    let came = output.outputs.into_iter().map(|it| {
        assert_eq!(it.digest, Digest::of(&it.bytes));
        (it.path, it.bytes)
    });
    assert_eq!(came.collect::<Files>(), made());
    assert_eq!(
        output.log,
        "compiling: Compiling made v1.0.0\noutput: Finished\n"
    );
    let embedded = Embedded {
        entry: library.entry.clone(),
        digest: library.digest,
    };
    assert_eq!(output.libraries, [embedded]);
    // The role says nothing its toolchain hashes to.
    assert_eq!(output.toolchain, None);

    let ordered = role.ordered().await.unwrap();
    // It says which home asks, and names the athanor as that one does.
    assert_eq!(ordered.home, home());
    assert_eq!(ordered.athanor, asked.athanor.to_string());
    assert_eq!(ordered.kind, asked.kind);
    assert_eq!(ordered.files, asked.files);
    let [sent] = ordered.libraries.as_slice() else {
        panic!("one library")
    };
    assert_eq!(
        (&sent.reference, sent.digest),
        (&library.entry, library.digest)
    );
    assert_eq!(sent.component, library.component);
    assert_eq!(sent.wit, library.wit[..1], "its own package and no other");
    let deadline = ordered.deadline.as_u64().unwrap();
    let budget = deadline.checked_sub(before).unwrap();
    assert!((270_000..300_000).contains(&budget), "{budget}");
}

/// A file of many lines, over a socket that gives them in pieces of its own.
#[tokio::test]
async fn a_large_tincture_comes_as_it_was_made() {
    let role = BuildsRole::start().await;
    let page: Vec<u8> = (0..2 << 20).map(|at: u32| (at ^ (at >> 8)) as u8).collect();
    let made = files(&[
        ("app.js", &page),
        ("empty.txt", b""),
        ("index.html", b"<p>"),
    ]);
    role.replies(Reply::built(made.clone()));
    let output = role.client(home()).run(order(EntryKind::Tincture)).await;
    let came = output
        .unwrap()
        .outputs
        .into_iter()
        .map(|it| (it.path, it.bytes));
    assert!(came.collect::<Files>() == made);
}

/// Nothing builds a scroll, whatever an order for one says it is built with,
/// and the role hears of none.
#[tokio::test]
async fn an_order_for_a_scroll_never_reaches_the_role() {
    let role = BuildsRole::start().await;
    let builds = role.client(home());
    role.replies(Reply::built(made()));
    for toolchain in ["static", "rust", "javascript"] {
        let asked = BuildOrder {
            toolchain: toolchain.to_owned(),
            ..order(EntryKind::Scroll)
        };
        let refused = builds.run(asked).await.map(drop);
        assert_eq!(refused, Err(BuildRefusal::Unavailable), "{toolchain}");
    }
    // The first it hears of is the next, which has its one answer.
    let built = builds.run(order(EntryKind::Reagent)).await;
    assert!(built.is_ok());
    assert_eq!(role.ordered().await.unwrap().kind, EntryKind::Reagent);
}

#[tokio::test]
async fn each_refusal_of_the_role_is_its_own() {
    let role = BuildsRole::start().await;
    let builds = role.client(home());
    let words = vectors("locus_builds").section("statuses");
    let words = words.as_object().unwrap();
    assert_eq!(words.len(), 9);
    for word in words.keys() {
        let refusal = BuildRefusal::of(word).unwrap();
        // A home that the role does not take the word of is told no other than
        // one whose role is not there.
        let told = match word.as_str() {
            "unauthorized" => "unavailable",
            word => word,
        };
        // Before the build began, and once it had.
        role.replies(Reply::refused(refusal.clone()));
        role.replies(Reply::refused(refusal.clone()).saying("compiling", "error[E0425]"));
        for said in ["", "compiling: error[E0425]\n"] {
            let refused = builds.run(order(EntryKind::Reagent)).await.unwrap_err();
            assert_eq!(refused.word(), told);
            if let BuildRefusal::Failed { log } = refused {
                assert_eq!(log, format!("{said}the build failed (exit 101)\n"));
            }
        }
    }
}

/// The lines of a tincture of one file, `index.html`, whose result says of
/// it what a test says.
fn lies(digest: &Digest, size: u64) -> Vec<String> {
    let piece = r#"{"bytes":"PHA+","path":"index.html","seq":1,"type":"output","version":5}"#;
    let result = format!(
        r#"{{"language":"javascript","outputs":[{{"digest":"{digest}","path":"index.html","size":{size}}}],"target_type":"tincture","type":"result","version":5}}"#
    );
    vec![piece.to_owned(), result]
}

#[tokio::test]
async fn what_is_none_of_the_wires_is_no_build() {
    let role = BuildsRole::start().await;
    let builds = role.client(home());
    let run = async |lines: Vec<String>| {
        role.replies(Reply::lines(lines));
        builds.run(order(EntryKind::Tincture)).await.map(drop)
    };
    let honest = lies(&Digest::of(b"<p>"), 3);
    assert_eq!(run(honest.clone()).await, Ok(()));
    let many = |at: usize| {
        format!(r#"{{"bytes":"AA==","path":"{at}","seq":{at},"type":"output","version":5}}"#)
    };
    for (what, lines) in [
        ("a digest of other bytes", lies(&Digest::of(b"<b>"), 3)),
        ("a size of other bytes", lies(&Digest::of(b"<p>"), 4)),
        ("a file nobody named", {
            let mut lines = honest.clone();
            lines.insert(1, many(2));
            lines
        }),
        ("more files than a build has", (1..=501).map(many).collect()),
        // One byte past the longest line there is.
        ("a line past its bound", vec!["x".repeat(1_079_592)]),
        (
            "another version",
            vec![honest[1].replace("\"version\":5", "\"version\":6")],
        ),
        (
            "a refusal of another release, at its own version",
            vec![r#"{"class":"protocol_mismatch","reason":{"builder":4,"client":5},"type":"refusal","version":4}"#.to_owned()],
        ),
        ("no line of the wire", vec!["<html>".to_owned()]),
        ("another question's answer", {
            let of = r#"{"language":"rust","outputs":[{"digest":"D","path":"reagent.wasm","size":0}],"target_type":"reagent","type":"result","version":5}"#;
            vec![of.replace('D', &Digest::of(b"").to_string())]
        }),
    ] {
        assert_eq!(
            run(lines).await,
            Err(BuildRefusal::ProtocolMismatch),
            "{what}"
        );
    }
    // One that ends before it says what came of the build was cut short.
    let unended = honest[..1].to_vec();
    assert_eq!(run(unended).await, Err(BuildRefusal::Unavailable));
}

#[tokio::test]
async fn a_home_whose_role_is_not_there_builds_nothing() {
    let role = BuildsRole::start().await;
    role.replies(Reply::cut().saying("compiling", "Compiling made"));
    let cut = role.client(home()).run(order(EntryKind::Reagent)).await;
    assert_eq!(cut, Err(BuildRefusal::Unavailable));
    // A home that was given no builder builds with nothing, and says so
    // rather than that something is wrong.
    for builds in [client(None), client(Some(locus(None)))] {
        let refused = builds.run(order(EntryKind::Reagent)).await;
        assert_eq!(refused, Err(BuildRefusal::Unavailable));
        assert_eq!(builds.toolchains(whose()).await, Ok(Some(Vec::new())));
    }
    // Nobody listens there.
    let builds = client(Some(locus(Some("127.0.0.1:1".to_owned()))));
    let refused = builds.run(order(EntryKind::Reagent)).await;
    assert_eq!(refused, Err(BuildRefusal::Unavailable));
    assert_eq!(
        builds.toolchains(whose()).await,
        Err(BuildRefusal::Unavailable)
    );

    // Nothing is sent of an order that names another toolchain than its
    // kind's, or that the role would not read.
    let mistaken = BuildOrder {
        toolchain: "javascript".to_owned(),
        ..order(EntryKind::Reagent)
    };
    let refused = role.client(home()).run(mistaken).await;
    assert_eq!(refused, Err(BuildRefusal::Unavailable));
    let large = BuildOrder {
        files: files(&[("a", &vec![0; (1 << 20) + 1])]),
        ..order(EntryKind::Reagent)
    };
    let refused = role.client(home()).run(large).await;
    assert_eq!(refused, Err(BuildRefusal::Malformed));
}

/// It may be that the home signs with what was its secret, that the Locus has
/// not heard of it, or that nobody there can say. None of them is the order's
/// fault or the home's, and each is over once the Locus knows the home.
#[tokio::test]
async fn a_home_its_locus_does_not_know_is_told_that_nothing_builds_now() {
    let homes = Homes::default();
    let role = BuildsRole::of(homes.clone()).await;
    let builds = role.client(home());
    let unavailable = async |builds: &BuildClient| {
        let refused = builds.run(order(EntryKind::Reagent)).await;
        assert_eq!(refused, Err(BuildRefusal::Unavailable));
        // What it builds with is told to anybody.
        assert_eq!(builds.toolchains(whose()).await.unwrap().unwrap().len(), 2);
    };
    let stranger = LocusEndpoint {
        root: Root::new(Secret::new([1; 32])),
        ..locus(Some(role.address()))
    };
    unavailable(&client(Some(stranger))).await;
    let another = HomeId::mint([2; 10]);
    let another = LocusClient::new(another, Some(locus(Some(role.address()))));
    unavailable(&BuildClient::new(Arc::new(another))).await;
    homes.says_nothing_of(home());
    unavailable(&builds).await;
    homes.has(home(), [2; 32]);
    unavailable(&builds).await;
    homes.forgets(home());
    unavailable(&builds).await;
    // The first order it takes is the next, once it has the home again.
    homes.has(home(), support::ROOT);
    role.replies(Reply::built(made()));
    assert!(builds.run(order(EntryKind::Reagent)).await.is_ok());
}

#[tokio::test]
async fn a_build_that_says_nothing_more_is_let_go_after_its_time() {
    let role = BuildsRole::start().await;
    role.replies(Reply::silent().saying("compiling", "Compiling made"));
    let builds = role.client(home());
    {
        let mut run = builds.run(order(EntryKind::Reagent));
        tokio::select! {
            _ = &mut run => panic!("nothing ended it"),
            ordered = role.ordered() => assert!(ordered.is_some()),
        }
        // From here nothing happens but the time passing.
        tokio::time::pause();
        let from = Instant::now();
        assert_eq!(run.await, Err(BuildRefusal::Timeout));
        let waited = from.elapsed();
        assert!(waited > Duration::from_secs(270), "{waited:?}");
        assert!(waited < Duration::from_secs(290), "{waited:?}");
    }
    // The role is told by the connection's end.
    role.let_go().await;

    // One that takes a connection and answers nothing is asked no longer
    // than a person waits.
    let deaf = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let builds = deaf.local_addr().unwrap().to_string();
    let from = Instant::now();
    let asked = client(Some(locus(Some(builds)))).toolchains(whose()).await;
    assert_eq!(asked, Err(BuildRefusal::Unavailable));
    assert!(from.elapsed() < Duration::from_secs(10));
}

#[tokio::test]
async fn a_home_offers_what_its_role_has() {
    let role = BuildsRole::start().await;
    let builds = role.client(home());
    let both = builds.toolchains(whose()).await.unwrap().unwrap();
    let names: Vec<_> = both.iter().map(|it| it.name.as_str()).collect();
    assert_eq!(names, vectors("locus_builds").texts("languages"));
    assert_ne!(both[0].digest, both[1].digest);
    // Each is the same for as long as the role says the same of it.
    role.lacks("rust");
    assert_eq!(
        builds.toolchains(whose()).await.unwrap().unwrap(),
        both[1..]
    );
    let refused = builds.run(order(EntryKind::Reagent)).await;
    assert_eq!(refused, Err(BuildRefusal::Unavailable));
}

/// A home whose Compendium has its orders run on a Locus.
struct Builds {
    sanctum: Arc<Sanctum>,
    compendium: Arc<Compendium>,
    tasks: Arc<Inline>,
    role: BuildsRole,
}

impl Builds {
    /// One with the source of `r:local.made`.
    async fn open() -> Self {
        let tasks = Arc::new(Inline::default());
        let parts = Parts {
            tasks: tasks.clone(),
            catalog: compendium::ops::declare(Catalog::default()),
            entries: Arc::new(compendium::ports::Facts),
            fences: Arc::new(compendium::ports::Fences),
            ..Parts::default()
        };
        let parts = parts.with_domains(&[compendium::DOMAIN]);
        let sanctum = Arc::new(AllowGate::default().sanctum(parts));
        let role = BuildsRole::start().await;
        let this = Self {
            compendium: Self::compendium(&sanctum, &role),
            sanctum,
            tasks,
            role,
        };
        for (at, (path, text)) in
            (0..).zip([("Cargo.toml", CARGO), ("cyfr-manifest.json", MANIFEST)])
        {
            let args = SourceWriteArgs {
                entry: entry("r:local.made"),
                at,
                path: path.to_owned(),
                content: Some(Content::Text(text.to_owned())),
                remove: None,
            };
            let call = this.admit::<SourceWrite>(args).await;
            let written = SourceHandlers::write(&*this.compendium, call).await;
            assert!(written.unwrap() == SourceWriteAnswer::Written { revision: at + 1 });
        }
        this
    }

    /// A Compendium over the rows of `sanctum`, as an opening has it.
    fn compendium(sanctum: &Arc<Sanctum>, role: &BuildsRole) -> Arc<Compendium> {
        let builds = role.client(sanctum.store().home());
        let quota = Arc::new(NoQuota);
        Arc::new(Compendium::new(
            sanctum.clone(),
            builds,
            Arc::new(Outside::default()),
            quota,
            Vec::new(),
        ))
    }

    async fn admit<O: Operation<Args: Serialize>>(&self, args: O::Args) -> Admitted<O> {
        let raw = RawCall::of(&args).unwrap();
        let me = person(people().seated[0]);
        let admitted = self.sanctum.gate().admit(&me, raw);
        admitted
            .await
            .unwrap_or_else(|why| panic!("{}: {why}", O::NAME))
    }

    async fn compile(&self) -> Build {
        let args = BuildCompileArgs {
            entry: entry("r:local.made"),
            libraries: None,
        };
        let call = self.admit::<BuildCompile>(args).await;
        let ordered = BuildHandlers::compile(&*self.compendium, call).await;
        let BuildCompileAnswer::Build(build) = ordered.unwrap() else {
            panic!("its person builds, and is asked nothing");
        };
        assert!(build.state == BuildState::Queued);
        build
    }

    async fn inspect(&self, log: Option<RunId>) -> EntryInspectAnswer {
        let args = EntryInspectArgs {
            entry: entry("r:local.made"),
            after: None,
            digest: None,
            file: None,
            from: None,
            functions: None,
            log,
            release: None,
            webhook: None,
        };
        let call = self.admit::<EntryInspect>(args).await;
        let answer = EntryHandlers::inspect(&*self.compendium, call).await;
        answer.unwrap()
    }

    /// Where the last build stands, why it made nothing, and how many
    /// versions there are.
    async fn stands(&self) -> (&'static str, Option<String>, usize) {
        use compendium::ops::entry::BuildState as State;
        let EntryInspectAnswer::Entry {
            build, versions, ..
        } = self.inspect(None).await
        else {
            panic!("an entry")
        };
        let build = build.unwrap();
        let state = match build.state {
            State::Queued => "queued",
            State::Running => "running",
            State::Built => "built",
            State::Refused => "refused",
        };
        let why = build.reason.map(|why| {
            let named = serde_json::to_value(why).unwrap();
            named.as_str().unwrap().to_owned()
        });
        (state, why, versions.len())
    }

    async fn log(&self, build: RunId) -> String {
        let EntryInspectAnswer::Log { text, .. } = self.inspect(Some(build)).await else {
            panic!("a log")
        };
        text
    }
}

#[tokio::test]
async fn an_order_goes_from_its_source_to_its_version() {
    let home = Builds::open().await;
    let reply = Reply::built(made()).saying("compiling", "Compiling made v1.0.0");
    home.role.replies(reply);
    let build = home.compile().await.build;
    assert_eq!(home.tasks.settle().await, ["compendium.build"]);
    assert_eq!(home.stands().await, ("built", None, 1));
    assert_eq!(home.log(build).await, "compiling: Compiling made v1.0.0\n");

    let ordered = home.role.ordered().await.unwrap();
    let asker = athanor_of(people().seated[0]);
    let by = (ordered.home, ordered.athanor);
    assert_eq!(by, (home.sanctum.store().home(), asker.to_string()));
    let sources = [
        ("Cargo.toml", CARGO.as_bytes()),
        ("cyfr-manifest.json", MANIFEST.as_bytes()),
    ];
    assert_eq!(ordered.files, files(&sources));

    let of = home.compendium.clone();
    let held = home.sanctum.store().read(move |tx| {
        let grant = arca::testkit::athanor(tx, asker);
        let rows = tx.athanor(&grant);
        let (entries, version) = (of.entries(), entry("r:local.made:1.0.0"));
        let runnable = entries.runnable(&rows, &version)?;
        let provenance = entries.inspect(&rows, &version)?.provenance;
        Ok::<_, prima::Refusal>((runnable.artifact, provenance))
    });
    let (artifact, provenance) = held.await.unwrap();
    assert_eq!(artifact.digest, Digest::of(COMPONENT));
    let kept = home.compendium.entries().artifact(&artifact).await;
    assert_eq!(kept.unwrap(), COMPONENT);
    let Provenance::Built {
        build: by,
        toolchain,
        toolchain_digest,
        ..
    } = provenance
    else {
        panic!("it was built")
    };
    assert_eq!((by, toolchain.as_str()), (build, "rust"));
    assert_eq!(toolchain_digest, None);

    let call = home.admit::<BuildToolchains>(BuildToolchainsArgs {}).await;
    let offered = BuildHandlers::toolchains(&*home.compendium, call).await;
    let BuildToolchainsAnswer::Toolchains { toolchains } = offered.unwrap() else {
        panic!("it is known")
    };
    assert_eq!(toolchains.len(), 2);
}

#[tokio::test]
async fn an_order_that_makes_nothing_says_why() {
    let failed = BuildRefusal::Failed { log: String::new() };
    let failed = Reply::refused(failed).saying("compiling", "error[E0425]");
    for (reply, why, said) in [
        (
            failed,
            "failed",
            "compiling: error[E0425]\nthe build failed (exit 101)\n",
        ),
        (Reply::refused(BuildRefusal::Capacity), "capacity", ""),
        (Reply::refused(BuildRefusal::NoMemory), "no_memory", ""),
        (Reply::refused(BuildRefusal::Memory), "memory", ""),
        (Reply::cut(), "unavailable", ""),
        (
            Reply::lines(lies(&Digest::of(b""), 3)),
            "protocol_mismatch",
            "",
        ),
        // What it made is held to what any reagent is.
        (
            Reply::built(files(&[("reagent.wasm", b"no")])),
            "reagent_invalid",
            "",
        ),
    ] {
        let home = Builds::open().await;
        home.role.replies(reply);
        let build = home.compile().await.build;
        home.tasks.settle().await;
        let refused = ("refused", Some(why.to_owned()), 0);
        assert_eq!(home.stands().await, refused);
        if !said.is_empty() {
            assert_eq!(home.log(build).await, said);
        }
    }
}

/// Starts the home's Compendium, which looks once for what was left. Answers
/// what it ran for that.
async fn opens(home: &Builds) -> Vec<&'static str> {
    home.compendium.start();
    let (stops, looks) = home.tasks.take("compendium.builds").unwrap();
    stops.cancel();
    looks.await;
    home.tasks.settle().await
}

/// The home ends while its build runs. Its row says so, and the next opening
/// orders the same again.
#[tokio::test]
async fn an_order_the_last_opening_left_running_is_run_again() {
    let mut home = Builds::open().await;
    home.role.replies(Reply::silent());
    home.compile().await;
    let first = tokio::select! {
        ran = home.tasks.settle() => panic!("{ran:?} ended"),
        ordered = home.role.ordered() => ordered.unwrap(),
    };
    // What ran it is gone with the home, and the role is told so.
    home.role.let_go().await;
    assert_eq!(home.stands().await, ("running", None, 0));

    home.compendium = Builds::compendium(&home.sanctum, &home.role);
    home.role.replies(Reply::built(made()));
    assert_eq!(opens(&home).await, ["compendium.build"]);
    assert_eq!(home.stands().await, ("built", None, 1));
    let again = home.role.ordered().await.unwrap();
    assert_eq!(again.athanor, first.athanor);
    assert_eq!(again.files, first.files);

    // Nothing is left for the opening after it.
    home.compendium = Builds::compendium(&home.sanctum, &home.role);
    assert!(opens(&home).await.is_empty());
}
