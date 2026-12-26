// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Feeds: what a reagent's function last returned, kept fresh under a name.

use crate::Opus;

pub struct Feeds<'o> {
    pub(crate) opus: &'o Opus,
}
