// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Files a person picks in the system's own window. The application is given
//! what is in them, and never where they are.

use prism_host::realm::Asker;
use prism_host::refusals::Fault;

use crate::Shell;

pub(crate) fn pick(shell: &Shell, asker: Asker, _accept: &[String], _many: bool) {
    shell.with(|homes, _| homes.replied(asker, Err(Fault::NotGranted.rejection())));
}
