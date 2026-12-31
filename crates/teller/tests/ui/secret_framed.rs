// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! No frame is made of a secret.
use prima::Secret;
use prima::teller::Frame;

fn main() {
    let secret = || Secret::new(b"sk-1".to_vec());
    let _ = Frame::Data(secret());
    let _: Frame = secret().into();
}
