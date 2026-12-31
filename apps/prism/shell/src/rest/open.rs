// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is opened in the system's own browser.

use prism_host::links::Page;
use prism_host::realm::Asker;
use prism_host::refusals::Fault;

use crate::Shell;

/// Opens an address of the host's own.
pub(crate) fn address(shell: &Shell, address: &str) {
    shell.opens(address);
}

/// Opens the page the person agreed to for `asker`.
pub(crate) fn link(shell: &Shell, asker: Asker, _page: &Page) {
    shell.with(|homes, _| homes.replied(asker, Err(Fault::NotGranted)));
}
