// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How much memory what a person ran took.

use crate::Opus;

pub struct Usage<'o> {
    pub(crate) opus: &'o Opus,
}
