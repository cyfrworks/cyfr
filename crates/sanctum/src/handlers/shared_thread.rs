// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Shared threads: who sits where.

use crate::awaited::awaited;
use crate::{Admitted, Repeat};

/// Those of them this home does not answer.
pub(super) const AWAITED: &[&str] = &[
    "shared_thread.add",
    "shared_thread.create",
    "shared_thread.pair",
    "shared_thread.remove",
    "shared_thread.update",
];

awaited! {
    SharedThreadHandlers {
        add: Admitted<SharedThreadAdd>,
        create: Admitted<SharedThreadCreate>,
        create_repeat: Repeat<SharedThreadCreate>,
        pair: Admitted<SharedThreadPair>,
        pair_repeat: Repeat<SharedThreadPair>,
        remove: Admitted<SharedThreadRemove>,
        update: Admitted<SharedThreadUpdate>,
    }
}
