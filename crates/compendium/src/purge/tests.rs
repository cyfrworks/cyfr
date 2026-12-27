// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! That nothing of an erased scope is left, and nothing of any other goes.
//! Whether a scope is being erased is Sanctum's to say.

use arca::testkit::{athanor, clock, opening_with_domains, seated};
use arca::{HolderId, Lane, Opening, Record, Row, ScopedRead, ScopedTx, StoreError, Value};
use prima::{ScopeId, ScopeSet, SharedThreadId};
use sanctum::testing::{NoQuota, athanor_of, people};

use super::*;
use crate::rows;
use crate::seed::Shipped;
use crate::tables::{
    ADD_ACTIVATION, ADD_LAYOUT, ADD_ORDER, ADD_PREFS, ADD_SOURCE, ADD_STATE, LAYOUT, ORDERS, PREFS,
    SERVED_OF, SERVES, SOURCE, STATE_AFTER,
};
use crate::testkit::seed_folder;
use crate::version::Provenance;

struct There;

impl Record for There {
    fn read(_row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self)
    }
}

fn state(rows: &impl ScopedTx, keys: usize) -> Result<(), StoreError> {
    let nothing = serde_json::to_string(&ScopeSet::new()).unwrap();
    for n in 0..keys {
        let key = format!("k{n}");
        let row = [
            ("binding", Value::Text("page")),
            ("key", Value::Text(&key)),
            ("value", Value::Text("1")),
            ("revision", Value::Integer(n as i64 + 1)),
            ("source_scopes", Value::Text(&nothing)),
            ("at", Value::Integer(1)),
        ];
        rows.run(ADD_STATE, row)?;
    }
    Ok(())
}

fn kept(rows: &impl ScopedRead) -> Result<usize, StoreError> {
    let from = [
        ("binding", Value::Text("page")),
        ("after", Value::Integer(0)),
    ];
    let state: Vec<There> = rows.many(STATE_AFTER, from)?;
    Ok(state.len())
}

#[tokio::test]
async fn a_purge_goes_in_batches_until_nothing_of_its_scope_is_left() {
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
            state(&rows, 7)?;
            let digest = staged.blob().digest.to_string();
            let row = [
                ("entry", Value::Text("r:local.a")),
                ("revision", Value::Integer(1)),
                ("files_digest", Value::Text(&digest)),
                ("files_holder", Value::Text("source")),
                ("files_bytes", Value::Integer(5)),
                ("forked_from", Value::Null),
            ];
            rows.run(ADD_SOURCE, row)?;
            rows.publish_blob(staged, HolderId("source".to_owned()), charge)?;
            let layout = [
                ("document", Value::Text("{}")),
                ("revision", Value::Integer(1)),
            ];
            rows.run(ADD_LAYOUT, layout)?;
            let prefs = [
                ("entry", Value::Text("t:local.canvas")),
                ("document", Value::Text("{}")),
                ("revision", Value::Integer(1)),
            ];
            rows.run(ADD_PREFS, prefs)?;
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
            let source: Vec<There> = rows.many(SOURCE, [("entry", Value::Text("r:local.a"))])?;
            let layout: Vec<There> = rows.many(LAYOUT, ())?;
            let canvas = [("entry", Value::Text("t:local.canvas"))];
            let prefs: Vec<There> = rows.many(PREFS, canvas)?;
            left.push((kept(&rows)?, source.len(), layout.len(), prefs.len()));
        }
        Ok::<_, StoreError>(left)
    });
    assert_eq!(left.await.unwrap(), [(0, 0, 0, 0), (7, 1, 1, 1)]);
    store.collect().await.unwrap();
    assert!(blobs.read(&held[0]).await.is_err() && blobs.read(&held[1]).await.is_ok());
}

/// Two athanors hold the same versions, each its own rows and its own
/// bytes, with a frame open and a build ordered for each: one is erased
/// whole, a row at a time, and the other keeps them.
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
                rows::store(&rows, &version, (staged, charge), &Provenance::Seed {})?;
                rows::seeds(&rows, &tx.home(), &version)?;
                let named = &version.manifest.entry;
                let entry = named.unversioned().to_string();
                let runs = [
                    ("entry", Value::Text(&entry)),
                    ("version", Value::Text(named.version().unwrap())),
                    ("follows", Value::Text("release")),
                    ("changes", Value::Null),
                    ("revision", Value::Integer(1)),
                ];
                rows.run(ADD_ACTIVATION, runs)?;
                let (frame, scope) = (format!("{of} {entry}"), scope.to_string());
                let (digest, bytes) = (version.digest.to_string(), version.artifact.len());
                let served = [
                    ("frame_id", Value::Text(&frame)),
                    ("entry", Value::Text(&entry)),
                    ("manifest", Value::Text(&version.manifest.canonical)),
                    ("files_scope", Value::Text(&scope)),
                    ("files_digest", Value::Text(&digest)),
                    ("files_bytes", Value::Integer(bytes as i64)),
                    ("subject", Value::Null),
                ];
                tx.home::<CompendiumTables>().run(SERVES, served)?;
                let order = [
                    ("build", Value::Text(&frame)),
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
            let scope = ScopeId::Athanor(of).to_string();
            let frames = [
                ("files_scope", Value::Text(&scope)),
                ("from", Value::Text("")),
                ("until", Value::Text("~")),
            ];
            let served: Vec<There> = tx.home::<CompendiumTables>().many(SERVED_OF, frames)?;
            left.push((versions, held, served.len()));
        }
        let ordered: Vec<There> = tx.home::<CompendiumTables>().many(ORDERS, ())?;
        Ok::<_, Refusal>((left, ordered.len()))
    });
    let expected = (vec![(0, 0, 0), (count, 3 * count, count)], count);
    assert_eq!(left.await.unwrap(), expected);
    store.collect().await.unwrap();
    for (of, artifact) in artifacts {
        assert_eq!(blobs.read(&artifact).await.is_ok(), of == stays);
    }
}

/// Nobody sits in a shared thread that is erased, and nobody has to.
#[tokio::test]
async fn a_thread_nobody_sits_in_is_erased_all_the_same() {
    let Opening { store, cap, .. } =
        opening_with_domains(&clock(), &[sanctum::DOMAIN, crate::DOMAIN]);
    let (gone, stays) = (people().thread, SharedThreadId::mint(1, [9; 10]));
    let erased = store.write(Lane::Normal, move |tx| {
        for thread in [gone, stays] {
            state(&tx.shared(&seated(tx, thread, people().seated[0])), 3)?;
        }
        let gone = PurgeCap::mint(&cap, tx, ScopeId::Shared(gone));
        batch(tx, &gone, BATCH)
    });
    assert_eq!(erased.await, Ok::<_, Refusal>(Reaction::Done));
    let left = store.read(move |tx| {
        let count = |thread| kept(&tx.shared(&seated(tx, thread, people().seated[1])));
        Ok::<_, StoreError>((count(gone)?, count(stays)?))
    });
    assert_eq!(left.await.unwrap(), (0, 3));
}
