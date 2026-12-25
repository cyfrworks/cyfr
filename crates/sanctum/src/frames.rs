// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Open frames: whose each is, and what it is of. A frame says none of it
//! itself.

use std::sync::Arc;

use arca::{AthanorGrant, Tx, WriteTx};
use prima::digest::Digest;
use prima::{EntryRef, FrameId, PersonId, Refusal, SessionId, SharedThreadId, ThreadId};

use crate::Core;
use crate::gate::{Caller, Session};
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
    /// The session it was opened in, and ends with.
    pub session: SessionId,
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

    /// Opens a frame for the grant's person, in the session whose kernel
    /// asked (`Admitted::session`). It ends when the session does.
    ///
    /// The grant is one of this very transaction:
    ///
    /// ```no_run
    /// # use sanctum::{Frames, NewFrame, Session};
    /// fn same<'x>(
    ///     frames: &Frames,
    ///     tx: &arca::WriteTx<'x>,
    ///     grant: &arca::AthanorGrant<'x>,
    ///     (session, frame): (&Session, NewFrame),
    /// ) {
    ///     let _ = frames.open(tx, grant, session, frame);
    /// }
    /// ```
    ///
    /// and one of another that is open beside it does not compile:
    ///
    /// ```compile_fail
    /// # use sanctum::{Frames, NewFrame, Session};
    /// fn sibling<'x, 'y>(
    ///     frames: &Frames,
    ///     tx: &arca::WriteTx<'x>,
    ///     grant: &arca::AthanorGrant<'y>,
    ///     (session, frame): (&Session, NewFrame),
    /// ) {
    ///     let _ = frames.open(tx, grant, session, frame);
    /// }
    /// ```
    pub fn open<'x>(
        &self,
        tx: &WriteTx<'x>,
        grant: &AthanorGrant<'x>,
        session: &Session,
        frame: NewFrame,
    ) -> Result<FrameId, Refusal> {
        let _ = &self.entries;
        todo!()
    }

    /// Keeps a frame its kernel still shows from expiring.
    pub fn renew(
        &self,
        tx: &WriteTx<'_>,
        session: &Session,
        frame: FrameId,
    ) -> Result<(), Refusal> {
        todo!()
    }

    /// The frame, if it is open and what it stood on still stands. It is
    /// refused alike whether it ended or never was.
    pub fn enter<'x>(&self, tx: &impl Tx<'x>, frame: FrameId) -> Result<FrameContext, Refusal> {
        todo!()
    }

    /// The caller a frame's own message is from: its person, in the frame's
    /// session, held to what the frame may do. The message came over the
    /// socket of `session`, and a frame another session opened is refused as
    /// one that never was.
    pub async fn caller(&self, session: &Session, frame: FrameId) -> Result<Caller, Refusal> {
        todo!()
    }

    /// Ends a frame of `session`, and every card it raised.
    pub fn revoke(
        &self,
        tx: &WriteTx<'_>,
        session: &Session,
        frame: FrameId,
    ) -> Result<(), Refusal> {
        todo!()
    }
}
