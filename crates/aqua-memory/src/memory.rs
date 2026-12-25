// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Recalling what was remembered.

use arca::{AthanorRead, SharedRead};
use prima::{Refusal, ScopeId, ScopeSet};

#[derive(Clone, PartialEq, Eq)]
pub struct RecallQuery {
    pub words: String,
    pub limit: u32,
}

#[derive(Clone, PartialEq, Eq)]
pub struct MemoryHit {
    pub text: String,
    /// Where it was learned.
    pub learned_in: ScopeId,
    /// Everything it was written from. Whoever loads it has read these too.
    pub source_scopes: ScopeSet,
}

prima::lengths_only! {
    RecallQuery { words }
    MemoryHit { text }
}

pub struct Memory;

impl Memory {
    /// What is remembered in the person's own athanor and in each thread
    /// they sit in now. A seat that is gone reaches nothing.
    pub fn recall(
        own: &AthanorRead<'_, '_>,
        seated: &[SharedRead<'_, '_>],
        query: &RecallQuery,
    ) -> Result<Vec<MemoryHit>, Refusal> {
        todo!()
    }
}
