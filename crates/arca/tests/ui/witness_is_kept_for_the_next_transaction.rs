// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Nor is a witness put down where the next transaction would find it.

use arca::{Lane, SeatCheck, Store, StoreError, WriteTx};

async fn cached(store: &Store, seated: for<'x> fn(&WriteTx<'x>) -> SeatCheck<'x>) {
    let mut kept = None;
    let write = store.write(Lane::Normal, move |tx| {
        kept = Some(seated(tx));
        tx.shared(kept.as_ref().unwrap());
        Ok::<_, StoreError>(())
    });
    let _ = write.await;
}

fn main() {}
