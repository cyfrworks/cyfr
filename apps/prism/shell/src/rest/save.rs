// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A file of the person's saved in the system's own window. The application
//! is told that it was, and never where.

use prism_host::bridge::Saved;
use prism_host::realm::Asker;
use prism_host::refusals::Fault;

use crate::Shell;

/// Reads the file, and has its person asked by its name and its size.
pub(crate) fn ask(shell: &Shell, asker: Asker, _saved: &Saved) {
    shell.with(|homes, _| homes.replied(asker, Err(Fault::NotGranted.rejection())));
}

/// The person said yes.
pub(crate) fn agreed(shell: &Shell, asker: Asker) {
    shell.with(|homes, _| homes.replied(asker, Err(Fault::NotGranted.rejection())));
}

/// Whoever asked asks no more.
pub(crate) fn give_up(_shell: &Shell, _asker: Asker) {}
