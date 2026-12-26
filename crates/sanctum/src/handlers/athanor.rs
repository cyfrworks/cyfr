// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who a person is here, and how their athanor stands.

use crate::Admitted;
use crate::awaited::awaited;

/// Those of them this home does not answer.
pub(super) const AWAITED: &[&str] = &["athanor.get"];

awaited! {
    AthanorHandlers {
        get: Admitted<AthanorGet>,
    }
}
