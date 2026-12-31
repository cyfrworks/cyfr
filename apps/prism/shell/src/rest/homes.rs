// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home asks of its person beyond its cards: to be added, and to be
//! told that it cannot be used.

use prism_host::prima::identity::grammar::Home;
use prism_host::sync::Older;

use super::unavailable;
use crate::Shell;

/// Adds the home an address, an invitation or a setup link names.
pub(crate) fn add(shell: &Shell, page: u64, _address: &str) {
    shell.with(|homes, now| homes.finish(page, Err(unavailable()), now));
}

/// The home and this program are on different catalogs.
pub(crate) fn mismatch(_shell: &Shell, _home: &Home, _older: Older) {}

/// The home's session is over.
pub(crate) fn revoked(_shell: &Shell, _home: &Home, _reason: &str) {}
