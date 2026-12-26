// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whether something may be said where others read, decided in the
//! transaction that says it.

use std::marker::PhantomData;
use std::sync::Arc;

use arca::SharedTx;
use prima::digest::Digest;
use prima::flow::Widening;
use prima::{Actor, Refusal, ScopeSet, SharedThreadId};

use crate::Core;
use crate::live::Live;

/// What a run or a turn is about to write into a shared thread.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Said {
    pub by: Actor,
    /// Everything it drew on.
    pub read_scopes: ScopeSet,
    /// Of exactly what is written.
    pub digest: Digest,
}

/// This may be said here, in this transaction. What writes into a shared
/// thread for a run or a turn takes one, by value.
#[must_use]
pub struct Cleared<'x> {
    thread: SharedThreadId,
    digest: Digest,
    _brand: PhantomData<fn(&'x ()) -> &'x ()>,
}

impl Cleared<'_> {
    pub fn thread(&self) -> SharedThreadId {
        self.thread
    }

    /// Of what was cleared. The writer compares it with what it writes.
    pub fn digest(&self) -> Digest {
        self.digest
    }
}

#[must_use]
pub enum Clearance<'x> {
    Cleared(Cleared<'x>),
    /// Someone seated there could not have read it. Nothing is written, and
    /// the person is asked.
    Wider(Widening),
}

pub struct Flow {
    core: Arc<Core>,
}

impl Flow {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// Decides against whoever sits there in `tx`.
    pub fn clear<'x>(&self, tx: &SharedTx<'_, 'x>, said: &Said) -> Result<Clearance<'x>, Refusal> {
        todo!()
    }
}

/// What is decided of what is said where others read.
pub(crate) trait Speaking: Send + Sync {}

impl Speaking for Live {}
