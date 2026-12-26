// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A person's devices.

use crate::awaited::awaited;
use crate::{Admitted, Repeat};

/// Those of them this home does not answer.
pub(super) const AWAITED: &[&str] = &["pairing.readmit", "pairing.remove"];

awaited! {
    PairingHandlers {
        readmit: Admitted<PairingReadmit>,
        readmit_repeat: Repeat<PairingReadmit>,
        remove: Admitted<PairingRemove>,
        remove_repeat: Repeat<PairingRemove>,
    }
}
