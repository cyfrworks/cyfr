// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the device keeps between one start of the program and the next: the
//! account, the homes and their certificates, and a sign-in that waits for
//! its return. A key is none of it (`prism-platform`).

use prism_host::keys::PublicKey;
use prism_host::prima::identity::grammar::Address;
use prism_host::signin::{Account, Pending};

/// What a process before this one kept.
pub(crate) struct Kept {
    /// The directory the account is of.
    pub(crate) directory: Address,
    /// What this device is called.
    pub(crate) device: String,
    pub(crate) account: Option<Account>,
    /// The key the holder has as the device's own.
    pub(crate) known: Option<PublicKey>,
    pub(crate) pending: Option<Pending>,
}

pub(crate) fn read() -> Kept {
    Kept {
        directory: Address::parse("https://cyfr.run").expect("an address"),
        device: "This computer".to_owned(),
        account: None,
        known: None,
        pending: None,
    }
}
