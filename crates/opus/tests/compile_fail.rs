// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What must be refused before anything runs: a run started by what nobody
//! admitted or by a call made again, a server changed by a call for
//! something else, a run ended from a shared thread, and an attempt named
//! anywhere but where its keys are verified.
//!
//! Each case under `ui/` is a program that must not compile, beside the
//! error it is refused with. `TRYBUILD=overwrite cargo test -p opus --test
//! compile_fail` writes the errors again after a compiler changes their
//! wording.

#[test]
fn what_must_not_compile_does_not() {
    trybuild::TestCases::new().compile_fail("tests/ui/*.rs");
}
