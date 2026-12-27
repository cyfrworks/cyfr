// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What must be refused before anything runs: this crate, and whatever
//! stands where it does, makes none of the witnesses it acts by. An admitted
//! call is the Gate's to make, a seat and the capability are Sanctum's, a
//! clearance is the flow's and of one transaction, the step that speaks is
//! the engine's, and what is secret is not read.
//!
//! Each case under `ui/` is a program that must not compile, beside the
//! error it is refused with. `TRYBUILD=overwrite cargo test -p aqua --test
//! compile_fail` writes the errors again after a compiler changes their
//! wording.

#[test]
fn what_must_not_compile_does_not() {
    trybuild::TestCases::new().compile_fail("tests/ui/*.rs");
}
