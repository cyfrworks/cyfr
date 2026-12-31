// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Connecting a provider's account: its page, and what became of its return.

use prism_host::bridge::Reply;
use prism_host::links::Page;
use prism_host::realm::Asker;

use super::open;
use crate::Shell;

/// Opens it in the system's own window for such a page, or else in the
/// browser.
pub(crate) fn provider(shell: &Shell, asker: Asker, page: &Page) {
    if shell.opens(page.as_str()) {
        shell.with(|homes, _| homes.replied(asker, Ok(Reply::Opened)));
    } else {
        open::link(shell, asker, page);
    }
}
