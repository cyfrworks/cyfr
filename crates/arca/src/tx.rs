// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The transactions a domain works in, and the rows each one shows.

use std::cell::RefCell;
use std::marker::PhantomData;

use prima::{PersonId, ScopeId, Seq};

use crate::blob::{BlobRef, Charge, HolderId, StagedBlob};
use crate::domain::{Change, Domain, Query};
use crate::error::StoreError;
use crate::event::{Head, OutboxRecord};
use crate::store::{OpeningId, WallTime};
use crate::witness::{AthanorGrant, Brand, PurgeCap, SeatCheck, SecurityCap};

/// A value bound to a statement or read from a column.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Value<'a> {
    Null,
    Integer(i64),
    Text(&'a str),
    Blob(&'a [u8]),
}

/// The values a statement is run with, each by its name without the colon.
pub trait Params {
    fn each(&self, bind: &mut dyn FnMut(&'static str, Value<'_>));
}

impl Params for () {
    fn each(&self, _bind: &mut dyn FnMut(&'static str, Value<'_>)) {}
}

impl<const N: usize> Params for [(&'static str, Value<'_>); N] {
    fn each(&self, bind: &mut dyn FnMut(&'static str, Value<'_>)) {
        for (name, value) in self {
            bind(name, *value);
        }
    }
}

/// One row of a query's answer.
pub struct Row<'r> {
    columns: &'r [(&'r str, Value<'r>)],
}

impl<'r> Row<'r> {
    /// The column `name`, which the query must have.
    pub fn get(&self, name: &str) -> Result<Value<'r>, StoreError> {
        let column = self.columns.iter().find(|(column, _)| *column == name);
        column.map(|(_, value)| *value).ok_or(StoreError::Internal)
    }

    pub fn text(&self, name: &str) -> Result<&'r str, StoreError> {
        if let Value::Text(text) = self.get(name)? {
            Ok(text)
        } else {
            Err(StoreError::Internal)
        }
    }

    pub fn integer(&self, name: &str) -> Result<i64, StoreError> {
        if let Value::Integer(value) = self.get(name)? {
            Ok(value)
        } else {
            Err(StoreError::Internal)
        }
    }
}

/// What a query answers, read from each row.
pub trait Record: Sized {
    fn read(row: &Row<'_>) -> Result<Self, StoreError>;
}

/// How many rows a change changed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Changed(pub u64);

pub(crate) mod sealed {
    pub trait Sealed {}

    /// Which opening a transaction is of.
    pub trait Opened {
        fn opening(&self) -> crate::store::OpeningId;
    }
}
use sealed::{Opened, Sealed};

/// A transaction that reads: the writer's, or a snapshot.
pub trait Tx<'x>: Opened {
    /// When it began. It is read once.
    fn now(&self) -> WallTime;

    /// The security tables as this transaction sees them.
    fn read_security(&self, cap: &SecurityCap) -> SecurityRead<'_, 'x>;

    /// One person's rows as this transaction sees them, for whoever only
    /// reads them whichever transaction it is.
    fn read_athanor(&self, grant: &AthanorGrant<'x>) -> AthanorRead<'_, 'x>;
}

/// The writer's transaction. Its opening checked that this process holds
/// the home's lease, so a write that does not is not one.
///
/// It is made by the writer alone:
///
/// ```compile_fail
/// let tx = arca::WriteTx {};
/// ```
pub struct WriteTx<'x> {
    opening: OpeningId,
    now: WallTime,
    /// What to signal once it commits.
    raised: RefCell<Vec<Head>>,
    _brand: Brand<'x>,
}

/// One snapshot of the home, for reading.
pub struct ReadTx<'x> {
    opening: OpeningId,
    now: WallTime,
    _brand: Brand<'x>,
}

impl WriteTx<'_> {
    pub(crate) fn begin(opening: OpeningId, now: WallTime) -> Self {
        Self {
            opening,
            now,
            raised: RefCell::default(),
            _brand: PhantomData,
        }
    }

    pub(crate) fn into_raised(self) -> Vec<Head> {
        self.raised.into_inner()
    }
}

impl ReadTx<'_> {
    pub(crate) fn begin(opening: OpeningId, now: WallTime) -> Self {
        Self {
            opening,
            now,
            _brand: PhantomData,
        }
    }
}

impl<'x> WriteTx<'x> {
    /// One person's rows.
    pub fn athanor(&self, grant: &AthanorGrant<'x>) -> AthanorTx<'_, 'x> {
        AthanorTx {
            tx: self,
            scope: ScopeId::Athanor(grant.athanor()),
        }
    }

    /// One shared thread's rows, as the person who sits there.
    pub fn shared(&self, seat: &SeatCheck<'x>) -> SharedTx<'_, 'x> {
        SharedTx {
            tx: self,
            scope: ScopeId::Shared(seat.thread()),
            person: seat.person(),
        }
    }

    /// `D`'s own rows of the home: a cursor, a chat platform's offset. They
    /// are nobody's, so nothing is shown to reach them but `D`, which its
    /// own crate alone can name.
    pub fn home<D: Domain>(&self) -> HomeTx<'_, 'x, D> {
        HomeTx {
            tx: self,
            domain: PhantomData,
        }
    }

    pub fn security(&self, cap: &SecurityCap) -> SecurityTx<'_, 'x> {
        cap.holds(self.opening);
        SecurityTx { tx: self }
    }

    /// Deletes what a scope left, and does nothing else.
    pub fn purge(&self, cap: &PurgeCap<'x>) -> PurgeTx<'_, 'x> {
        PurgeTx {
            tx: self,
            scope: cap.scope(),
        }
    }

    pub fn now(&self) -> WallTime {
        self.now
    }

    fn raise(&self, head: Head) {
        self.raised.borrow_mut().push(head);
    }
}

impl<'x> ReadTx<'x> {
    pub fn athanor(&self, grant: &AthanorGrant<'x>) -> AthanorRead<'_, 'x> {
        let scope = ScopeId::Athanor(grant.athanor());
        AthanorRead {
            scope,
            _tx: PhantomData,
        }
    }

    pub fn shared(&self, seat: &SeatCheck<'x>) -> SharedRead<'_, 'x> {
        let scope = ScopeId::Shared(seat.thread());
        SharedRead {
            scope,
            person: seat.person(),
            _tx: PhantomData,
        }
    }

    /// `D`'s own rows of the home.
    pub fn home<D: Domain>(&self) -> HomeRead<'_, 'x, D> {
        HomeRead {
            _tx: PhantomData,
            domain: PhantomData,
        }
    }

    pub fn security(&self, cap: &SecurityCap) -> SecurityRead<'_, 'x> {
        cap.holds(self.opening);
        SecurityRead { _tx: PhantomData }
    }

    pub fn now(&self) -> WallTime {
        self.now
    }
}

impl Opened for WriteTx<'_> {
    fn opening(&self) -> OpeningId {
        self.opening
    }
}

impl Opened for ReadTx<'_> {
    fn opening(&self) -> OpeningId {
        self.opening
    }
}

impl<'x> Tx<'x> for WriteTx<'x> {
    fn now(&self) -> WallTime {
        self.now
    }

    fn read_security(&self, cap: &SecurityCap) -> SecurityRead<'_, 'x> {
        self.security(cap).read()
    }

    fn read_athanor(&self, grant: &AthanorGrant<'x>) -> AthanorRead<'_, 'x> {
        AthanorRead {
            scope: ScopeId::Athanor(grant.athanor()),
            _tx: PhantomData,
        }
    }
}

impl<'x> Tx<'x> for ReadTx<'x> {
    fn now(&self) -> WallTime {
        self.now
    }

    fn read_security(&self, cap: &SecurityCap) -> SecurityRead<'_, 'x> {
        self.security(cap)
    }

    fn read_athanor(&self, grant: &AthanorGrant<'x>) -> AthanorRead<'_, 'x> {
        self.athanor(grant)
    }
}

/// Reading one scope's rows: an athanor's or a shared thread's, alike. It
/// names the scope it reads and writes nothing.
pub trait ScopedRead: Sealed {
    fn scope(&self) -> ScopeId;

    /// The one row the query finds, or none.
    fn one<D: Domain, R: Record>(
        &self,
        query: &'static Query<D>,
        params: impl Params,
    ) -> Result<Option<R>, StoreError>;

    fn many<D: Domain, R: Record>(
        &self,
        query: &'static Query<D>,
        params: impl Params,
    ) -> Result<Vec<R>, StoreError>;
}

/// Writing one scope's rows.
pub trait ScopedTx: ScopedRead {
    fn run<D: Domain>(
        &self,
        change: &'static Change<D>,
        params: impl Params,
    ) -> Result<Changed, StoreError>;

    /// Owes a reaction to what this transaction does. It commits with it.
    fn emit(&self, record: OutboxRecord) -> Result<Seq, StoreError>;

    /// Tells whoever watches `head` to look again, once this commits.
    fn signal(&self, head: Head);

    fn publish_blob(
        &self,
        staged: StagedBlob,
        held_by: HolderId,
        charge: Charge,
    ) -> Result<BlobRef, StoreError>;

    fn release_blob(&self, held_by: HolderId) -> Result<(), StoreError>;
}

/// One athanor's rows, written.
pub struct AthanorTx<'t, 'x> {
    tx: &'t WriteTx<'x>,
    scope: ScopeId,
}

/// One athanor's rows, read.
pub struct AthanorRead<'t, 'x> {
    scope: ScopeId,
    _tx: PhantomData<(&'t (), Brand<'x>)>,
}

/// One shared thread's rows, written by someone who sits there. Every
/// statement finds that person as `:seat`, which no caller binds.
pub struct SharedTx<'t, 'x> {
    tx: &'t WriteTx<'x>,
    scope: ScopeId,
    person: PersonId,
}

/// One shared thread's rows, read by someone who sits there.
pub struct SharedRead<'t, 'x> {
    scope: ScopeId,
    person: PersonId,
    _tx: PhantomData<&'t ReadTx<'x>>,
}

/// One scope's rows, read, whichever kind it is.
pub enum EitherRead<'t, 'x> {
    Athanor(AthanorRead<'t, 'x>),
    Shared(SharedRead<'t, 'x>),
}

impl Sealed for EitherRead<'_, '_> {}

impl ScopedRead for EitherRead<'_, '_> {
    fn scope(&self) -> ScopeId {
        match self {
            Self::Athanor(rows) => rows.scope(),
            Self::Shared(rows) => rows.scope(),
        }
    }

    fn one<D: Domain, R: Record>(
        &self,
        query: &'static Query<D>,
        params: impl Params,
    ) -> Result<Option<R>, StoreError> {
        match self {
            Self::Athanor(rows) => rows.one(query, params),
            Self::Shared(rows) => rows.one(query, params),
        }
    }

    fn many<D: Domain, R: Record>(
        &self,
        query: &'static Query<D>,
        params: impl Params,
    ) -> Result<Vec<R>, StoreError> {
        match self {
            Self::Athanor(rows) => rows.many(query, params),
            Self::Shared(rows) => rows.many(query, params),
        }
    }
}

impl<'x> SharedTx<'_, 'x> {
    /// Whose seat it is.
    pub fn person(&self) -> PersonId {
        self.person
    }

    /// The security tables as this transaction sees them: who else sits
    /// here is Sanctum's to read.
    pub fn read_security(&self, cap: &SecurityCap) -> SecurityRead<'_, 'x> {
        self.tx.read_security(cap)
    }
}

impl SharedRead<'_, '_> {
    /// Whose seat it is.
    pub fn person(&self) -> PersonId {
        self.person
    }
}

macro_rules! scoped_read {
    ($($name:ident),+) => {$(
        impl Sealed for $name<'_, '_> {}

        impl ScopedRead for $name<'_, '_> {
            fn scope(&self) -> ScopeId {
                self.scope
            }

            fn one<D: Domain, R: Record>(
                &self,
                query: &'static Query<D>,
                params: impl Params,
            ) -> Result<Option<R>, StoreError> {
                todo!()
            }

            fn many<D: Domain, R: Record>(
                &self,
                query: &'static Query<D>,
                params: impl Params,
            ) -> Result<Vec<R>, StoreError> {
                todo!()
            }
        }
    )+};
}

macro_rules! scoped_tx {
    ($($name:ident),+) => {$(
        impl ScopedTx for $name<'_, '_> {
            fn run<D: Domain>(
                &self,
                change: &'static Change<D>,
                params: impl Params,
            ) -> Result<Changed, StoreError> {
                todo!()
            }

            fn emit(&self, record: OutboxRecord) -> Result<Seq, StoreError> {
                todo!()
            }

            fn signal(&self, head: Head) {
                self.tx.raise(head);
            }

            fn publish_blob(
                &self,
                staged: StagedBlob,
                held_by: HolderId,
                charge: Charge,
            ) -> Result<BlobRef, StoreError> {
                todo!()
            }

            fn release_blob(&self, held_by: HolderId) -> Result<(), StoreError> {
                todo!()
            }
        }
    )+};
}

scoped_read!(AthanorTx, AthanorRead, SharedTx, SharedRead);
scoped_tx!(AthanorTx, SharedTx);

/// Sanctum's tables, read. They have no scope of their own.
pub struct SecurityRead<'t, 'x> {
    _tx: PhantomData<(&'t (), Brand<'x>)>,
}

impl SecurityRead<'_, '_> {
    pub fn one<D: Domain, R: Record>(
        &self,
        query: &'static Query<D>,
        params: impl Params,
    ) -> Result<Option<R>, StoreError> {
        todo!()
    }

    pub fn many<D: Domain, R: Record>(
        &self,
        query: &'static Query<D>,
        params: impl Params,
    ) -> Result<Vec<R>, StoreError> {
        todo!()
    }
}

/// Sanctum's tables, written.
pub struct SecurityTx<'t, 'x> {
    tx: &'t WriteTx<'x>,
}

impl<'t, 'x> SecurityTx<'t, 'x> {
    pub fn read(&self) -> SecurityRead<'t, 'x> {
        SecurityRead { _tx: PhantomData }
    }

    pub fn run<D: Domain>(
        &self,
        change: &'static Change<D>,
        params: impl Params,
    ) -> Result<Changed, StoreError> {
        todo!()
    }

    /// Owes a reaction in `scope`, or in the home itself.
    pub fn emit(&self, scope: Option<ScopeId>, record: OutboxRecord) -> Result<Seq, StoreError> {
        todo!()
    }

    pub fn signal(&self, head: Head) {
        self.tx.raise(head);
    }
}

/// `D`'s own rows of the home, written. Its statements name the tables it
/// declared `Home`, and no tenant's.
pub struct HomeTx<'t, 'x, D> {
    tx: &'t WriteTx<'x>,
    domain: PhantomData<fn() -> D>,
}

/// `D`'s own rows of the home, read.
pub struct HomeRead<'t, 'x, D> {
    _tx: PhantomData<&'t ReadTx<'x>>,
    domain: PhantomData<fn() -> D>,
}

macro_rules! home_read {
    ($($name:ident),+) => {$(
        impl<D: Domain> $name<'_, '_, D> {
            /// The one row the query finds, or none.
            pub fn one<R: Record>(
                &self,
                query: &'static Query<D>,
                params: impl Params,
            ) -> Result<Option<R>, StoreError> {
                todo!()
            }

            pub fn many<R: Record>(
                &self,
                query: &'static Query<D>,
                params: impl Params,
            ) -> Result<Vec<R>, StoreError> {
                todo!()
            }
        }
    )+};
}

home_read!(HomeTx, HomeRead);

impl<D: Domain> HomeTx<'_, '_, D> {
    pub fn run(
        &self,
        change: &'static Change<D>,
        params: impl Params,
    ) -> Result<Changed, StoreError> {
        todo!()
    }

    /// Tells whoever watches `head` to look again, once this commits.
    pub fn signal(&self, head: Head) {
        self.tx.raise(head);
    }
}

/// Deletes what an erased scope left. It reads nothing and writes nothing.
pub struct PurgeTx<'t, 'x> {
    tx: &'t WriteTx<'x>,
    scope: ScopeId,
}

/// Whether a scope has rows left.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Purged {
    More,
    Done,
}

impl PurgeTx<'_, '_> {
    /// Deletes up to `limit` rows of this scope from every tenant table `D`
    /// declared, and lets go of their blobs.
    pub fn rows<D: Domain>(&self, limit: u32) -> Result<Purged, StoreError> {
        let _ = (self.tx, self.scope);
        todo!()
    }
}
