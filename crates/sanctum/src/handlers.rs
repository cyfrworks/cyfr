// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What answers for the operations and streams Sanctum owns: a file for
//! each family.

mod athanor;
mod channel;
mod decision;
mod door;
mod invitation;
mod key;
mod pairing;
mod session;
mod settings;
mod share;
mod shared_thread;
mod system;
mod vault;

#[cfg(feature = "testkit")]
pub(crate) use share::audience_of;
pub(crate) use vault::shown_too;

/// The operations of each family that this home does not answer.
pub(crate) const AWAITED: &[&[&str]] = &[
    athanor::AWAITED,
    channel::AWAITED,
    decision::AWAITED,
    door::AWAITED,
    invitation::AWAITED,
    key::AWAITED,
    pairing::AWAITED,
    session::AWAITED,
    settings::AWAITED,
    share::AWAITED,
    shared_thread::AWAITED,
    system::AWAITED,
    vault::AWAITED,
];
