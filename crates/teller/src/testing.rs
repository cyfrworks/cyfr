// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `tests/support`, for the tests of the rules themselves.

#[path = "../tests/support/mod.rs"]
mod support;

pub(crate) use support::*;

use crate::folder::Folder;

impl Scratch {
    pub(crate) fn folder(&self) -> Folder {
        Folder::open(self.path(), own_user()).unwrap()
    }
}
