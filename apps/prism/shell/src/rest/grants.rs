// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Connecting a provider's account: its page, and what became of its return.

use prism_host::links::Page;

use super::open;
use crate::Shell;

pub(crate) fn provider(shell: &Shell, page: &Page) {
    open::address(shell, page.as_str());
}

/// A grant came back that is not open here.
pub(crate) fn not_finished(_shell: &Shell) {}
