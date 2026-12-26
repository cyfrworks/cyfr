// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Servers outside the home whose tools its people use.

use crate::Opus;

pub struct ToolServers<'o> {
    pub(crate) opus: &'o Opus,
}
