// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Open frames: whose each is, and what it is of. A frame says none of it
//! itself.

use std::marker::PhantomData;
use std::sync::Arc;

use arca::{
    Access, AthanorGrant, AthanorRead, EitherRead, Head, ReadTx, SeatCheck, Tx, WallTime, WriteTx,
};
use prima::digest::Digest;
use prima::{
    AthanorId, Class, EntryRef, FrameId, PersonId, Reason, Refusal, SessionId, ShareId,
    SharedThreadId, ThreadId,
};

use crate::Core;
use crate::SharedThreads;
use crate::deck;
use crate::entropy;
use crate::gate::{Basis, Caller, NOWHERE, PersonCaller, Session};
use crate::ports::FrameFacts;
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
/// fn forge<'x>(
///     of: sanctum::FrameContext<'x>,
///     frame: prima::FrameId,
/// ) -> sanctum::FrameContext<'x> {
///     sanctum::FrameContext { frame, ..of }
/// }
/// ```
///
/// It says what was so in that transaction, and is one of no other:
///
/// ```compile_fail
/// fn carry<'a, 'b>(of: sanctum::FrameContext<'a>) -> sanctum::FrameContext<'b> {
///     of
/// }
/// ```
#[derive(Debug)]
#[must_use]
pub struct FrameContext<'x> {
    frame: FrameId,
    session: SessionId,
    person: PersonId,
    entry: EntryRef,
    manifest: Digest,
    binding: FrameBinding,
    share: Option<ShareId>,
    _brand: PhantomData<fn(&'x ()) -> &'x ()>,
}

impl FrameContext<'_> {
    fn of(row: FrameRow) -> Self {
        Self {
            frame: row.id,
            session: row.session,
            person: row.person,
            entry: row.entry,
            manifest: row.manifest,
            binding: row.binding,
            share: row.share,
            _brand: PhantomData,
        }
    }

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

/// What the page of a frame is told of whom it is shown to and where.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Shown {
    /// What its person is known by here.
    pub person: String,
    /// What the shared thread it draws is called: its title, or for one of
    /// two people what the other is known by. None for any other frame.
    pub thread: Option<String>,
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
) -> Result<(FrameRow, AthanorGrant<'x>, Option<SeatCheck<'x>>), Refusal> {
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
        reduces: false,
    };
    let seat = match row.binding {
        FrameBinding::Shared(thread) => Some(core.seat(tx, &basis, thread).map_err(gone)?),
        FrameBinding::Tincture | FrameBinding::Thread(_) => None,
    };
    let grant = core.enter(tx, &basis).map_err(gone)?;
    Ok((row, grant, seat))
}

/// The athanor a frame is open in, by the right it was opened by.
pub(crate) enum Place<'x> {
    /// Its person's own.
    Own(AthanorGrant<'x>),
    /// The same, with their seat in the shared thread it draws.
    Seated(AthanorGrant<'x>, SeatCheck<'x>),
    /// A share's owner's, which its person visits.
    Visit(SharedUse<'x>),
}

impl<'x> Place<'x> {
    pub(crate) fn grant(&self) -> &AthanorGrant<'x> {
        match self {
            Self::Own(grant) | Self::Seated(grant, _) => grant,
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
    let (row, own, seat) = own(core, tx, frame, of)?;
    let place = match row.share {
        None => match seat {
            None => Place::Own(own),
            Some(seat) => Place::Seated(own, seat),
        },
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

/// Ends the visits by `share` of those whom it `ends` for, in the commit
/// that revokes it or gives it another audience. Whoever is still of that
/// audience keeps theirs.
pub(crate) fn end_of_share(
    rows: &RowsMut<'_, '_>,
    share: ShareId,
    ends: impl Fn(PersonId) -> Result<bool, Refusal>,
) -> Result<(), Refusal> {
    let mut ending = Vec::new();
    for frame in rows.frames_by(share)? {
        if ends(frame.person)? {
            ending.push(frame);
        }
    }
    Ok(end(rows, ending)?)
}

/// Ends the frames of `entry` in `athanor` that show one of `manifests`. One
/// of a shared thread shows that thread's own page, which nothing in its
/// person's athanor changes.
pub(crate) fn end_of_manifests(
    rows: &RowsMut<'_, '_>,
    athanor: AthanorId,
    entry: &EntryRef,
    manifests: &[Digest],
) -> Kept<()> {
    let open = rows.frames_in(athanor)?.into_iter();
    let shows = |frame: &FrameRow| {
        !matches!(frame.binding, FrameBinding::Shared(_))
            && names(&entry.unversioned(), &frame.entry)
            && manifests.contains(&frame.manifest)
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
        let facts = self.shown(tx, grant, &frame)?;
        self.add(tx, self.opens(tx, grant, session)?, frame, facts)
    }

    /// Opens a frame of the page the shared thread `seat` is in has of its
    /// own, whatever the grant's person has in their athanor: what its data
    /// is, everyone who sits there reads. It ends with the seat, and with
    /// the session.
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
        let facts = self.core.entries.page(&tx.shared(seat))?;
        self.add(tx, opens, frame, facts)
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
        let facts = self.shown(tx, used.grant(), &frame)?;
        self.add(tx, opens, frame, facts)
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

    /// What the athanor of `grant` has under the name `frame` is opened by.
    fn shown<'x>(
        &self,
        tx: &WriteTx<'x>,
        grant: &AthanorGrant<'x>,
        frame: &NewFrame,
    ) -> Result<Option<FrameFacts>, Refusal> {
        let entries = &self.core.entries;
        entries.frame(&tx.read_athanor(grant), &frame.entry)
    }

    /// `facts` are of what there is to open where the frame is of.
    fn add<'x>(
        &self,
        tx: &WriteTx<'x>,
        opens: Opens<'_, 'x>,
        frame: NewFrame,
        facts: Option<FrameFacts>,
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
        // What is opened is the version that is there, and no other.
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
    pub fn enter<'x>(&self, tx: &impl Tx<'x>, frame: FrameId) -> Result<FrameContext<'x>, Refusal> {
        Ok(FrameContext::of(entered(&self.core, tx, frame, None)?.0))
    }

    /// Ends every frame that draws the shared thread of `seat`, in the commit
    /// that gives the thread another page: whoever has one open opens it
    /// again, and is shown the new one.
    pub fn redrawn<'x>(&self, tx: &WriteTx<'x>, seat: &SeatCheck<'x>) -> Result<(), Refusal> {
        let (rows, thread) = (self.core.rows_mut(tx), seat.thread());
        for (seated, _) in self.core.judge.sitting(&self.core.rows(tx), thread)? {
            let open = rows.frames_of(seated.person)?.into_iter();
            let draws =
                |it: &FrameRow| it.share.is_none() && it.binding == FrameBinding::Shared(thread);
            end(&rows, open.filter(draws))?;
        }
        Ok(())
    }

    /// What the page of `open` is told of its person, and of the shared
    /// thread it draws, as `tx` has them.
    pub fn told<'x>(&self, tx: &impl Tx<'x>, open: &FrameContext<'x>) -> Result<Shown, Refusal> {
        let (rows, judge) = (self.core.rows(tx), &self.core.judge);
        let thread = match open.binding {
            FrameBinding::Tincture | FrameBinding::Thread(_) => None,
            FrameBinding::Shared(thread) => {
                let threads = SharedThreads::new(self.core.clone());
                Some(threads.title(tx, thread, open.person)?)
            }
        };
        Ok(Shown {
            person: judge.named(&rows, open.person)?.account,
            thread,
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

    /// The rows what a frame of `session` keeps is in, with the frame, if both
    /// go on in `tx`: those of the athanor it is open in, or of the shared
    /// thread it draws, by its person's seat there.
    pub fn keeps<'t, 'x>(
        &self,
        tx: &'t ReadTx<'x>,
        session: &Session,
        frame: FrameId,
    ) -> Result<(FrameContext<'x>, EitherRead<'t, 'x>), Refusal> {
        let (row, place) = entered(&self.core, tx, frame, Some(session))?;
        let rows = match &place {
            Place::Seated(_, seat) => EitherRead::Shared(tx.shared(seat)),
            Place::Own(_) | Place::Visit(_) => EitherRead::Athanor(tx.athanor(place.grant())),
        };
        Ok((FrameContext::of(row), rows))
    }

    /// Which of `frames`, opened in `session`, are over while it goes on.
    /// Once the session itself is, so are all of them, and none is named.
    pub fn over<'x>(
        &self,
        tx: &ReadTx<'x>,
        session: &Session,
        frames: &[FrameId],
    ) -> Result<Vec<FrameId>, Refusal> {
        let held = self.core.rows(tx).session(session.id())?;
        if held.is_none_or(|held| held.ended) || session.is_over(tx.now()) {
            return Ok(Vec::new());
        }
        let mut over = Vec::new();
        for frame in frames {
            match entered(&self.core, tx, *frame, Some(session)) {
                Ok(_) => {}
                Err(why) if why.class == Class::NotFound => over.push(*frame),
                Err(why) => return Err(why),
            }
        }
        Ok(over)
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
