// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Open frames: whose each is, and what it is of. A frame says none of it
//! itself.

use std::sync::Arc;

use arca::{AthanorGrant, Tx, WriteTx};
use prima::digest::Digest;
use prima::{EntryRef, FrameId, PersonId, Refusal, SharedThreadId, ThreadId};

use crate::Core;
use crate::gate::Caller;
use crate::ports::EntryFacts;

/// What a frame's data is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FrameBinding {
    /// The tincture's own.
    Tincture,
    Thread(ThreadId),
    Shared(SharedThreadId),
}

/// A frame about to be opened.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NewFrame {
    /// The version, and its manifest.
    pub entry: EntryRef,
    pub manifest: Digest,
    pub binding: FrameBinding,
}

/// A frame's own row, read in this transaction.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FrameContext {
    pub frame: FrameId,
    pub person: PersonId,
    pub entry: EntryRef,
    pub manifest: Digest,
    pub binding: FrameBinding,
}

pub struct Frames {
    core: Arc<Core>,
    entries: Arc<dyn EntryFacts>,
}

impl Frames {
    pub(crate) fn new(core: Arc<Core>, entries: Arc<dyn EntryFacts>) -> Self {
        Self { core, entries }
    }

    /// Opens a frame for the grant's person, in the session that asked.
    pub fn open(
        &self,
        tx: &WriteTx<'_>,
        grant: &AthanorGrant<'_>,
        frame: NewFrame,
    ) -> Result<FrameId, Refusal> {
        let _ = &self.entries;
        todo!()
    }

    /// The frame, if it is open and what it stood on still stands. It is
    /// refused alike whether it ended or never was.
    pub fn enter<'x>(&self, tx: &impl Tx<'x>, frame: FrameId) -> Result<FrameContext, Refusal> {
        todo!()
    }

    /// The caller a frame's own message is from: its person, held to what
    /// the frame may do.
    pub async fn caller(&self, frame: FrameId) -> Result<Caller, Refusal> {
        todo!()
    }

    pub fn close(&self, tx: &WriteTx<'_>, frame: FrameId) -> Result<(), Refusal> {
        todo!()
    }
}
