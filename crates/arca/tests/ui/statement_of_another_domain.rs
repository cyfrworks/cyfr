// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A domain runs its own statements at its own rows, and never another's.

use arca::{Change, Domain, HomeTx};

fn others<D: Domain, E: Domain>(rows: &HomeTx<'_, '_, D>, of: &'static Change<E>) {
    let _ = rows.run(of, ());
}

fn main() {}
