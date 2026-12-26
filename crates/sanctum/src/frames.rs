// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Open frames: whose each is, and what it is of. A frame says none of it
//! itself.

use std::sync::Arc;

use arca::{Access, AthanorGrant, AthanorRead, Head, ReadTx, SeatCheck, Tx, WallTime, WriteTx};
use prima::digest::Digest;
use prima::{
    AthanorId, Class, EntryRef, FrameId, PersonId, Reason, Refusal, SessionId, ShareId,
    SharedThreadId, ThreadId,
};

use crate::Core;
use crate::deck;
use crate::entropy;
use crate::gate::{Basis, Caller, NOWHERE, PersonCaller, Session};
use crate::rows::{Audience, CardState, FrameRow, Kept, Subject};
use crate::shares::{SharedUse, Shares};
use crate::tables::{Rows, RowsMut};

/// Rises when a frame ends before its time: its kernel closed it, or the
/// right it was opened by is gone. Whoever waits for something the frame
/// asked, over whichever socket, looks again whether it is open.
pub const FRAMES: Head = Head::new("sanctum.frame.closed");

/// How long a frame stays open without its kernel renewing it.
const FRAME_MS: u64 = 12 * 60 * 60 * 1_000;

/// A frame that ended and one that never was, said alike.
pub(crate) const NO_FRAME: Refusal = Refusal::new(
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
    share: Option<ShareId>,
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

    /// The share it is a visit by: its data is the share's owner's then. None
    /// for a frame in its person's own athanor.
    pub fn share(&self) -> Option<ShareId> {
        self.share
    }
}

pub struct Frames {
    pub(crate) core: Arc<Core>,
}

/// The frame `id`, if it is open at `now` in a session that goes on, with
/// that session.
fn open(
    core: &Core,
    rows: &Rows<'_, '_>,
    id: FrameId,
    now: u64,
) -> Result<(FrameRow, Session), Refusal> {
    let row = rows.frame(id)?.filter(|row| row.open).ok_or(NO_FRAME)?;
    let session = rows.session(row.session)?.filter(|session| !session.ended);
    // The session is asked before the frame's own time, which is never past
    // it: one that is found over is over for good.
    let going = session.and_then(|it| core.sessions.of(it.id, WallTime(it.expires_at)));
    let going = going.filter(|going| !going.is_over(WallTime(now)));
    let going = going.filter(|_| now < row.expires_at).ok_or(NO_FRAME)?;
    let id = row.session;
    Ok((row, Session { id, going }))
}

/// What whoever serves a frame is told once its right is gone: that there is
/// no such frame. The home's own trouble is said as it is.
fn gone(why: Refusal) -> Refusal {
    match why.class {
        Class::Unauthenticated | Class::Forbidden | Class::NotFound => NO_FRAME,
        _ => why,
    }
}

/// An open frame, and its person's own athanor as a call they make in its
/// session enters it (`Core::enter`). One of a shared thread is entered by
/// their seat there too, as such a call is (`Core::seat`). `of` is the
/// session that asks, where one does: a frame another opened is refused as
/// one that never was.
pub(crate) fn own<'x>(
    core: &Core,
    tx: &impl Tx<'x>,
    frame: FrameId,
    of: Option<&Session>,
) -> Result<(FrameRow, AthanorGrant<'x>), Refusal> {
    let rows = core.rows(tx);
    let (row, session) = open(core, &rows, frame, tx.now().0)?;
    if of.is_some_and(|of| of.id() != row.session || of.is_over(tx.now())) {
        return Err(NO_FRAME);
    }
    let found = core.judge.whose(&rows, row.person, None).map_err(gone)?;
    let basis = Basis {
        found,
        session: Some(session),
        device: None,
        execution: None,
    };
    if let FrameBinding::Shared(thread) = row.binding {
        drop(core.seat(tx, &basis, thread).map_err(gone)?);
    }
    let grant = core.enter(tx, &basis).map_err(gone)?;
    Ok((row, grant))
}

/// The athanor a frame is open in, by the right it was opened by.
pub(crate) enum Place<'x> {
    /// Its person's own.
    Own(AthanorGrant<'x>),
    /// A share's owner's, which its person visits.
    Visit(SharedUse<'x>),
}

impl<'x> Place<'x> {
    pub(crate) fn grant(&self) -> &AthanorGrant<'x> {
        match self {
            Self::Own(grant) => grant,
            Self::Visit(used) => used.grant(),
        }
    }
}

/// An open frame and the athanor it is open in, entered as a call its person
/// makes there themselves is: their own by `own`, and a visited one by its
/// share (`Shares::enter`).
pub(crate) fn entered<'x>(
    core: &Arc<Core>,
    tx: &impl Tx<'x>,
    frame: FrameId,
    of: Option<&Session>,
) -> Result<(FrameRow, Place<'x>), Refusal> {
    let (row, own) = own(core, tx, frame, of)?;
    let place = match row.share {
        None => Place::Own(own),
        Some(share) => {
            let used = Shares::new(core.clone()).enter(tx, row.person, share);
            Place::Visit(used.map_err(gone)?)
        }
    };
    if place.grant().athanor() == row.athanor {
        Ok((row, place))
    } else {
        Err(NO_FRAME)
    }
}

/// Whether `named` names `entry`: that very version of it, or whichever is
/// active when it names none.
pub(crate) fn names(named: &EntryRef, entry: &EntryRef) -> bool {
    named == entry || (named.version().is_none() && entry.unversioned() == *named)
}

/// Ends `frames`, and withdraws what each asked that still waits.
fn end(rows: &RowsMut<'_, '_>, frames: impl IntoIterator<Item = FrameRow>) -> Kept<()> {
    for mut frame in frames {
        frame.open = false;
        rows.set_frame(&frame)?;
        let asked = rows.cards_waiting(frame.athanor)?;
        for mut card in asked.into_iter().filter(|it| it.frame == Some(frame.id)) {
            card.state = CardState::Withdrawn;
            deck::close(rows, &mut card)?;
        }
        rows.signal(FRAMES);
    }
    Ok(())
}

/// Ends every frame opened in `session`, in the commit that ends it.
pub(crate) fn end_of_session(rows: &RowsMut<'_, '_>, session: SessionId) -> Kept<()> {
    end(rows, rows.frames_of_session(session)?)
}

/// Ends what `person`'s seat in `thread` let them open, in the commit that
/// takes it away: their frames of the thread, and their visits by what is
/// shared with whoever sits there.
pub(crate) fn end_of_seat(
    rows: &RowsMut<'_, '_>,
    thread: SharedThreadId,
    person: PersonId,
) -> Kept<()> {
    for frame in rows.frames_of(person)? {
        let by_seat = match frame.share {
            None => frame.binding == FrameBinding::Shared(thread),
            Some(share) => {
                let share = rows.share(share)?;
                share.is_some_and(|share| share.audience == Audience::Thread(thread))
            }
        };
        if by_seat {
            end(rows, [frame])?;
        }
    }
    Ok(())
}

/// Ends the same of everyone who sits in `thread`, in the commit that closes
/// it. Whoever closes one and takes the seats away with it calls this first.
pub(crate) fn end_of_thread(rows: &RowsMut<'_, '_>, thread: SharedThreadId) -> Kept<()> {
    for seat in rows.seats(thread)? {
        end_of_seat(rows, thread, seat.person)?;
    }
    Ok(())
}

/// Ends every visit by `share`, in the commit that revokes it or gives it
/// another audience. Whoever is still of that audience opens it again.
pub(crate) fn end_of_share(rows: &RowsMut<'_, '_>, share: ShareId) -> Kept<()> {
    let Some(row) = rows.share(share)? else {
        return Ok(());
    };
    let visits = rows.frames_in(row.athanor)?.into_iter();
    end(rows, visits.filter(|frame| frame.share == Some(share)))
}

/// Ends every frame of `entry` in `athanor`, whoever opened it, in the
/// commit that replaces or removes the entry: of that version, or of every
/// one when it names none.
pub(crate) fn end_of_entry(
    rows: &RowsMut<'_, '_>,
    athanor: AthanorId,
    entry: &EntryRef,
) -> Kept<()> {
    let open = rows.frames_in(athanor)?.into_iter();
    end(rows, open.filter(|frame| names(entry, &frame.entry)))
}

/// Ends the frames of `entry` in `athanor` that show one of `manifests`.
pub(crate) fn end_of_manifests(
    rows: &RowsMut<'_, '_>,
    athanor: AthanorId,
    entry: &EntryRef,
    manifests: &[Digest],
) -> Kept<()> {
    let open = rows.frames_in(athanor)?.into_iter();
    let shows = |frame: &FrameRow| {
        names(&entry.unversioned(), &frame.entry) && manifests.contains(&frame.manifest)
    };
    end(rows, open.filter(shows))
}

/// Ends every frame of `person`'s and every visit to their athanor, in the
/// commit that denies them or archives it.
pub(crate) fn end_of_person(rows: &RowsMut<'_, '_>, person: PersonId) -> Kept<()> {
    end(rows, rows.frames_of(person)?)?;
    match rows.athanor_of(person)? {
        Some(athanor) => end(rows, rows.frames_in(athanor.id)?),
        None => Ok(()),
    }
}

/// Whose session a frame is opened in, and in which athanor.
struct Opens<'a, 'x> {
    person: PersonId,
    session: &'a Session,
    grant: &'a AthanorGrant<'x>,
    share: Option<ShareId>,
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
        if matches!(frame.binding, FrameBinding::Shared(_)) {
            return Err(NOWHERE);
        }
        self.add(tx, self.opens(tx, grant, session)?, frame)
    }

    /// Opens a frame of the grant's person's own tincture on the shared
    /// thread `seat` is in: what its data is, everyone who sits there reads.
    /// It ends with the seat, and with the session.
    pub fn open_seated<'x>(
        &self,
        tx: &WriteTx<'x>,
        grant: &AthanorGrant<'x>,
        seat: &SeatCheck<'x>,
        session: &Session,
        frame: NewFrame,
    ) -> Result<FrameId, Refusal> {
        let opens = self.opens(tx, grant, session)?;
        let of_seat = frame.binding == FrameBinding::Shared(seat.thread());
        if !of_seat || seat.person() != opens.person {
            return Err(NOWHERE);
        }
        self.add(tx, opens, frame)
    }

    /// Opens a frame of the tincture `used` shares, in its owner's athanor,
    /// for whoever uses it. Its data is the tincture's own there, and nothing
    /// but what the share is of is opened by it. It ends with the share, with
    /// what makes its person one of the share's audience, and with the
    /// session.
    pub fn visit<'x>(
        &self,
        tx: &WriteTx<'x>,
        used: &SharedUse<'x>,
        session: &Session,
        frame: NewFrame,
    ) -> Result<FrameId, Refusal> {
        let share = self.core.rows(tx).share(used.share())?.ok_or(NO_TINCTURE)?;
        let shared = matches!(&share.subject, Subject::Tincture(of) if names(of, &frame.entry));
        if !shared || frame.binding != FrameBinding::Tincture {
            return Err(NO_TINCTURE);
        }
        let opens = Opens {
            person: used.user(),
            session,
            grant: used.grant(),
            share: Some(used.share()),
        };
        self.add(tx, opens, frame)
    }

    /// A frame that `grant`'s own person opens there. Whoever entered an
    /// athanor by a share opens one by that share alone.
    fn opens<'a, 'x>(
        &self,
        tx: &WriteTx<'x>,
        grant: &'a AthanorGrant<'x>,
        session: &'a Session,
    ) -> Result<Opens<'a, 'x>, Refusal> {
        let athanor = self.core.rows(tx).athanor(grant.athanor())?;
        let athanor = athanor.filter(|_| grant.access() == Access::Own);
        Ok(Opens {
            person: athanor.ok_or(NO_TINCTURE)?.person,
            session,
            grant,
            share: None,
        })
    }

    fn add<'x>(
        &self,
        tx: &WriteTx<'x>,
        opens: Opens<'_, 'x>,
        frame: NewFrame,
    ) -> Result<FrameId, Refusal> {
        let (rows, now) = (self.core.rows_mut(tx), tx.now().0);
        let Opens {
            person,
            session,
            grant,
            share,
        } = opens;
        // The session is that very person's, and goes on.
        let held = rows
            .session(session.id())?
            .filter(|row| row.person == person && !row.ended);
        let held = held.ok_or(NO_FRAME)?;
        if session.is_over(tx.now()) {
            return Err(NO_FRAME);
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
            person,
            athanor: grant.athanor(),
            session: held.id,
            entry: frame.entry,
            manifest: frame.manifest,
            binding: frame.binding,
            share,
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
        let (mut row, _) = open(&self.core, &rows, frame, now)?;
        if !of_session(&row) || session.is_over(tx.now()) {
            return Err(NO_FRAME);
        }
        row.expires_at = session.expires_at().0.min(now + FRAME_MS);
        Ok(rows.set_frame(&row)?)
    }

    /// The frame, if it is open and what it stood on still stands in `tx`:
    /// its session, its person, and the seat or the share it was opened by.
    /// It is refused alike whether it ended or never was.
    pub fn enter<'x>(&self, tx: &impl Tx<'x>, frame: FrameId) -> Result<FrameContext, Refusal> {
        let (row, _) = entered(&self.core, tx, frame, None)?;
        Ok(FrameContext {
            frame: row.id,
            session: row.session,
            person: row.person,
            entry: row.entry,
            manifest: row.manifest,
            binding: row.binding,
            share: row.share,
        })
    }

    /// The caller a frame's own message is from: its person, in the frame's
    /// session, held to what the frame may do. The message came over the
    /// socket of `session`, and a frame another session opened is refused as
    /// one that never was.
    pub async fn caller(&self, session: &Session, frame: FrameId) -> Result<Caller, Refusal> {
        let (core, of) = (self.core.clone(), session.clone());
        let found = self.core.store.read(move |tx| {
            let (row, _) = entered(&core, tx, frame, Some(&of))?;
            let held = core.rows(tx).session(row.session)?.ok_or(NO_FRAME)?;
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
            device: None,
            frame: Some(frame),
        }))
    }

    /// The rows of the athanor a frame of `session` is open in, if both go on
    /// in `tx`: what became of a run its message started is read from them.
    /// The frame's row says whose they are, and they are opened by the right
    /// the frame was.
    pub fn read<'t, 'x>(
        &self,
        tx: &'t ReadTx<'x>,
        session: &Session,
        frame: FrameId,
    ) -> Result<AthanorRead<'t, 'x>, Refusal> {
        let (_, place) = entered(&self.core, tx, frame, Some(session))?;
        Ok(tx.athanor(place.grant()))
    }

    /// Ends a frame of `session`, and withdraws what it asked that still
    /// waits.
    pub fn revoke(
        &self,
        tx: &WriteTx<'_>,
        session: &Session,
        frame: FrameId,
    ) -> Result<(), Refusal> {
        let rows = self.core.rows_mut(tx);
        let of_session = |row: &FrameRow| row.session == session.id();
        let row = rows.frame(frame)?.filter(of_session).ok_or(NO_FRAME)?;
        Ok(end(&rows, Some(row).filter(|row| row.open))?)
    }
}
