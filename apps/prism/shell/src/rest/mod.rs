// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What of the host's acts is neither a window's, a home's traffic nor a
//! prompt: a file for each kind.

pub(crate) mod account;
pub(crate) mod copy;
pub(crate) mod grants;
pub(crate) mod homes;
pub(crate) mod open;
pub(crate) mod pick;
pub(crate) mod save;

use prism_host::prima::{Class, GateRejection, Reason, Refusal, Stage};

/// The answer to a page whose submission nothing here carries out.
fn unavailable() -> GateRejection {
    let refusal = Refusal::new(
        Class::Unavailable,
        Reason::new("not_in_this_app"),
        "This app cannot do that. Nothing was changed.",
    );
    refusal.at(Stage::Surface).into()
}
