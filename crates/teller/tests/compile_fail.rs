// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a teller must not be able to say: a secret in a log line, in a
//! copy, in an answer to the home or in a frame's bytes.
//!
//! Each case under `ui/` is a program that must not compile, beside the
//! error it is refused with. `TRYBUILD=overwrite cargo test -p teller
//! --test compile_fail` writes the errors again after a compiler changes
//! their wording.

#[test]
fn what_must_not_compile_does_not() {
    trybuild::TestCases::new().compile_fail("tests/ui/*.rs");
}
