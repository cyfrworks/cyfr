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
#[cfg(feature = "testkit")]
pub(crate) use share::audience_of;
pub(crate) use share::lending;
pub(crate) use vault::{
    ANY_PATH, BINDING, called, kind_named, may_be_entered, narrows, plainly, read, replacing,
    shown_too, stays_first,
};
