// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a transaction comes to leaves it, and a witness does not.

use arca::{AthanorGrant, Lane, Store, StoreError, WriteTx};

async fn keep(store: &Store, enter: for<'x> fn(&WriteTx<'x>) -> AthanorGrant<'x>) {
    let write = store.write(Lane::Normal, move |tx| Ok::<_, StoreError>(enter(tx)));
    let _ = write.await;
}

fn main() {}
