// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! There is no answer that has a value as it is.
use prima::teller::Answer;

fn main() {
    let _ = Answer::Plain {
        value: "sk-1".to_owned(),
    };
    let _ = Answer::Disclosed {
        value: "sk-1".to_owned(),
    };
}
