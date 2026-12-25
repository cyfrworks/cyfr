// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What must be refused before anything runs: a handler called with
//! arguments nobody admitted, an approval used twice, a witness made
//! anywhere but where its right was read, one carried into another
//! transaction, a Sanctum that did not take its foundation, and the
//! capability let out.
//!
//! Each case under `ui/` is a program that must not compile, beside the
//! error it is refused with. `TRYBUILD=overwrite cargo test -p sanctum --test
//! compile_fail` writes the errors again after a compiler changes their
//! wording.

#[test]
fn what_must_not_compile_does_not() {
    trybuild::TestCases::new().compile_fail("tests/ui/*.rs");
}
