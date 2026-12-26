// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Sessions: signing out, and what a device unlocks and locks.

use crate::Admitted;
use crate::awaited::awaited;

/// Those of them this home does not answer.
pub(super) const AWAITED: &[&str] = &["session.end", "session.lock"];

awaited! {
    SessionHandlers {
        end: Admitted<SessionEnd>,
        lock: Admitted<SessionLock>,
    }
}
