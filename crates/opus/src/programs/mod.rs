// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Programs a person runs apart from the home, and their sessions.

use crate::Opus;

pub struct Programs<'o> {
    pub(crate) opus: &'o Opus,
}
