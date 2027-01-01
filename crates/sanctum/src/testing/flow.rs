// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a test's gates decide of what is said aloud.

use super::*;
use crate::flow::{Heard, Speaking, Spoken};
use crate::tables::RowsMut;

/// Whatever is said there may be.
impl Speaking for Allow {
    fn wider(&self, _rows: &RowsMut<'_, '_>, _spoken: &Spoken<'_>) -> Result<Heard, Refusal> {
        Ok(Heard::Clear)
    }
}

impl Speaking for Refuse {
    fn wider(&self, _rows: &RowsMut<'_, '_>, _spoken: &Spoken<'_>) -> Result<Heard, Refusal> {
        Err(self.why.clone())
    }
}
