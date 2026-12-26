// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Shares: what one person lets others use.

use crate::awaited::awaited;
use crate::{Admitted, Repeat};

/// Those of them this home does not answer.
pub(super) const AWAITED: &[&str] = &[
    "share.audience",
    "share.create",
    "share.list",
    "share.revoke",
];

awaited! {
    ShareHandlers {
        audience: Admitted<ShareAudience>,
        audience_repeat: Repeat<ShareAudience>,
        create: Admitted<ShareCreate>,
        create_repeat: Repeat<ShareCreate>,
        list: Admitted<ShareList>,
        revoke: Admitted<ShareRevoke>,
    }
}
