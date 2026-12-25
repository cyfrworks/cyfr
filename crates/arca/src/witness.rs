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
//! # use arca::{Access, AthanorGrant, Lane, SecurityCap, StandingRev, Store, StoreError};
//! async fn keep(store: &Store, cap: SecurityCap, id: prima::AthanorId, rev: StandingRev) {
//!     let _ = store
//!         .write(Lane::Normal, move |tx| {
//!             Ok::<_, StoreError>(AthanorGrant::mint(&cap, tx, id, Access::Own, rev))
//!         })
//!         .await;
//! }
//! ```
//!
//! None is made without Sanctum's capability, which nobody else makes:
//!
//! ```compile_fail,E0451
//! fn forge(of: arca::SecurityCap) -> arca::SecurityCap {
//!     arca::SecurityCap { ..of }
//! }
//! ```

use std::marker::PhantomData;

use prima::{AthanorId, PersonId, Revision, ScopeId, SharedThreadId};

use crate::store::OpeningId;
use crate::tx::sealed::Opened as _;
use crate::tx::{Tx, WriteTx};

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

/// Under what right an athanor is entered.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Access {
    /// Its own person's, present or by one of their standings.
    Own,
    /// A share of its owner's.
    Share,
}

/// In this transaction, this athanor may be entered.
#[must_use]
pub struct AthanorGrant<'x> {
    athanor: AthanorId,
    access: Access,
    standing: StandingRev,
    _brand: Brand<'x>,
}

impl<'x> AthanorGrant<'x> {
    /// Says so. The caller read the standing in `tx` first.
    pub fn mint(
        cap: &SecurityCap,
        tx: &impl Tx<'x>,
        athanor: AthanorId,
        access: Access,
        standing: StandingRev,
    ) -> Self {
        cap.holds(tx.opening());
        Self {
            athanor,
            access,
            standing,
            _brand: PhantomData,
        }
    }

    pub fn athanor(&self) -> AthanorId {
        self.athanor
    }

    pub fn access(&self) -> Access {
        self.access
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
