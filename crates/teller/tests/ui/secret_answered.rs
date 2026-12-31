// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! No answer is made of a secret: each holds an envelope, or what is
//! sealed for a recipient.
use prima::Secret;
use prima::locus::recipient::Disclosed;
use prima::teller::{Answer, Envelope};

fn main() {
    let secret = || Secret::new("sk-1".to_owned());
    let _ = Answer::Disclosed(Disclosed {
        enc: String::new(),
        ciphertext: secret(),
    });
    let _ = Answer::Sealed {
        envelope: Envelope(secret()),
    };
    let _: Answer = secret().into();
}
