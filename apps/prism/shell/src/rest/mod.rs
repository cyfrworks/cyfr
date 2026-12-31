// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What of the host's acts is neither a window's, a home's traffic nor a
//! prompt: a file for each kind.

pub(crate) mod copy;
pub(crate) mod grants;
pub(crate) mod open;
pub(crate) mod pick;
pub(crate) mod save;

use prism_host::prima::{Class, GateRejection, Reason, Refusal, Stage};

/// What this app, or the computer it runs on, did not do.
fn undone(reason: &'static str, message: &'static str) -> GateRejection {
    let refusal = Refusal::new(Class::Unavailable, Reason::new(reason), message);
    refusal.at(Stage::Surface).into()
}
