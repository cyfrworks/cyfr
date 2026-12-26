// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The keys that act as their person.

use crate::Admitted;
use crate::awaited::awaited;

/// Those of them this home does not answer.
pub(super) const AWAITED: &[&str] = &["key.create", "key.list", "key.revoke"];

awaited! {
    KeyHandlers {
        create: Admitted<KeyCreate>,
        list: Admitted<KeyList>,
        revoke: Admitted<KeyRevoke>,
    }
}
