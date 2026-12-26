// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What must be refused before anything runs: a version chosen by nobody's
//! admitted call, a shared thread's page read with an athanor's rows or set
//! by a call for something else, and a frame's policy made anywhere but where
//! its rules are.
//!
//! Each case under `ui/` is a program that must not compile, beside the
//! error it is refused with. `TRYBUILD=overwrite cargo test -p compendium
//! --test compile_fail` writes the errors again after a compiler changes
//! their wording.

#[test]
fn what_must_not_compile_does_not() {
    trybuild::TestCases::new().compile_fail("tests/ui/*.rs");
}
