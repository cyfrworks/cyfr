// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a sign-in has done outside the host: what is kept of it, the account
//! pages opened, and the account's log read.

use prism_host::realm::Homes;
use prism_host::signin::Act;

use super::open;
use crate::Shell;

pub(crate) fn carry(shell: &Shell, act: Act) {
    match act {
        Act::Open(address) => {
            open::address(shell, &address.0, Homes::not_returned, Homes::not_returned);
        }
        Act::Read(account) => shell.network().read(&account),
        // No key store here makes a key, so nothing comes to be kept.
        Act::Keep(_) | Act::Forget | Act::Remember(_) | Act::SignedIn(_) => {}
        // The host presents it.
        Act::Show(_) => {}
    }
}
