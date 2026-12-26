// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Invitations into the home.

use crate::Admitted;
use crate::awaited::awaited;

/// Those of them this home does not answer.
pub(super) const AWAITED: &[&str] = &["invitation.create"];

awaited! {
    InvitationHandlers {
        create: Admitted<InvitationCreate>,
    }
}
