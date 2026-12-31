// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What must be refused before anything runs: a witness of one transaction
//! used in another, kept past its own or made without Sanctum's capability,
//! rows that outlive their transaction, another domain's statement, a write
//! by what only reads or only deletes, and a record or a transaction that
//! Arca did not make.
//!
//! Each case under `ui/` is a program that must not compile, beside the
//! error it is refused with. `TRYBUILD=overwrite cargo test -p arca --test
//! compile_fail` writes the errors again after a compiler changes their
//! wording.

#[test]
fn what_must_not_compile_does_not() {
    trybuild::TestCases::new().compile_fail("tests/ui/*.rs");
}
