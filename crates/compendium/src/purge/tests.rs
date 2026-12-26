// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! That nothing of an erased scope is left, and nothing of any other goes.
//! Whether a scope is being erased is Sanctum's to say.

use arca::testkit::{athanor, clock, opening_with_domains, seated};
use arca::{HolderId, Lane, Opening, Record, Row, ScopedRead, ScopedTx, StoreError, Value};
use prima::{ScopeId, ScopeSet, SharedThreadId};
use sanctum::testing::{NoQuota, athanor_of, people};

use super::*;
use crate::tables::{ADD_LAYOUT, ADD_SOURCE, ADD_STATE, LAYOUT, SOURCE, STATE_AFTER};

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
            left.push((kept(&rows)?, source.len(), layout.len()));
        }
        Ok::<_, StoreError>(left)
    });
    assert_eq!(left.await.unwrap(), [(0, 0, 0), (7, 1, 1)]);
    store.collect().await.unwrap();
    assert!(blobs.read(&held[0]).await.is_err() && blobs.read(&held[1]).await.is_ok());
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
