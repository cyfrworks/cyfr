// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Webhooks: what starts something when somebody else sends to them.

use crate::Opus;

pub struct Webhooks<'o> {
    pub(crate) opus: &'o Opus,
}
