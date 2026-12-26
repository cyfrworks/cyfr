// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who may come into the home, and who is in it.

use crate::Admitted;
use crate::awaited::awaited;

/// Those of them this home does not answer.
pub(super) const AWAITED: &[&str] = &["door.deny", "door.list"];

awaited! {
    DoorHandlers {
        deny: Admitted<DoorDeny>,
        list: Admitted<DoorList>,
    }
}
