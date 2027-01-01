// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What answers for the operations and streams Sanctum owns: a file for
//! each family.

mod athanor;
mod channel;
mod decision;
mod door;
mod invitation;
mod pairing;
mod session;
mod settings;
mod share;
mod shared_thread;
mod system;
mod vault;

pub(crate) use door::called as whom;
pub(crate) use session::{At, elsewhere, ended, place};
#[cfg(feature = "testkit")]
pub(crate) use share::audience_of;
pub(crate) use share::{lending, says_whom};
#[cfg(feature = "testkit")]
pub(crate) use vault::plainly;
pub(crate) use vault::{
    BINDING, SERVES, called, kind_named, may_be_entered, narrows, paths_said, read, replacing,
    shown_too, stays_first,
};
