// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a sign-in has done outside the host: what is kept of it, the account
//! pages opened, and the account's log read.

use prism_host::prima::identity::grammar::Address;
use prism_host::signin::Act;

use super::open;
use crate::Shell;

/// The directory the account is of, whose pages the browser opens.
pub(crate) fn directory() -> Address {
    Address::parse("https://cyfr.run").expect("an address")
}

pub(crate) fn carry(shell: &Shell, act: Act) {
    match act {
        Act::Open(address) => open::address(shell, &address.0),
        Act::Read(account) => shell.network().read(&account),
        Act::Keep(pending) => shell.store().keep(|kept| kept.pending = Some(pending)),
        Act::Forget => shell.store().keep(|kept| kept.pending = None),
        Act::Remember(account) => shell.store().keep(|kept| kept.account = Some(account)),
        // `Remember` said what is kept of it, and the host presents what is
        // to be shown.
        Act::SignedIn(_) | Act::Show(_) => {}
    }
}
