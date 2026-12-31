// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What must be refused before anything runs: this crate makes none of the
//! witnesses it acts by, and gives nobody else a way to make one of its own.
//! An admitted call is the Gate's to make, a clearance is of one
//! transaction, a canvas is open to whoever was let in, a hand is read of a
//! call, and what is written passed every rule first.
//!
//! Each case under `ui/` is a program that must not compile, beside the
//! error it is refused with. `TRYBUILD=overwrite cargo test -p canvas --test
//! compile_fail` writes the errors again after a compiler changes their
//! wording.

#[test]
fn what_must_not_compile_does_not() {
    trybuild::TestCases::new().compile_fail("tests/ui/*.rs");
}
