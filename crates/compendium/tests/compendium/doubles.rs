// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Compendium gives the tests of the crates above it.

use std::sync::Arc;

use compendium::testkit::{FakeBuilds, Shelf, facts, seed_entries, seed_folder};
use compendium::{BuildOrder, BuildRefusal, BuildRunner, Shipped};
use prima::digest::Digest;
use prima::entry::EntryKind;
use prima::testkit::vectors;
use prima::{Class, Refusal, RunId};
use sanctum::EntryFacts;
use sanctum::testing::{AllowGate, Parts, athanor_of, people};

use crate::support::entry;

#[tokio::test]
async fn a_shelf_holds_every_version_of_the_seed_folder_as_its_own_manifest_has_it() {
    let sanctum = Arc::new(AllowGate::default().sanctum(Parts::default()));
    let shelf = Shelf::default();
    let named: Vec<_> = shelf.entries().cloned().collect();
    assert_eq!(named.len(), 11, "{named:?}");
    let compendium = Arc::new(shelf.compendium(sanctum.clone()));
    let of = compendium.clone();
    let read = sanctum.store().read(move |tx| {
        let grant = arca::testkit::athanor(tx, athanor_of(people().seated[0]));
        let (rows, entries) = (tx.athanor(&grant), of.entries());
        let mut artifacts = Vec::new();
        for entry in &named {
            let view = entries.inspect(&rows, entry)?;
            assert_eq!(view.entry, *entry);
            assert_eq!(view, entries.inspect(&rows, &entry.unversioned())?);
            if entry.kind == EntryKind::Reagent {
                let runnable = entries.runnable(&rows, entry)?;
                assert_eq!(runnable, entries.runnable(&rows, &entry.unversioned())?);
                assert_eq!(runnable.code.manifest, view.manifest);
                artifacts.push(runnable.artifact);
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
        for shipped in Shipped::all(&seed_folder())? {
            let told = facts.in_use(&rows, &shipped.entry().unversioned())?;
            assert_eq!(told.map(|code| code.manifest), Some(shipped.manifest()));
        }
        facts.in_use(&rows, &entry("r:local.gone"))
    });
    assert_eq!(told.await, Ok::<_, Refusal>(None));
}

/// Every reagent of the seed folder is one the runner admits, that imports
/// the host's own interfaces, and whose WIT is of its bytes.
#[test]
fn every_version_of_the_seed_folder_passes_every_check_of_a_strangers() {
    let root = seed_folder();
    for named in seed_entries() {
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
    let whose = athanor_of(people().seated[0]);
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
    assert_eq!(builds.toolchains(whose).await.unwrap().unwrap().len(), 2);
}
