// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! That nothing of an erased athanor is left, and nothing of any other goes.
//! Whether one is being erased is Sanctum's to say.

use arca::testkit::{athanor, clock, opening_with_domains};
use arca::{HolderId, Lane, Opening, Record, Row, ScopedRead, ScopedTx, StoreError, Value};
use prima::{ScopeId, ScopeSet};
use sanctum::testing::{NoQuota, athanor_of, people};

use super::*;
use crate::rows;
use crate::seed::Shipped;
use crate::tables::{
    ADD_ACTIVATION, ADD_BUILD, ADD_ORDER, ADD_REGISTRIES, ADD_SOURCE, ENDED_BUILDS, ORDERS,
    REGISTRIES, SOURCE,
};
use crate::testkit::seed_folder;
use crate::version::Provenance;

struct There;

/// A build that was ordered, by its name.
#[derive(Debug, PartialEq)]
struct Ordered(String);

impl Record for Ordered {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self(row.text("build")?.to_owned()))
    }
}

impl Record for There {
    fn read(_row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self)
    }
}

/// Builds of `r:local.a` that ended, each of the sources `digest` names, which
/// the entry's own source holds.
fn builds(rows: &impl ScopedTx, digest: &str, builds: i64) -> Result<(), StoreError> {
    for n in 1..=builds {
        let build = format!("build {n}");
        let row = [
            ("build", Value::Text(&build)),
            ("entry", Value::Text("r:local.a")),
            ("version", Value::Text("1.0.0")),
            ("source_revision", Value::Integer(1)),
            ("sources_digest", Value::Text(digest)),
            ("sources_holder", Value::Text("source")),
            ("sources_bytes", Value::Integer(5)),
            ("toolchain", Value::Text("rust")),
            ("libraries", Value::Text("[]")),
            ("state", Value::Text("ended")),
            ("generation", Value::Integer(1)),
            ("ordered_by", Value::Text("whoever ordered it")),
            ("call_key", Value::Null),
            ("ordered_at", Value::Integer(n)),
            ("source_scopes", Value::Text("[]")),
        ];
        rows.run(ADD_BUILD, row)?;
    }
    Ok(())
}

#[tokio::test]
async fn a_purge_goes_in_batches_until_nothing_of_its_athanor_is_left() {
    let Opening { store, cap, .. } =
        opening_with_domains(&clock(), &[sanctum::DOMAIN, crate::DOMAIN]);
    let [gone, stays] = [0, 1].map(|n| athanor_of(people().seated[n]));
    let blobs = store.blobs(Arc::new(NoQuota));
    let mut held = Vec::new();
    for of in [gone, stays] {
        let charge = blobs.charge(of, 5).await.unwrap();
        let staged = blobs
            .stage(ScopeId::Athanor(of), &charge, b"files".to_vec())
            .await
            .unwrap();
        held.push(staged.blob());
        let filled = store.write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&athanor(tx, of));
            let digest = staged.blob().digest.to_string();
            builds(&rows, &digest, 7)?;
            let row = [
                ("entry", Value::Text("r:local.a")),
                ("revision", Value::Integer(1)),
                ("files_digest", Value::Text(&digest)),
                ("files_holder", Value::Text("source")),
                ("files_bytes", Value::Integer(5)),
                ("forked_from", Value::Null),
                ("source_scopes", Value::Text("[]")),
            ];
            rows.run(ADD_SOURCE, row)?;
            rows.publish_blob(staged, HolderId("source".to_owned()), charge)?;
            let registries = [
                ("document", Value::Text("{}")),
                ("revision", Value::Integer(1)),
            ];
            rows.run(ADD_REGISTRIES, registries)?;
            Ok::<_, StoreError>(())
        });
        filled.await.unwrap();
    }
    let cap = Arc::new(cap);
    let mut batches = 0;
    loop {
        let cap = cap.clone();
        let went = store.write(Lane::Normal, move |tx| {
            let gone = PurgeCap::mint(&cap, tx, ScopeId::Athanor(gone));
            batch(tx, &gone, 4)
        });
        batches += 1;
        if went.await.unwrap() == Reaction::Done {
            break;
        }
    }
    assert!(batches > 2, "{batches}");
    let left = store.read(move |tx| {
        let mut left = Vec::new();
        for of in [gone, stays] {
            let rows = tx.athanor(&athanor(tx, of));
            let named = [("entry", Value::Text("r:local.a"))];
            let builds: Vec<There> = rows.many(ENDED_BUILDS, named)?;
            let source: Vec<There> = rows.many(SOURCE, named)?;
            let registries: Vec<There> = rows.many(REGISTRIES, ())?;
            left.push((builds.len(), source.len(), registries.len()));
        }
        Ok::<_, StoreError>(left)
    });
    assert_eq!(left.await.unwrap(), [(0, 0, 0), (7, 1, 1)]);
    store.collect().await.unwrap();
    assert!(blobs.read(&held[0]).await.is_err() && blobs.read(&held[1]).await.is_ok());
}

/// Two athanors hold the same versions, each its own rows and its own bytes,
/// with a build ordered for each: one is erased whole, a row at a time, and
/// the other keeps them.
#[tokio::test]
async fn the_versions_of_an_erased_athanor_go_and_another_s_stay() {
    let Opening { store, cap, .. } =
        opening_with_domains(&clock(), &[sanctum::DOMAIN, crate::DOMAIN]);
    let [gone, stays] = [0, 1].map(|n| athanor_of(people().seated[n]));
    let blobs = store.blobs(Arc::new(NoQuota));
    let shipped = Shipped::all(&seed_folder()).unwrap();
    let mut artifacts = Vec::new();
    for of in [gone, stays] {
        for Shipped(version) in shipped.clone() {
            let bytes = version.artifact.clone();
            let charge = blobs.charge(of, bytes.len() as u64).await.unwrap();
            let scope = ScopeId::Athanor(of);
            let staged = blobs.stage(scope, &charge, bytes).await.unwrap();
            artifacts.push((of, staged.blob()));
            let stored = store.write(Lane::Normal, move |tx| {
                let rows = tx.athanor(&athanor(tx, of));
                rows::store(
                    &rows,
                    &version,
                    (staged, charge),
                    &Provenance::Seed {},
                    &ScopeSet::new(),
                )?;
                rows::seeds(&rows, &tx.home(), &version)?;
                let named = &version.manifest.entry;
                let entry = named.unversioned().to_string();
                let runs = [
                    ("entry", Value::Text(&entry)),
                    ("version", Value::Text(named.version().unwrap())),
                    ("follows", Value::Text("release")),
                    ("revision", Value::Integer(1)),
                ];
                rows.run(ADD_ACTIVATION, runs)?;
                let (build, scope) = (format!("{of} {entry}"), scope.to_string());
                let order = [
                    ("build", Value::Text(&build)),
                    ("person", Value::Text("whoever ordered it")),
                    ("standing", Value::Null),
                    ("generation", Value::Integer(1)),
                    ("scope", Value::Text(&scope)),
                ];
                tx.home::<CompendiumTables>().run(ADD_ORDER, order)?;
                Ok::<_, Refusal>(())
            });
            stored.await.unwrap();
        }
    }
    let cap = Arc::new(cap);
    loop {
        let cap = cap.clone();
        let went = store.write(Lane::Normal, move |tx| {
            batch(tx, &PurgeCap::mint(&cap, tx, ScopeId::Athanor(gone)), 1)
        });
        if went.await.unwrap() == Reaction::Done {
            break;
        }
    }
    let every: Vec<_> = shipped.iter().map(|it| it.entry().clone()).collect();
    let count = every.len();
    // Every order of the one that stays is there still, and no other.
    let ordered: Vec<_> = every
        .iter()
        .map(|entry| Ordered(format!("{stays} {}", entry.unversioned())))
        .collect();
    let left = store.read(move |tx| {
        let mut left = Vec::new();
        for of in [gone, stays] {
            let rows = tx.athanor(&athanor(tx, of));
            let (mut versions, mut held) = (0, 0);
            for entry in &every {
                versions += rows::versions(&rows, entry)?.len();
                held += usize::from(rows::origin(&rows, entry)?.is_some());
                held += usize::from(rows::activated(&rows, entry)?.is_some());
                held += usize::from(rows::is_seeded(&rows, entry)?);
            }
            left.push((versions, held));
        }
        let ordered: Vec<Ordered> = tx.home::<CompendiumTables>().many(ORDERS, ())?;
        Ok::<_, Refusal>((left, ordered))
    });
    let expected = (vec![(0, 0), (count, 3 * count)], ordered);
    assert_eq!(left.await.unwrap(), expected);
    store.collect().await.unwrap();
    for (of, artifact) in artifacts {
        assert_eq!(blobs.read(&artifact).await.is_ok(), of == stays);
    }
}
