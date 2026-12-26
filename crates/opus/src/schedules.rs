// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Schedules: what starts something at its time.

use crate::Opus;

pub struct Schedules<'o> {
    pub(crate) opus: &'o Opus,
}
