// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What must be refused before anything runs: every right Memory acts by is
//! made by whoever decides it, and never here.
//!
//! Each case under `ui/` is a program that has what this crate has and must
//! not compile, beside the error it is refused with.
//! `TRYBUILD=overwrite cargo test -p aqua-memory --test compile_fail` writes the
//! errors again after a compiler changes their wording.

#[test]
fn what_must_not_compile_does_not() {
    trybuild::TestCases::new().compile_fail("tests/ui/*.rs");
}
