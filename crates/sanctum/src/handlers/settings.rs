// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How the home is set up.

use crate::Admitted;
use crate::awaited::awaited;

/// Those of them this home does not answer.
pub(super) const AWAITED: &[&str] = &["settings.get"];

awaited! {
    SettingsHandlers {
        get: Admitted<SettingsGet>,
    }
}
