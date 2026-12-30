// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a transaction demands before it shows a tenant's rows. Sanctum
//! mints each, in the transaction it is for, and each dies with it.
//!
//! A witness opens rows in the transaction it was minted in:
//!
//! ```
//! # use arca::{AthanorGrant, SeatCheck, WriteTx};
//! fn enter<'x>(tx: &WriteTx<'x>, seat: SeatCheck<'x>, grant: AthanorGrant<'x>) {
//!     tx.shared(&seat);
//!     tx.athanor(&grant);
//! }
//! ```
//!
//! and in no other, though both are open:
//!
//! ```compile_fail
//! # use arca::{SeatCheck, WriteTx};
//! fn reuse<'a, 'b>(other: &WriteTx<'b>, seat: SeatCheck<'a>) {
//!     other.shared(&seat);
//! }
//! ```
//!
//! ```compile_fail
//! # use arca::{AthanorGrant, WriteTx};
//! fn reuse<'a, 'b>(other: &WriteTx<'b>, grant: AthanorGrant<'a>) {
//!     other.athanor(&grant);
//! }
//! ```
//!
//! not even in a snapshot read beside a write:
//!
//! ```compile_fail
//! # use arca::{AthanorGrant, ReadTx};
//! fn read_beside<'a, 'b>(snapshot: &ReadTx<'b>, of_the_write: AthanorGrant<'a>) {
//!     snapshot.athanor(&of_the_write);
//! }
//! ```
//!
//! ```compile_fail
//! # use arca::{ReadTx, SeatCheck};
//! fn read_beside<'a, 'b>(snapshot: &ReadTx<'b>, of_the_write: SeatCheck<'a>) {
//!     snapshot.shared(&of_the_write);
//! }
//! ```
//!
//! and what is left of a scope is deleted in no other than where it was
//! found to be erased:
//!
//! ```
//! # use arca::{PurgeCap, WriteTx};
//! fn erase<'x>(tx: &WriteTx<'x>, gone: PurgeCap<'x>) {
//!     tx.purge(&gone);
//! }
//! ```
//!
//! ```compile_fail
//! # use arca::{PurgeCap, WriteTx};
//! fn erase<'a, 'b>(other: &WriteTx<'b>, gone: PurgeCap<'a>) {
//!     other.purge(&gone);
//! }
//! ```
//!
//! What a transaction comes to leaves it, and a witness does not:
//!
//! ```
//! # use arca::{Lane, Store, StoreError};
//! async fn now(store: &Store) -> Result<arca::WallTime, StoreError> {
//!     store.write(Lane::Normal, |tx| Ok(tx.now())).await
//! }
//! ```
//!
//! ```compile_fail
//! # use arca::{AthanorGrant, Lane, SecurityCap, StandingRev, Store, StoreError};
//! async fn keep(store: &Store, cap: SecurityCap, id: prima::AthanorId, rev: StandingRev) {
//!     let _ = store
//!         .write(Lane::Normal, move |tx| {
//!             Ok::<_, StoreError>(AthanorGrant::mint(&cap, tx, id, rev))
//!         })
//!         .await;
//! }
//! ```
//!
//! ```compile_fail
//! # use arca::{Lane, SeatCheck, SecurityCap, StandingRev, Store, StoreError};
//! # use prima::{PersonId, SharedThreadId};
//! async fn keep(
//!     store: &Store,
//!     cap: SecurityCap,
//!     (thread, person): (SharedThreadId, PersonId),
//!     rev: StandingRev,
//! ) {
//!     let _ = store
//!         .write(Lane::Normal, move |tx| {
//!             Ok::<_, StoreError>(SeatCheck::mint(&cap, tx, thread, person, rev))
//!         })
//!         .await;
//! }
//! ```
//!
//! nor is it put down where the next transaction would find it:
//!
//! ```
//! # use arca::{SeatCheck, Lane, Store, StoreError};
//! async fn once(store: &Store, seated: for<'x> fn(&arca::WriteTx<'x>) -> SeatCheck<'x>) {
//!     let write = store.write(Lane::Normal, move |tx| {
//!         let kept = Some(seated(tx));
//!         tx.shared(kept.as_ref().unwrap());
//!         Ok::<_, StoreError>(())
//!     });
//!     let _ = write.await;
//! }
//! ```
//!
//! ```compile_fail,E0521
//! # use arca::{SeatCheck, Lane, Store, StoreError};
//! async fn cached(store: &Store, seated: for<'x> fn(&arca::WriteTx<'x>) -> SeatCheck<'x>) {
//!     let mut kept = None;
//!     let write = store.write(Lane::Normal, move |tx| {
//!         kept = Some(seated(tx));
//!         tx.shared(kept.as_ref().unwrap());
//!         Ok::<_, StoreError>(())
//!     });
//!     let _ = write.await;
//! }
//! ```
//!
//! None is made without Sanctum's capability:
//!
//! ```
//! # use arca::{ReadTx, SeatCheck, SecurityCap, StandingRev};
//! # use prima::{PersonId, SharedThreadId};
//! fn seat<'x>(cap: &SecurityCap, tx: &ReadTx<'x>, at: SharedThreadId, who: PersonId, rev: StandingRev) {
//!     let _ = SeatCheck::mint(cap, tx, at, who, rev);
//! }
//! ```
//!
//! ```compile_fail,E0061
//! # use arca::{ReadTx, SeatCheck, SecurityCap, StandingRev};
//! # use prima::{PersonId, SharedThreadId};
//! fn seat<'x>(tx: &ReadTx<'x>, at: SharedThreadId, who: PersonId, rev: StandingRev) {
//!     let _ = SeatCheck::mint(tx, at, who, rev);
//! }
//! ```
//!
//! nor put together from another's parts:
//!
//! ```compile_fail,E0451
//! # use arca::SeatCheck;
//! # use prima::PersonId;
//! fn as_another<'x>(seat: SeatCheck<'x>, person: PersonId) -> SeatCheck<'x> {
//!     SeatCheck { person, ..seat }
//! }
//! ```
//!
//! ```compile_fail,E0451
//! # use arca::AthanorGrant;
//! # use prima::AthanorId;
//! fn of_another<'x>(grant: AthanorGrant<'x>, athanor: AthanorId) -> AthanorGrant<'x> {
//!     AthanorGrant { athanor, ..grant }
//! }
//! ```
//!
//! and that is nobody else's to make:
//!
//! ```compile_fail,E0451
//! fn forge(of: arca::SecurityCap) -> arca::SecurityCap {
//!     arca::SecurityCap { ..of }
//! }
//! ```

use std::marker::PhantomData;

use prima::{AthanorId, PersonId, Revision, ScopeId, SharedThreadId};

use crate::domain::{Domain, End};
use crate::error::StoreError;
use crate::store::OpeningId;
use crate::tx::sealed::Opened as _;
use crate::tx::{Tx, Value, WriteTx};

/// Ties a value to one transaction. The lifetime is invariant, so no other
/// transaction's will do.
pub(crate) type Brand<'x> = PhantomData<fn(&'x ()) -> &'x ()>;

/// Permission to mint witnesses and to open the security tables. A home's
/// opening holds the only one, and hands it to Sanctum. It is good in that
/// opening's transactions, and using it in another's is a defect that ends
/// the task.
pub struct SecurityCap {
    opening: OpeningId,
}

impl SecurityCap {
    /// The one `opening` makes.
    pub(crate) fn of(opening: OpeningId) -> Self {
        Self { opening }
    }

    /// Holds a transaction of `opening` to be one this is good in.
    pub(crate) fn holds(&self, opening: OpeningId) {
        assert!(
            self.opening == opening,
            "a security capability was used in another opening's transaction"
        );
    }
}

/// The revisions of the rows a right stood on when it was read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StandingRev(pub Revision);

/// In this transaction, this athanor may be entered, as its own person or as
/// what acts for them.
#[must_use]
pub struct AthanorGrant<'x> {
    athanor: AthanorId,
    standing: StandingRev,
    _brand: Brand<'x>,
}

impl<'x> AthanorGrant<'x> {
    /// Says so. The caller read the standing in `tx` first.
    pub fn mint(
        cap: &SecurityCap,
        tx: &impl Tx<'x>,
        athanor: AthanorId,
        standing: StandingRev,
    ) -> Self {
        cap.holds(tx.opening());
        Self {
            athanor,
            standing,
            _brand: PhantomData,
        }
    }

    pub fn athanor(&self) -> AthanorId {
        self.athanor
    }

    pub fn standing(&self) -> StandingRev {
        self.standing
    }
}

/// In this transaction, this person sits in this open shared thread.
#[must_use]
pub struct SeatCheck<'x> {
    thread: SharedThreadId,
    person: PersonId,
    standing: StandingRev,
    _brand: Brand<'x>,
}

impl<'x> SeatCheck<'x> {
    /// Says so. The caller read the seat in `tx` first.
    pub fn mint(
        cap: &SecurityCap,
        tx: &impl Tx<'x>,
        thread: SharedThreadId,
        person: PersonId,
        standing: StandingRev,
    ) -> Self {
        cap.holds(tx.opening());
        Self {
            thread,
            person,
            standing,
            _brand: PhantomData,
        }
    }

    pub fn thread(&self) -> SharedThreadId {
        self.thread
    }

    pub fn person(&self) -> PersonId {
        self.person
    }

    pub fn standing(&self) -> StandingRev {
        self.standing
    }
}

/// In this transaction, this one thing that this person had begun in this
/// shared thread may be ended, whether or not they sit there by now. It was
/// found there, open and theirs, as this was given. It is no seat: nothing is
/// read by it, and nothing is done but that ending.
///
/// ```compile_fail,E0308
/// fn looks<'x, D: arca::Domain>(tx: &arca::WriteTx<'x>, theirs: &arca::EndingCap<'x, D>) {
///     let _ = tx.shared(theirs);
/// }
/// ```
#[must_use]
pub struct EndingCap<'x, D: Domain> {
    end: &'static End<D>,
    thread: SharedThreadId,
    person: PersonId,
    thing: String,
    _brand: Brand<'x>,
}

impl<'x, D: Domain> EndingCap<'x, D> {
    /// For `thing`, which `person` began in `thread`, once its time has come.
    /// None where `tx` finds none of theirs that is open and over by then. The
    /// caller read in `tx` that the thread is there and is not being erased.
    pub fn due(
        cap: &SecurityCap,
        tx: &WriteTx<'x>,
        end: &'static End<D>,
        (thread, person): (SharedThreadId, PersonId),
        thing: &str,
    ) -> Result<Option<Self>, StoreError> {
        cap.holds(tx.opening());
        let by = [("thing", Value::Text(thing)), ("now", integer(tx.now().0)?)];
        let is_due = tx.finds(end.due(), (thread, person), &by)?;
        Ok(is_due.then(|| Self::of(end, (thread, person), thing)))
    }

    /// For `thing`, which is `person`'s in `thread` too, whoever began it, and
    /// is there since before the thread was `before`. None where `tx` finds none
    /// that is open. The caller read in `tx` that they lost their seat there at
    /// that revision, and that the thread is there and is not being erased.
    pub fn begun(
        cap: &SecurityCap,
        tx: &WriteTx<'x>,
        end: &'static End<D>,
        (thread, person): (SharedThreadId, PersonId),
        (thing, before): (&str, Revision),
    ) -> Result<Option<Self>, StoreError> {
        cap.holds(tx.opening());
        let by = [
            ("thing", Value::Text(thing)),
            ("before", integer(before.0)?),
        ];
        let is_begun = tx.finds(end.begun(), (thread, person), &by)?;
        Ok(is_begun.then(|| Self::of(end, (thread, person), thing)))
    }

    fn of(end: &'static End<D>, (thread, person): (SharedThreadId, PersonId), thing: &str) -> Self {
        Self {
            end,
            thread,
            person,
            thing: thing.to_owned(),
            _brand: PhantomData,
        }
    }

    pub(crate) fn end(&self) -> &'static End<D> {
        self.end
    }

    pub(crate) fn thing(&self) -> &str {
        &self.thing
    }

    pub fn thread(&self) -> SharedThreadId {
        self.thread
    }

    pub fn person(&self) -> PersonId {
        self.person
    }
}

fn integer(number: u64) -> Result<Value<'static>, StoreError> {
    let number = i64::try_from(number).map_err(|_| StoreError::Internal)?;
    Ok(Value::Integer(number))
}

/// In this transaction, what is left of this scope may be deleted. It opens
/// nothing.
#[must_use]
pub struct PurgeCap<'x> {
    scope: ScopeId,
    _brand: Brand<'x>,
}

impl<'x> PurgeCap<'x> {
    /// Says so. The caller read in `tx` that the scope is being erased.
    pub fn mint(cap: &SecurityCap, tx: &WriteTx<'x>, scope: ScopeId) -> Self {
        cap.holds(tx.opening());
        Self {
            scope,
            _brand: PhantomData,
        }
    }

    pub fn scope(&self) -> ScopeId {
        self.scope
    }
}
