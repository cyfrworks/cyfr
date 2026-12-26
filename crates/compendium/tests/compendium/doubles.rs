// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Compendium gives the tests of the crates above it.

use std::sync::Arc;

use compendium::testkit::{FakeBuilds, Shelf, facts};
use compendium::{BuildOrder, BuildRefusal, BuildRunner, Shipped};
use prima::digest::Digest;
use prima::entry::EntryKind;
use prima::testkit::vectors;
use prima::{Class, Refusal, RunId};
use sanctum::EntryFacts;
use sanctum::testing::{AllowGate, Parts, athanor_of, people};

use crate::support::entry;

#[tokio::test]
async fn a_shelf_holds_every_version_that_ships_as_its_own_manifest_has_it() {
    let sanctum = Arc::new(AllowGate::default().sanctum(Parts::default()));
    let shelf = Shelf::default();
    let named: Vec<_> = shelf.entries().cloned().collect();
    assert_eq!(named.len(), 10, "{named:?}");
    let compendium = Arc::new(shelf.compendium(sanctum.clone()));
    let of = compendium.clone();
    let read = sanctum.store().read(move |tx| {
        let grant = arca::testkit::athanor(tx, athanor_of(people().seated[0]));
        let (rows, entries) = (tx.athanor(&grant), of.entries());
        let mut artifacts = Vec::new();
        for entry in &named {
            let version = entries.version(&rows, &entry.unversioned())?;
            assert_eq!(version.entry(), entry);
            match entry.kind {
                EntryKind::Reagent => {
                    let runnable = entries.runnable(&rows, entry)?;
                    assert_eq!(runnable, entries.runnable(&rows, &entry.unversioned())?);
                    artifacts.push(runnable.artifact);
                }
                EntryKind::Tincture => {
                    let policy = entries.frame_policy(&rows, &version)?;
                    assert_eq!((policy.entry(), policy.sandbox()), (entry, "allow-scripts"));
                }
            }
        }
        // A tincture is no reagent, and another version is no version.
        for named in ["t:local.canvas", "r:local.http:9.9.9", "r:local.gone"] {
            let missing = entries.runnable(&rows, &entry(named)).unwrap_err();
            assert_eq!(missing.class, Class::NotFound);
        }
        Ok::<_, Refusal>(artifacts)
    });
    for artifact in read.await.unwrap() {
        let bytes = compendium.entries().artifact(&artifact).await.unwrap();
        assert_eq!(Digest::of(&bytes), artifact.digest);
    }
}

#[tokio::test]
async fn a_shelf_takes_an_entry_of_a_tests_own() {
    let sanctum = Arc::new(AllowGate::default().sanctum(Parts::default()));
    let named = entry("r:alice.mine:1.0.0");
    let manifest = r#"{"name":"mine","publisher":"alice","version":"1.0.0"}"#;
    let shelf = Shelf::default().with(&named, manifest, b"wasm".to_vec());
    let compendium = shelf.compendium(sanctum.clone());
    let read = sanctum.store().read(move |tx| {
        let grant = arca::testkit::athanor(tx, athanor_of(people().seated[1]));
        compendium
            .entries()
            .runnable(&tx.athanor(&grant), &entry("r:alice.mine"))
    });
    let runnable = read.await.unwrap();
    assert_eq!(runnable.entry, named);
    assert_eq!(runnable.artifact.size, 4);
}

#[tokio::test]
async fn the_gate_is_told_what_ships() {
    let (facts, store) = (facts(), arca::testkit::store());
    let told = store.read(move |tx| {
        let grant = arca::testkit::athanor(tx, athanor_of(people().seated[0]));
        let rows = tx.athanor(&grant);
        let frame = facts.frame(&rows, &entry("t:local.weather-lookup"))?;
        assert_eq!(facts.manifest(&rows, &entry("r:local.gone"))?, None);
        assert_eq!(facts.frame(&rows, &entry("r:local.http"))?, None);
        Ok::<_, Refusal>(frame.map(|frame| frame.invokes))
    });
    assert_eq!(told.await, Ok(Some(vec![entry("r:local.http:2.0.4")])));
}

/// Every reagent that ships is one the runner admits, that imports the
/// host's own interfaces, and whose WIT is of its bytes.
#[test]
fn every_version_that_ships_passes_every_check_of_a_strangers() {
    let root = compendium::testkit::seed_folder();
    for named in compendium::testkit::seed_entries() {
        let read = Shipped::read(&root, &named);
        assert!(read.is_ok(), "{named}: {:?}", read.map(drop));
    }
}

fn order(sources: Digest) -> BuildOrder {
    BuildOrder {
        build: RunId::mint(1, [1; 10]),
        athanor: athanor_of(people().seated[0]),
        kind: EntryKind::Reagent,
        toolchain: "rust".to_owned(),
        sources,
        files: Vec::new(),
        libraries: Vec::new(),
    }
}

#[tokio::test]
async fn a_fake_build_answers_what_it_was_given() {
    let good = Digest::of(b"good");
    let mut fake = FakeBuilds::default().builds(good, Ok(vec![("a".to_owned(), b"b".to_vec())]));
    // Each refusal of the builds service, by its own name.
    let words = vectors("locus_builds")
        .section("statuses")
        .as_object()
        .unwrap();
    for word in words.keys() {
        let refusal = BuildRefusal::of(word).unwrap();
        fake = fake.builds(Digest::of(word.as_bytes()), Err(refusal));
    }
    let builds: Arc<dyn BuildRunner> = Arc::new(fake);
    let made = builds.run(order(good)).await.unwrap();
    assert_eq!(made.outputs[0].digest, Digest::of(b"b"));
    for word in words.keys() {
        let refused = builds
            .run(order(Digest::of(word.as_bytes())))
            .await
            .unwrap_err();
        assert_eq!(refused.word(), word);
    }
    let unknown = builds.run(order(Digest::of(b"new"))).await;
    assert_eq!(unknown, Err(BuildRefusal::Unavailable));
    assert_eq!(builds.toolchains().await.unwrap().len(), 2);
}
