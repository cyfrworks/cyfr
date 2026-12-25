// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the compiler must refuse: a secret let out by a trait, one kind of
//! id or limit taken for another, and a connection said to have come in by
//! a listener that never accepted it.
//!
//! Each case under `ui/` is a program that must not compile, beside the
//! error it is refused with. `TRYBUILD=overwrite cargo test -p prima --test
//! compile_fail` writes the errors again after a compiler changes their
//! wording.

#[test]
fn what_must_not_compile_does_not() {
    trybuild::TestCases::new().compile_fail("tests/ui/*.rs");
}
