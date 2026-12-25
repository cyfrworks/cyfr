// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Compendium as another crate sees it.

use std::sync::Arc;

use arca::BlobRef;
use compendium::testkit::{FakeBuilds, Shelf};
use compendium::{BuildOrder, BuildRefusal, BuildRunner, Runnable};
use prima::digest::Digest;
use prima::locus::authority::{Egress, Limits};
use prima::{Class, EntryRef, Refusal, ScopeId};
use sanctum::EntryFacts;
use sanctum::testing::{AllowGate, Parts, athanor_of, people};

fn entry(text: &str) -> EntryRef {
    EntryRef::parse(text).unwrap()
}

fn http() -> Runnable {
    let scope = ScopeId::Athanor(athanor_of(people().seated[0]));
    Runnable {
        entry: entry("r:local.http:2.0.4"),
        manifest: Digest::of(b"manifest"),
        artifact: BlobRef {
            scope,
            digest: Digest::of(b"artifact"),
            size: 8,
        },
        limits: Limits::default(),
        egress: Egress::default(),
        needs: Vec::new(),
    }
}

fn shelf() -> Shelf {
    let weather = entry("t:local.weather-lookup:0.5.0");
    Shelf::default()
        .reagent(http())
        .tincture(weather, vec![entry("r:local.http:2.0.4")])
}

#[tokio::test]
async fn a_listed_entry_is_found_at_its_version_and_as_the_active_one() {
    let sanctum = Arc::new(AllowGate::default().sanctum(Parts::default()));
    let compendium = shelf().compendium(sanctum.clone());
    let read = sanctum.store().read(move |tx| {
        let grant = arca::testkit::athanor(tx, athanor_of(people().seated[0]));
        let (rows, entries) = (tx.athanor(&grant), compendium.entries());
        for named in ["r:local.http", "r:local.http:2.0.4"] {
            assert_eq!(entries.runnable(&rows, &entry(named))?, http());
        }
        let policy = entries.frame_policy(&rows, &entry("t:local.weather-lookup"))?;
        assert_eq!(policy.sandbox(), "allow-scripts");
        assert_eq!(policy.entry().version(), Some("0.5.0"));
        // A tincture is no reagent, and another version is no version.
        for named in ["t:local.weather-lookup", "r:local.http:9.9.9"] {
            let missing = entries.runnable(&rows, &entry(named)).unwrap_err();
            assert_eq!(missing.class, Class::NotFound);
        }
        Ok::<_, Refusal>(())
    });
    assert_eq!(read.await, Ok(()));
}

#[tokio::test]
async fn the_gate_is_told_what_the_shelf_holds() {
    let facts = shelf().facts();
    let store = arca::testkit::store();
    let told = store.read(move |tx| {
        let grant = arca::testkit::athanor(tx, athanor_of(people().seated[0]));
        let rows = tx.athanor(&grant);
        let frame = facts.frame(&rows, &entry("t:local.weather-lookup:0.5.0"))?;
        assert_eq!(facts.manifest(&rows, &entry("r:local.gone"))?, None);
        assert_eq!(facts.frame(&rows, &entry("r:local.http"))?, None);
        Ok::<_, Refusal>(frame.map(|frame| frame.invokes))
    });
    assert_eq!(told.await, Ok(Some(vec![entry("r:local.http:2.0.4")])));
}

#[tokio::test]
async fn a_fake_build_answers_what_it_was_given() {
    let (good, bad) = (Digest::of(b"good"), Digest::of(b"bad"));
    let broken = BuildRefusal::Failed {
        log: "no".to_owned(),
    };
    let builds: Arc<dyn BuildRunner> = Arc::new(
        FakeBuilds::default()
            .builds(good, Ok(b"wasm".to_vec()))
            .builds(bad, Err(broken.clone())),
    );
    let order = |sources| BuildOrder {
        sources,
        toolchain: "rust".to_owned(),
        files: Vec::new(),
    };
    assert_eq!(
        builds.run(order(good)).await.unwrap().digest,
        Digest::of(b"wasm")
    );
    assert_eq!(builds.run(order(bad)).await, Err(broken));
    assert_eq!(
        builds.run(order(Digest::of(b"new"))).await,
        Err(BuildRefusal::Unavailable)
    );
}
