// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the Gate wrote of each call.

use crate::Admitted;
use crate::awaited::awaited;

/// Those of them this home does not answer.
pub(super) const AWAITED: &[&str] = &["decision.list"];

awaited! {
    DecisionHandlers {
        list: Admitted<DecisionList>,
    }
}
