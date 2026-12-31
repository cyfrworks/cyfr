// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Text put on the clipboard. Nothing reads it from there.

use prism_host::Text;
use prism_host::realm::Asker;
use prism_host::refusals::Fault;

use super::unavailable;
use crate::Shell;

pub(crate) fn copy(shell: &Shell, asker: Asker, _text: &Text) {
    shell.with(|homes, _| homes.replied(asker, Err(Fault::NotGranted)));
}

/// The command by which a person installs a newer release where the app does
/// not. They pressed for it on the system surface.
pub(crate) fn command(shell: &Shell, page: u64, _command: &str) {
    shell.with(|homes, now| homes.command_copied(page, Err(unavailable()), now));
}
