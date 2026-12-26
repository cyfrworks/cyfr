// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Open frames: whose each is, and what it is of. A frame says none of it
//! itself.

use std::sync::Arc;

use arca::{AthanorGrant, AthanorRead, Head, ReadTx, Tx, WallTime, WriteTx};
use prima::digest::Digest;
use prima::{
    Class, EntryRef, FrameId, PersonId, Reason, Refusal, SessionId, SharedThreadId, ThreadId,
};

use crate::Core;
use crate::entropy;
use crate::gate::{Basis, Caller, NOWHERE, PersonCaller, Session};
use crate::live::whose;
use crate::rows::FrameRow;
use crate::tables::Rows;

/// Rises when a kernel closes a frame, and when a seat in a shared thread is
/// taken away with the frames its person had there: whoever waits for something the frame
/// asked, over whichever socket, looks again whether it is open. One that
/// ends with its session needs no telling, since every socket of that session
/// ends too.
pub const FRAMES: Head = Head::new("sanctum.frame.closed");

/// How long a frame stays open without its kernel renewing it.
const FRAME_MS: u64 = 12 * 60 * 60 * 1_000;

/// A frame that ended and one that never was, said alike.
const NO_FRAME: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("frame_not_found"),
    "There is no such frame.",
);
const NO_TINCTURE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("tincture_not_found"),
    "There is no such tincture here.",
);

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

/// A frame's own row, as `Frames::enter` read it in a transaction. Whoever
/// serves a frame takes one, and only that reading makes one:
///
/// ```compile_fail,E0451
/// fn forge(of: sanctum::FrameContext, frame: prima::FrameId) -> sanctum::FrameContext {
///     sanctum::FrameContext { frame, ..of }
/// }
/// ```
#[derive(Debug)]
#[must_use]
pub struct FrameContext {
    frame: FrameId,
    session: SessionId,
    person: PersonId,
    entry: EntryRef,
    manifest: Digest,
    binding: FrameBinding,
}

impl FrameContext {
    pub fn frame(&self) -> FrameId {
        self.frame
    }

    /// The session it was opened in, and ends with.
    pub fn session(&self) -> SessionId {
        self.session
    }

    pub fn person(&self) -> PersonId {
        self.person
    }

    /// The version it shows.
    pub fn entry(&self) -> &EntryRef {
        &self.entry
    }

    pub fn manifest(&self) -> Digest {
        self.manifest
    }

    /// What its data is.
    pub fn binding(&self) -> FrameBinding {
        self.binding
    }
}

pub struct Frames {
    core: Arc<Core>,
}

/// The frame `id`, if it is open at `now` in a session that goes on.
fn open(core: &Core, rows: &Rows<'_, '_>, id: FrameId, now: u64) -> Result<FrameRow, Refusal> {
    let row = rows.frame(id)?.filter(|row| row.open).ok_or(NO_FRAME)?;
    let session = rows.session(row.session)?.filter(|session| !session.ended);
    // The session is asked before the frame's own time, which is never past
    // it: one that is found over is over for good.
    let going = session.and_then(|it| core.sessions.of(it.id, WallTime(it.expires_at)));
    let goes_on = going.is_some_and(|going| !going.is_over(WallTime(now)));
    if goes_on && now < row.expires_at {
        Ok(row)
    } else {
        Err(NO_FRAME)
    }
}

impl Frames {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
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
        let (rows, now) = (self.core.rows_mut(tx), tx.now().0);
        let athanor = rows.athanor(grant.athanor())?.ok_or(NO_TINCTURE)?;
        // The session is the grant's own person's, and goes on.
        let held = rows
            .session(session.id())?
            .filter(|row| row.person == athanor.person && !row.ended);
        let held = held.ok_or(NO_FRAME)?;
        if session.is_over(tx.now()) {
            return Err(NO_FRAME);
        }
        if matches!(frame.binding, FrameBinding::Shared(_)) {
            return Err(NOWHERE);
        }
        // What is opened is the version its owner has, and no other.
        let facts = self
            .core
            .entries
            .frame(&tx.read_athanor(grant), &frame.entry)?;
        let facts = facts.filter(|facts| facts.manifest == frame.manifest);
        facts.ok_or(NO_TINCTURE)?;
        let row = FrameRow {
            id: FrameId::mint(now, entropy::bytes()?),
            person: athanor.person,
            athanor: athanor.id,
            session: held.id,
            entry: frame.entry,
            manifest: frame.manifest,
            binding: frame.binding,
            share: None,
            expires_at: held.expires_at.min(now + FRAME_MS),
            open: true,
        };
        rows.add_frame(&row)?;
        Ok(row.id)
    }

    /// Keeps a frame its kernel still shows from expiring.
    pub fn renew(
        &self,
        tx: &WriteTx<'_>,
        session: &Session,
        frame: FrameId,
    ) -> Result<(), Refusal> {
        let (rows, now) = (self.core.rows_mut(tx), tx.now().0);
        let of_session = |row: &FrameRow| row.session == session.id();
        let mut row = open(&self.core, &rows, frame, now)?;
        if !of_session(&row) || session.is_over(tx.now()) {
            return Err(NO_FRAME);
        }
        row.expires_at = session.expires_at().0.min(now + FRAME_MS);
        Ok(rows.set_frame(&row)?)
    }

    /// The frame, if it is open and what it stood on still stands. It is
    /// refused alike whether it ended or never was.
    pub fn enter<'x>(&self, tx: &impl Tx<'x>, frame: FrameId) -> Result<FrameContext, Refusal> {
        let rows = self.core.rows(tx);
        let row = open(&self.core, &rows, frame, tx.now().0)?;
        whose(&rows, row.person, None).map_err(|_| NO_FRAME)?;
        Ok(FrameContext {
            frame: row.id,
            session: row.session,
            person: row.person,
            entry: row.entry,
            manifest: row.manifest,
            binding: row.binding,
        })
    }

    /// The caller a frame's own message is from: its person, in the frame's
    /// session, held to what the frame may do. The message came over the
    /// socket of `session`, and a frame another session opened is refused as
    /// one that never was.
    pub async fn caller(&self, session: &Session, frame: FrameId) -> Result<Caller, Refusal> {
        let (core, of) = (self.core.clone(), session.id());
        let found = self.core.store.read(move |tx| {
            let rows = core.rows(tx);
            let row = open(&core, &rows, frame, tx.now().0)?;
            let held = rows.session(row.session)?.filter(|held| held.id == of);
            let held = held.ok_or(NO_FRAME)?;
            Ok::<_, Refusal>((row.person, held.ingress))
        });
        let (person, ingress) = found.await?;
        if session.is_over(self.core.store.now()) {
            return Err(NO_FRAME);
        }
        Ok(Caller::Person(PersonCaller {
            person,
            ingress,
            session: Some(session.clone()),
            frame: Some(frame),
        }))
    }

    /// The rows of the athanor a frame of `session` is open in, if both go on
    /// in `tx`: what became of a run its message started is read from them.
    /// The frame's row says whose they are, and they are opened as a call its
    /// person makes in that session opens them (`Core::enter`).
    pub fn read<'t, 'x>(
        &self,
        tx: &'t ReadTx<'x>,
        session: &Session,
        frame: FrameId,
    ) -> Result<AthanorRead<'t, 'x>, Refusal> {
        let rows = self.core.rows(tx);
        let row = open(&self.core, &rows, frame, tx.now().0)?;
        if row.session != session.id() {
            return Err(NO_FRAME);
        }
        let basis = Basis {
            found: whose(&rows, row.person, None).map_err(|_| NO_FRAME)?,
            session: Some(session.clone()),
            execution: None,
        };
        let grant = self.core.enter(tx, &basis).map_err(|_| NO_FRAME)?;
        Ok(tx.athanor(&grant))
    }

    /// Ends a frame of `session`.
    pub fn revoke(
        &self,
        tx: &WriteTx<'_>,
        session: &Session,
        frame: FrameId,
    ) -> Result<(), Refusal> {
        let rows = self.core.rows_mut(tx);
        let of_session = |row: &FrameRow| row.session == session.id();
        let Some(mut row) = rows.frame(frame)?.filter(of_session) else {
            return Err(NO_FRAME);
        };
        row.open = false;
        rows.set_frame(&row)?;
        rows.signal(FRAMES);
        Ok(())
    }
}
