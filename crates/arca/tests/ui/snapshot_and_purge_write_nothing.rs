// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A snapshot writes nothing, and what erases a scope neither writes nor reads.

use arca::{AthanorRead, Change, Domain, PurgeTx, Query, Record, ScopedRead, ScopedTx};

fn change<D: Domain>(rows: &AthanorRead<'_, '_>, of: &'static Change<D>) {
    let _ = rows.run(of, ());
}

fn write<D: Domain>(gone: &PurgeTx<'_, '_>, of: &'static Change<D>) {
    let _ = gone.run(of, ());
}

fn look<D: Domain, R: Record>(gone: &PurgeTx<'_, '_>, of: &'static Query<D>) {
    let _ = gone.many::<D, R>(of, ());
}

fn main() {}
