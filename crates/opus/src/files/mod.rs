// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A person's files, and what they offer of them to another.

use crate::Opus;

pub struct Files<'o> {
    pub(crate) opus: &'o Opus,
}
