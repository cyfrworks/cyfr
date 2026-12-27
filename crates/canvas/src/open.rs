// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The one door to a canvas's rows. It asks two things in the transaction
//! that uses the answer: whether the caller is let act in that thread, and
//! whether their right to it stands.
//!
//! A seat says that a person may be in a thread. It does not say that a turn
//! of theirs was asked to act there, so a turn is held to its own place too,
//! which is read under its live fence.

use arca::{
    AthanorGrant, AthanorRead, AthanorTx, EitherRead, ReadTx, ScopedRead as _, SharedTx, Tx,
    WriteTx,
};
use prima::{
    AthanorId, Class, Operation, Reason, Refusal, ScopeId, SharedThreadId, ThreadId, ThreadRef,
};
use sanctum::{Admitted, Place, Repeat};

use crate::ports::OwnThreads;

/// What there is not, and what a caller is not told there is: a thread, a
/// node, an asset and a blob alike.
pub(crate) const NOT_FOUND: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("not_found"),
    "There is nothing here.",
);
const ARCHIVED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("thread_archived"),
    "This thread was put away. Bring it back to draw on it.",
);

/// That its caller was let in, which only `open` says.
pub struct LetIn(());

/// A canvas that its caller may write, in the transaction they were let in
/// by.
pub enum Opened<'t, 'x> {
    Own(AthanorTx<'t, 'x>, ThreadId, LetIn),
    Shared(SharedTx<'t, 'x>, SharedThreadId, LetIn),
}

/// Fails unless `place`, where a turn may act, is of `thread`. A person has
/// none, and goes by their right alone.
fn acts_there(place: Option<Place>, thread: ThreadRef) -> Result<(), Refusal> {
    match place {
        Some(place) if !place.is_of(thread) => Err(NOT_FOUND),
        _ => Ok(()),
    }
}

/// Opens `thread` for `call` to write.
pub fn open<'t, 'x, O: Operation>(
    call: &Admitted<O>,
    tx: &'t WriteTx<'x>,
    threads: &dyn OwnThreads,
    thread: ThreadRef,
) -> Result<Opened<'t, 'x>, Refusal> {
    acts_there(call.place(tx)?, thread)?;
    match thread {
        ThreadRef::Own(thread) => {
            let grant = call.enter(tx)?;
            let own = threads.thread(&tx.read_athanor(&grant), thread)?;
            if own.ok_or(NOT_FOUND)?.archived {
                return Err(ARCHIVED);
            }
            Ok(Opened::Own(tx.athanor(&grant), thread, LetIn(())))
        }
        ThreadRef::Shared(thread) => {
            let seat = call.seat(tx, thread)?;
            Ok(Opened::Shared(tx.shared(&seat), thread, LetIn(())))
        }
    }
}

/// The same for a call that reads.
pub(crate) fn look<'t, 'x, O: Operation>(
    call: &Admitted<O>,
    tx: &'t ReadTx<'x>,
    threads: &dyn OwnThreads,
    thread: ThreadRef,
) -> Result<EitherRead<'t, 'x>, Refusal> {
    acts_there(call.place(tx)?, thread)?;
    match thread {
        ThreadRef::Own(thread) => {
            let rows = tx.athanor(&call.enter(tx)?);
            is_there(&rows, threads, thread)?;
            Ok(EitherRead::Athanor(rows))
        }
        ThreadRef::Shared(thread) => Ok(EitherRead::Shared(tx.shared(&call.seat(tx, thread)?))),
    }
}

/// Fails unless `thread` is one of the person's own whose rows these are.
pub(crate) fn is_there(
    rows: &AthanorRead<'_, '_>,
    threads: &dyn OwnThreads,
    thread: ThreadId,
) -> Result<(), Refusal> {
    threads.thread(rows, thread)?.map(drop).ok_or(NOT_FOUND)
}

/// The same door for a call that is made again: the live fence, the place
/// and, in a shared thread, the live seat that a first call would need. What
/// it gives is where the kept answer is, which is the caller's own athanor.
pub(crate) fn reopen<'t, 'x, O: Operation>(
    call: &Repeat<O>,
    tx: &'t ReadTx<'x>,
    threads: &dyn OwnThreads,
    thread: ThreadRef,
) -> Result<AthanorRead<'t, 'x>, Refusal> {
    acts_there(call.place(tx)?, thread)?;
    // The rows the first call reached, whose right is asked for again here.
    call.read(tx)?;
    let own = tx.athanor(&call.enter(tx)?);
    if let ThreadRef::Own(thread) = thread {
        is_there(&own, threads, thread)?;
    }
    Ok(own)
}

/// The caller's own athanor, by the grant they entered it with.
pub(crate) fn own_of<'x>(tx: &impl Tx<'x>, grant: &AthanorGrant<'x>) -> Result<AthanorId, Refusal> {
    match tx.read_athanor(grant).scope() {
        ScopeId::Athanor(own) => Ok(own),
        ScopeId::Shared(_) => Err(NOT_FOUND),
    }
}
