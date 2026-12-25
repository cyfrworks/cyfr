// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Reading the account directory over HTTP, at the one address the home was
//! told.

use prima::Refusal;
use prima::task::BoxFuture;
use sanctum::DirectoryTransport;

pub(crate) struct PinnedDirectory {
    base: String,
}

impl PinnedDirectory {
    pub(crate) fn new(base: &str) -> Self {
        Self {
            base: base.to_owned(),
        }
    }
}

impl DirectoryTransport for PinnedDirectory {
    fn log(&self, account: &str, from: u64) -> BoxFuture<'_, Result<Vec<u8>, Refusal>> {
        todo!()
    }
}
