// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The transactions a domain works in, and the rows each one shows.
//!
//! A domain runs its own statements, which carry its marker:
//!
//! ```
//! # use arca::{Change, Domain, HomeTx, StoreError};
//! fn own<D: Domain>(rows: &HomeTx<'_, '_, D>, of: &'static Change<D>) -> Result<(), StoreError> {
//!     rows.run(of, ()).map(drop)
//! }
//! ```
//!
//! and never another's:
//!
//! ```compile_fail,E0308
//! # use arca::{Change, Domain, HomeTx, StoreError};
//! fn others<D: Domain, E: Domain>(
//!     rows: &HomeTx<'_, '_, D>,
//!     of: &'static Change<E>,
//! ) -> Result<(), StoreError> {
//!     rows.run(of, ()).map(drop)
//! }
//! ```
//!
//! What a witness opened lasts as long as the transaction:
//!
//! ```
//! # use arca::{AthanorGrant, AthanorTx, WriteTx};
//! fn open<'t, 'x>(tx: &'t WriteTx<'x>, grant: &AthanorGrant<'x>) -> AthanorTx<'t, 'x> {
//!     tx.athanor(grant)
//! }
//! ```
//!
//! and no longer:
//!
//! ```compile_fail
//! # use arca::{AthanorGrant, AthanorTx, WriteTx};
//! fn keep<'x>(tx: &WriteTx<'x>, grant: &AthanorGrant<'x>) -> AthanorTx<'static, 'x> {
//!     tx.athanor(grant)
//! }
//! ```
//!
//! A thread's rows are no different, neither to write:
//!
//! ```
//! # use arca::{SeatCheck, SharedTx, WriteTx};
//! fn open<'t, 'x>(tx: &'t WriteTx<'x>, seat: &SeatCheck<'x>) -> SharedTx<'t, 'x> {
//!     tx.shared(seat)
//! }
//! ```
//!
//! ```compile_fail
//! # use arca::{SeatCheck, SharedTx, WriteTx};
//! fn keep<'x>(tx: &WriteTx<'x>, seat: &SeatCheck<'x>) -> SharedTx<'static, 'x> {
//!     tx.shared(seat)
//! }
//! ```
//!
//! nor to read, and neither is what the transaction itself answers with:
//!
//! ```compile_fail
//! # use arca::{ReadTx, SeatCheck, SharedRead};
//! fn keep<'x>(tx: &ReadTx<'x>, seat: &SeatCheck<'x>) -> SharedRead<'static, 'x> {
//!     tx.shared(seat)
//! }
//! ```
//!
//! ```
//! # use arca::{AthanorGrant, ScopedRead, WriteTx};
//! fn in_one<T>(_transaction: impl for<'x> FnOnce(&WriteTx<'x>) -> T) {}
//! fn ends(enter: for<'x> fn(&WriteTx<'x>) -> AthanorGrant<'x>) {
//!     in_one(move |tx| tx.athanor(&enter(tx)).scope());
//! }
//! ```
//!
//! ```compile_fail
//! # use arca::{AthanorGrant, ScopedRead, WriteTx};
//! fn in_one<T>(_transaction: impl for<'x> FnOnce(&WriteTx<'x>) -> T) {}
//! fn leaks(enter: for<'x> fn(&WriteTx<'x>) -> AthanorGrant<'x>) {
//!     in_one(move |tx| tx.athanor(&enter(tx)));
//! }
//! ```
//!
//! A snapshot writes nothing:
//!
//! ```
//! # use arca::{AthanorTx, Change, Domain, ScopedTx, StoreError};
//! fn change<D: Domain>(rows: &AthanorTx<'_, '_>, of: &'static Change<D>) -> Result<(), StoreError> {
//!     rows.run(of, ()).map(drop)
//! }
//! ```
//!
//! ```compile_fail,E0599
//! # use arca::{AthanorRead, Change, Domain, ScopedTx, StoreError};
//! fn change<D: Domain>(rows: &AthanorRead<'_, '_>, of: &'static Change<D>) -> Result<(), StoreError> {
//!     rows.run(of, ()).map(drop)
//! }
//! ```
//!
//! and what deletes an erased scope neither reads it nor writes:
//!
//! ```
//! # use arca::{Domain, PurgeTx, Purged, StoreError};
//! fn erase<D: Domain>(gone: &PurgeTx<'_, '_>) -> Result<Purged, StoreError> {
//!     gone.rows::<D>(100)
//! }
//! ```
//!
//! ```compile_fail,E0599
//! # use arca::{Domain, PurgeTx, Query, Record, ScopedRead, StoreError};
//! fn look<D: Domain, R: Record>(
//!     gone: &PurgeTx<'_, '_>,
//!     of: &'static Query<D>,
//! ) -> Result<Vec<R>, StoreError> {
//!     gone.many(of, ())
//! }
//! ```
//!
//! ```compile_fail,E0599
//! # use arca::{Change, Domain, PurgeTx, ScopedTx, StoreError};
//! fn change<D: Domain>(gone: &PurgeTx<'_, '_>, of: &'static Change<D>) -> Result<(), StoreError> {
//!     gone.run(of, ()).map(drop)
//! }
//! ```
//!
//! The security tables are opened by Sanctum's capability alone:
//!
//! ```
//! # use arca::{SecurityCap, WriteTx};
//! fn open(tx: &WriteTx<'_>, cap: &SecurityCap) {
//!     tx.security(cap);
//! }
//! ```
//!
//! ```compile_fail,E0061
//! # use arca::WriteTx;
//! fn open(tx: &WriteTx<'_>) {
//!     tx.security();
//! }
//! ```

use std::cell::{Cell, RefCell};
use std::marker::PhantomData;
use std::str::FromStr;

use prima::{AthanorId, Mark, PersonId, RestoreId, ScopeId, Seq, SharedThreadId};
use serde::de::DeserializeOwned;

use crate::blob::{BlobRef, Charge, HolderId, StagedBlob};
use crate::db::defect;
use crate::domain::{Change, Domain, End, Query};
use crate::engine::{Engine, Place};
use crate::error::StoreError;
use crate::event::{Head, OutboxRecord};
use crate::holding::Row as Claimed;
use crate::storage::RowQuota;
use crate::store::{Lane, OpeningId, WallTime};
use crate::witness::{AthanorGrant, Brand, EndingCap, PurgeCap, SeatCheck, SecurityCap};

/// A value bound to a statement or read from a column.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Value<'a> {
    Null,
    Integer(i64),
    Text(&'a str),
    Blob(&'a [u8]),
}

/// The values a statement is run with, each by its name without the colon.
/// A statement is given every one it takes and no other.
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
#[cfg_attr(feature = "testkit", derive(Debug))]
pub struct Row<'r> {
    columns: &'r [(&'r str, Value<'r>)],
}

impl<'r> Row<'r> {
    pub(crate) fn of(columns: &'r [(&'r str, Value<'r>)]) -> Self {
        Self { columns }
    }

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

    /// A number that is never less than none.
    pub fn number(&self, name: &'static str) -> Result<u64, StoreError> {
        u64::try_from(self.integer(name)?).map_err(|_| StoreError::Corrupt { statement: name })
    }

    pub fn flag(&self, name: &str) -> Result<bool, StoreError> {
        Ok(self.integer(name)? == 1)
    }

    /// A text that reads as a `T`.
    pub fn parsed<T: FromStr>(&self, name: &'static str) -> Result<T, StoreError> {
        let read = self.text(name)?.parse();
        read.map_err(|_| StoreError::Corrupt { statement: name })
    }

    /// A text that is the JSON of a `T`.
    pub fn json<T: DeserializeOwned>(&self, name: &'static str) -> Result<T, StoreError> {
        let read = serde_json::from_str(self.text(name)?);
        read.map_err(|_| StoreError::Corrupt { statement: name })
    }

    /// What `read` makes of the column `name`, unless it holds nothing.
    pub fn unless_null<T>(
        &self,
        name: &str,
        read: impl FnOnce() -> Result<T, StoreError>,
    ) -> Result<Option<T>, StoreError> {
        match self.get(name)? {
            Value::Null => Ok(None),
            Value::Integer(_) | Value::Text(_) | Value::Blob(_) => read().map(Some),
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

        /// The same as it reads.
        fn reads(&self) -> super::ReadTx<'_>;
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

    /// The writer's, for one that is.
    fn writes(&self) -> Option<&WriteTx<'x>>;
}

/// What is told in memory of what was committed.
pub(crate) type Tell = Box<dyn FnOnce() + Send>;

/// What is done last of all in a transaction, and commits with it.
type Last = Box<dyn for<'y> FnOnce(&WriteTx<'y>) -> Result<(), StoreError>>;

/// The writer's transaction. Its opening checked that this process holds
/// the home's lease, so a write that does not is not one.
///
/// It is made by the writer alone:
///
/// ```compile_fail
/// let tx = arca::WriteTx {};
/// ```
pub struct WriteTx<'x> {
    engine: &'x Engine,
    lane: Lane,
    now: WallTime,
    /// What to tell and to signal once it commits.
    told: RefCell<Vec<Tell>>,
    raised: RefCell<Vec<Head>>,
    /// What is done last of all in it, by the name it was asked for under.
    lasts: RefCell<Vec<(&'static str, Last)>>,
    /// What it published and what it let go of. It commits if the rows say
    /// the same of each.
    claimed: RefCell<Vec<Claimed>>,
    /// Whether it was counted among those that take authority away.
    reduced: Cell<bool>,
    _brand: Brand<'x>,
}

/// One snapshot of the home, for reading.
pub struct ReadTx<'x> {
    engine: &'x Engine,
    now: WallTime,
    _brand: Brand<'x>,
}

impl<'x> WriteTx<'x> {
    /// The transaction `engine` has open, once it found the home its own.
    pub(crate) fn begin(engine: &'x Engine, lane: Lane) -> Self {
        Self {
            engine,
            lane,
            now: engine.machine.wall(),
            told: RefCell::default(),
            raised: RefCell::default(),
            lasts: RefCell::default(),
            claimed: RefCell::default(),
            reduced: Cell::default(),
            _brand: PhantomData,
        }
    }

    pub(crate) fn engine(&self) -> &'x Engine {
        self.engine
    }

    pub(crate) fn claimed(&self) -> Vec<Claimed> {
        self.claimed.borrow().clone()
    }

    /// A read-only view of the writer's transaction.
    pub(crate) fn read_only(&self) -> ReadTx<'x> {
        ReadTx {
            engine: self.engine,
            now: self.now,
            _brand: PhantomData,
        }
    }

    /// What is owed once it has committed.
    pub(crate) fn owed(self) -> (Vec<Tell>, Vec<Head>) {
        (self.told.into_inner(), self.raised.into_inner())
    }
}

impl<'x> ReadTx<'x> {
    pub(crate) fn engine(&self) -> &'x Engine {
        self.engine
    }

    pub(crate) fn begin(engine: &'x Engine) -> Self {
        Self {
            engine,
            now: engine.machine.wall(),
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

    /// Ends the one thing `cap` is for, as its domain declares that it ends
    /// with nobody there, and lets go of what its rows held.
    pub fn end<D: Domain>(&self, cap: EndingCap<'x, D>) -> Result<(), StoreError> {
        let whose = Place::Shared(ScopeId::Shared(cap.thread()), cap.person());
        let end = cap.end();
        self.ends_one(end, whose, cap.thing(), end.over()).map(drop)
    }

    /// Ends `thing` of `whose` so that it is `state`, if `end` finds it open, and
    /// lets go of what its rows held.
    fn ends_one<D: Domain>(
        &self,
        end: &End<D>,
        whose: Place,
        thing: &str,
        state: &str,
    ) -> Result<Changed, StoreError> {
        let at = (self.engine, whose);
        let thing = ("thing", Value::Text(thing));
        let held: Vec<Held> = many(at, end.holds(), &[thing])?;
        let ended = run(at, end.ends(), &[thing, ("state", Value::Text(state))])?;
        if ended.0 > 0 {
            for Held(holder) in &held {
                self.let_go(whose.scope().ok_or(StoreError::Internal)?, holder)?;
            }
        }
        Ok(ended)
    }

    /// Whether `query` finds anything in `thread`, asked as `person`.
    pub(crate) fn finds<D: Domain>(
        &self,
        query: &Query<D>,
        (thread, person): (SharedThreadId, PersonId),
        params: &dyn Params,
    ) -> Result<bool, StoreError> {
        let at = Place::Shared(ScopeId::Shared(thread), person);
        let found: Vec<Found> = many((self.engine, at), query, params)?;
        Ok(!found.is_empty())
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
        cap.holds(self.engine.opening);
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

    /// The fence of the lease the home is held by, as this transaction read
    /// it. It says which writing of the lease a row was written under, and is
    /// no right: this transaction is one because that lease still held.
    pub fn fence(&self) -> u64 {
        self.engine.fence.get()
    }

    /// Has the writer run `tell` once this has committed: before it begins
    /// another, before the heads this raised rise and before its caller is
    /// answered, even if nobody waits for that any more. One that comes to
    /// nothing, by its own word, for its time or as it commits, runs none.
    ///
    /// It says in memory what the rows now say, to whoever holds something
    /// that stood on them. Nothing can undo the change any more, so one that
    /// panics changes nothing of it. The home's one writer waits while it
    /// runs, so it waits for nothing itself.
    pub fn after_commit(&self, tell: impl FnOnce() + Send + 'static) {
        self.told.borrow_mut().push(Box::new(tell));
    }

    /// Does `work` as a part of this that stands or falls by itself: where it
    /// fails, what it wrote, owed, claimed and asked for is undone, and all that was
    /// done before stays to be committed. One may be done inside another. What
    /// it holds in memory is its own to let go of.
    ///
    /// Nothing is saved of a transaction that has ended meanwhile, as for its
    /// time: this says why it did, whatever `work` said, and it does not commit,
    /// whatever its caller makes of that. A refusal for the room there is ends
    /// the part alone, whose rows were all that was too much.
    ///
    /// Nothing that lets anybody in, a grant or a seat, is taken out of a part
    /// that failed: what it stood on may be undone.
    pub fn apart<T, E: From<StoreError>>(
        &self,
        work: impl FnOnce() -> Result<T, E>,
    ) -> Result<T, E> {
        let had = [
            self.told.borrow().len(),
            self.raised.borrow().len(),
            self.lasts.borrow().len(),
            self.claimed.borrow().len(),
        ];
        let reduced = self.reduced.get();
        let part = self.engine.part()?;
        let done = work();
        // One that made nothing of a refusal for its room is refused all the same.
        let done = done.and_then(|done| self.engine.keeps().map(|()| done).map_err(E::from));
        if done.is_ok() {
            return done;
        }
        // Where the transaction has ended, that is what there is to say.
        self.engine.undoes(&part)?;
        let [told, raised, lasts, claimed] = had;
        self.told.borrow_mut().truncate(told);
        self.raised.borrow_mut().truncate(raised);
        self.lasts.borrow_mut().truncate(lasts);
        self.claimed.borrow_mut().truncate(claimed);
        self.reduced.set(reduced);
        done
    }

    /// Whether it changed any row so far that is not undone (`apart`).
    pub fn has_changed(&self) -> bool {
        self.engine.has_changed()
    }

    /// Has `last` run once everything else of this is done, and before it
    /// commits: what that writes commits with the rest or not at all, and
    /// where it fails nothing does. It runs once under one `name`, however
    /// often it is asked for, and not for a transaction that comes to nothing
    /// by its own word. True where it was not asked for before.
    pub fn before_commit(
        &self,
        name: &'static str,
        last: impl for<'y> FnOnce(&WriteTx<'y>) -> Result<(), StoreError> + 'static,
    ) -> bool {
        let mut lasts = self.lasts.borrow_mut();
        let is_first = lasts.iter().all(|(other, _)| *other != name);
        if is_first {
            lasts.push((name, Box::new(last)));
        }
        is_first
    }

    /// Does what is to be done last of all.
    pub(crate) fn ends(&self) -> Result<(), StoreError> {
        let lasts = self.lasts.take();
        lasts.into_iter().try_for_each(|(_, last)| last(self))
    }

    pub(crate) fn raise(&self, head: Head) {
        self.raised.borrow_mut().push(head);
    }

    /// Writes the record, and raises the head of its kind with it.
    fn emit(&self, scope: Option<ScopeId>, record: &OutboxRecord) -> Result<Seq, StoreError> {
        let seq = self.engine.emit(scope, record, self.now)?;
        self.raise(Head::of(record.kind));
        Ok(seq)
    }

    fn publish(
        &self,
        scope: ScopeId,
        staged: &StagedBlob,
        holder: &HolderId,
        charge: &Charge,
    ) -> Result<BlobRef, StoreError> {
        if charge.payer() != staged.payer || charge.opening() != self.engine.opening {
            let why = "it was staged for another payer, or the charge is another opening's";
            return Err(crate::db::defect("blobs", why));
        }
        let blob = self.engine.publish(scope, staged, holder, self.now)?;
        let claim = (scope.to_string(), blob.digest.to_string(), holder.0.clone());
        self.claimed.borrow_mut().push(claim);
        Ok(blob)
    }

    fn let_go(&self, scope: ScopeId, holder: &HolderId) -> Result<(), StoreError> {
        let claims = self.engine.let_go(scope, holder)?;
        self.claimed.borrow_mut().extend(claims);
        Ok(())
    }
}

impl<'x> ReadTx<'x> {
    pub fn athanor(&self, grant: &AthanorGrant<'x>) -> AthanorRead<'_, 'x> {
        AthanorRead::of(self.engine, self.now, grant)
    }

    pub fn shared(&self, seat: &SeatCheck<'x>) -> SharedRead<'_, 'x> {
        SharedRead {
            engine: self.engine,
            now: self.now,
            scope: ScopeId::Shared(seat.thread()),
            person: seat.person(),
            _brand: PhantomData,
        }
    }

    /// `D`'s own rows of the home.
    pub fn home<D: Domain>(&self) -> HomeRead<'_, 'x, D> {
        HomeRead {
            engine: self.engine,
            domain: PhantomData,
            _brand: PhantomData,
        }
    }

    pub fn security(&self, cap: &SecurityCap) -> SecurityRead<'_, 'x> {
        cap.holds(self.engine.opening);
        SecurityRead::of(self.engine)
    }

    pub fn now(&self) -> WallTime {
        self.now
    }
}

impl Opened for WriteTx<'_> {
    fn opening(&self) -> OpeningId {
        self.engine.opening
    }

    fn reads(&self) -> ReadTx<'_> {
        ReadTx {
            engine: self.engine,
            now: self.now,
            _brand: PhantomData,
        }
    }
}

impl Opened for ReadTx<'_> {
    fn opening(&self) -> OpeningId {
        self.engine.opening
    }

    fn reads(&self) -> ReadTx<'_> {
        ReadTx {
            engine: self.engine,
            now: self.now,
            _brand: PhantomData,
        }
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
        AthanorRead::of(self.engine, self.now, grant)
    }

    fn writes(&self) -> Option<&WriteTx<'x>> {
        Some(self)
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

    fn writes(&self) -> Option<&WriteTx<'x>> {
        None
    }
}

/// Reading one scope's rows: an athanor's or a shared thread's, alike. It
/// names the scope it reads and writes nothing.
pub trait ScopedRead: Sealed {
    fn scope(&self) -> ScopeId;

    /// When the transaction began. It is read once.
    fn now(&self) -> WallTime;

    /// The one row the query finds, or none. Two are a defect: which of
    /// them it is asked for would be SQLite's to say.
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

    /// The place of the last record of the home by now, whoever's it is. What
    /// begins here and is written down with it is told from what began
    /// later, however late a consumer hears: a record that is owed and has a
    /// later place (`Delivered::seq`) is of something that happened since,
    /// and any other of something that had happened by then.
    fn last_record(&self) -> Result<Seq, StoreError>;

    /// Tells whoever watches `head` to look again, once this commits.
    fn signal(&self, head: Head);

    /// Has `held_by` hold what was staged, charged to whoever `charge` is.
    /// The same transaction writes a row of a table its domain declared in
    /// `blobs { … }`, with the digest and the holder: one that does not is
    /// undone. A holder that holds the same bytes already goes on holding
    /// them once.
    fn publish_blob(
        &self,
        staged: StagedBlob,
        held_by: HolderId,
        charge: Charge,
    ) -> Result<BlobRef, StoreError>;

    /// Lets go of all `held_by` holds in this scope, and of what it was
    /// charged. The bytes stay for as long as another holds the same. The
    /// same transaction deletes its row or gives it other bytes: one that
    /// does not is undone. One whose row goes without this is let go of by
    /// the collector.
    fn release_blob(&self, held_by: HolderId) -> Result<(), StoreError>;
}

/// One athanor's rows, written.
pub struct AthanorTx<'t, 'x> {
    tx: &'t WriteTx<'x>,
    scope: ScopeId,
}

/// One athanor's rows, read.
pub struct AthanorRead<'t, 'x> {
    engine: &'t Engine,
    now: WallTime,
    scope: ScopeId,
    _brand: Brand<'x>,
}

impl<'t, 'x> AthanorRead<'t, 'x> {
    fn of(engine: &'t Engine, now: WallTime, grant: &AthanorGrant<'x>) -> Self {
        Self {
            engine,
            now,
            scope: ScopeId::Athanor(grant.athanor()),
            _brand: PhantomData,
        }
    }

    fn began(&self) -> WallTime {
        self.now
    }

    fn place(&self) -> (&Engine, Place) {
        (self.engine, Place::Athanor(self.scope))
    }
}

impl AthanorTx<'_, '_> {
    /// The place of the last record the home was given, as
    /// `SecurityTx::last_record` has it: that of whatever is asked for in this
    /// transaction.
    pub fn last_record(&self) -> Result<Seq, StoreError> {
        self.tx.engine.last_record()
    }

    /// Writes a row whose table declares its charged byte column. The statement
    /// sets that column along with the data it accounts for.
    pub fn run_charged<D: Domain>(
        &self,
        change: &'static Change<D>,
        params: impl Params,
        quota: RowQuota<'_>,
    ) -> Result<Changed, StoreError> {
        let (engine, place) = self.place();
        let statement = change.statement();
        let ScopeId::Athanor(payer) = self.scope else {
            unreachable!("an athanor transaction always has an athanor scope");
        };
        if !engine.db.names.charges(statement.shape) {
            return Err(defect(statement.name, "the table declares no row bytes"));
        }
        let write = || engine.declared(D::PREFIX, statement, place, &params, &mut |_| Ok(()));
        match quota {
            RowQuota::Within(allowance) if allowance.covers(engine.opening, payer) => {
                let limit = allowance.limit(self.tx)?;
                engine.within_bytes(payer, limit, write)
            }
            RowQuota::Ending if self.tx.lane == Lane::Control => write(),
            _ => Err(defect(
                statement.name,
                "the storage allowance does not cover this write",
            )),
        }
    }

    fn began(&self) -> WallTime {
        self.tx.now
    }

    fn place(&self) -> (&Engine, Place) {
        (self.tx.engine, Place::Athanor(self.scope))
    }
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
    engine: &'t Engine,
    now: WallTime,
    scope: ScopeId,
    person: PersonId,
    _brand: Brand<'x>,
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

    fn now(&self) -> WallTime {
        match self {
            Self::Athanor(rows) => rows.now(),
            Self::Shared(rows) => rows.now(),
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

    /// The security tables in this transaction: who else sits here is
    /// Sanctum's to read, and what lets a write into it be said is Sanctum's
    /// to use up.
    pub fn security(&self, cap: &SecurityCap) -> SecurityTx<'_, 'x> {
        self.tx.security(cap)
    }

    /// Ends `thing`, if whoever has the seat is one of those whose it is and it
    /// is open, as `state`, which is another than that, and lets go of what its
    /// rows held. It says of how many rows that was.
    pub fn end<D: Domain>(
        &self,
        end: &'static End<D>,
        thing: &str,
        state: &str,
    ) -> Result<Changed, StoreError> {
        let whose = Place::Shared(self.scope, self.person);
        self.tx.ends_one(end, whose, thing, state)
    }

    fn began(&self) -> WallTime {
        self.tx.now
    }

    fn place(&self) -> (&Engine, Place) {
        (self.tx.engine, Place::Shared(self.scope, self.person))
    }
}

impl SharedRead<'_, '_> {
    /// Whose seat it is.
    pub fn person(&self) -> PersonId {
        self.person
    }

    fn began(&self) -> WallTime {
        self.now
    }

    fn place(&self) -> (&Engine, Place) {
        (self.engine, Place::Shared(self.scope, self.person))
    }
}

/// That there is a row, whatever it says.
struct Found;

impl Record for Found {
    fn read(_: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self)
    }
}

/// Who holds what a row refers to.
struct Held(HolderId);

impl Record for Held {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self(HolderId(row.text("holder")?.to_owned())))
    }
}

/// Every row `query` finds at `place`.
fn many<D: Domain, R: Record>(
    (engine, place): (&Engine, Place),
    query: &Query<D>,
    params: &dyn Params,
) -> Result<Vec<R>, StoreError> {
    let mut found = Vec::new();
    engine.declared(D::PREFIX, query.statement(), place, params, &mut |row| {
        found.push(R::read(row)?);
        Ok(())
    })?;
    Ok(found)
}

fn one<D: Domain, R: Record>(
    at: (&Engine, Place),
    query: &Query<D>,
    params: &dyn Params,
) -> Result<Option<R>, StoreError> {
    let mut found = many(at, query, params)?;
    if found.len() > 1 {
        let why = "it found more than one row";
        return Err(crate::db::defect(query.statement().name, why));
    }
    Ok(found.pop())
}

fn run<D: Domain>(
    (engine, place): (&Engine, Place),
    change: &Change<D>,
    params: &dyn Params,
) -> Result<Changed, StoreError> {
    if engine.db.names.charges(change.statement().shape) {
        return Err(defect(
            change.statement().name,
            "the statement needs a row quota",
        ));
    }
    engine.declared(
        D::PREFIX,
        change.statement(),
        place,
        params,
        &mut |_| Ok(()),
    )
}

macro_rules! scoped_read {
    ($($name:ident),+) => {$(
        impl Sealed for $name<'_, '_> {}

        impl ScopedRead for $name<'_, '_> {
            fn scope(&self) -> ScopeId {
                self.scope
            }

            fn now(&self) -> WallTime {
                self.began()
            }

            fn one<D: Domain, R: Record>(
                &self,
                query: &'static Query<D>,
                params: impl Params,
            ) -> Result<Option<R>, StoreError> {
                one(self.place(), query, &params)
            }

            fn many<D: Domain, R: Record>(
                &self,
                query: &'static Query<D>,
                params: impl Params,
            ) -> Result<Vec<R>, StoreError> {
                many(self.place(), query, &params)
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
                run(self.place(), change, &params)
            }

            fn emit(&self, record: OutboxRecord) -> Result<Seq, StoreError> {
                self.tx.emit(Some(self.scope), &record)
            }

            fn last_record(&self) -> Result<Seq, StoreError> {
                self.tx.engine.last_record()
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
                self.tx.publish(self.scope, &staged, &held_by, &charge)
            }

            fn release_blob(&self, held_by: HolderId) -> Result<(), StoreError> {
                self.tx.let_go(self.scope, &held_by)
            }
        }
    )+};
}

scoped_read!(AthanorTx, AthanorRead, SharedTx, SharedRead);
scoped_tx!(AthanorTx, SharedTx);

/// Sanctum's tables, read. They have no scope of their own.
pub struct SecurityRead<'t, 'x> {
    engine: &'t Engine,
    _brand: Brand<'x>,
}

impl<'t> SecurityRead<'t, '_> {
    fn of(engine: &'t Engine) -> Self {
        Self {
            engine,
            _brand: PhantomData,
        }
    }

    /// The one row the query finds, or none.
    pub fn one<D: Domain, R: Record>(
        &self,
        query: &'static Query<D>,
        params: impl Params,
    ) -> Result<Option<R>, StoreError> {
        one((self.engine, Place::Security), query, &params)
    }

    pub fn many<D: Domain, R: Record>(
        &self,
        query: &'static Query<D>,
        params: impl Params,
    ) -> Result<Vec<R>, StoreError> {
        many((self.engine, Place::Security), query, &params)
    }

    /// How many bytes `payer` is charged for: what they have stored, and
    /// what is held in staging for them. Sanctum says it to that person and to
    /// whoever administers the home, and nothing says what the bytes are.
    pub fn stored(&self, payer: AthanorId) -> Result<u64, StoreError> {
        self.engine.stored_bytes(payer, &self.engine.had())
    }
}

/// Sanctum's tables, written.
pub struct SecurityTx<'t, 'x> {
    tx: &'t WriteTx<'x>,
}

impl<'t, 'x> SecurityTx<'t, 'x> {
    pub fn read(&self) -> SecurityRead<'t, 'x> {
        SecurityRead::of(self.tx.engine)
    }

    /// When the transaction began. It is read once.
    pub fn now(&self) -> WallTime {
        self.tx.now
    }

    pub fn run<D: Domain>(
        &self,
        change: &'static Change<D>,
        params: impl Params,
    ) -> Result<Changed, StoreError> {
        run((self.tx.engine, Place::Security), change, &params)
    }

    /// Owes a reaction in `scope`, or in the home itself.
    pub fn emit(&self, scope: Option<ScopeId>, record: OutboxRecord) -> Result<Seq, StoreError> {
        self.tx.emit(scope, &record)
    }

    /// The place of the last record the home was given, by this transaction
    /// or an earlier one, whether or not it is kept still. Whatever is
    /// recorded after this has a later one, whatever the clock says.
    pub fn last_record(&self) -> Result<Seq, StoreError> {
        self.tx.engine.last_record()
    }

    pub fn signal(&self, head: Head) {
        self.tx.raise(head);
    }

    /// Says that what the restore `id` had to take away is taken away: the
    /// home does not declare it any more, and remembers it as its last. It
    /// is the last statement of the transaction that did that, so the next
    /// opening finds either all of it done or the restore still declared.
    ///
    /// It fails unless the home declares this very restore, and unless the
    /// transaction is counted among those that take authority away
    /// (`reduces`): what was put back is past every file there was before.
    pub fn restored(&self, id: RestoreId) -> Result<(), StoreError> {
        if !self.tx.reduced.get() {
            let why = "a restore takes authority away and was not counted";
            return Err(crate::db::defect("server_meta", why));
        }
        self.tx.engine.restored(id)
    }

    /// Counts this transaction among those that take authority away, and
    /// answers how far the home comes with it, for the record that whoever
    /// keeps that outside the file is owed. The number is past every one that
    /// was known as the home was opened. None the second time in one
    /// transaction, which is one reduction, and of a home that is had aside.
    pub fn reduces(&self) -> Result<Option<Mark>, StoreError> {
        if self.tx.reduced.replace(true) {
            return Ok(None);
        }
        self.tx.engine.reduces()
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
    engine: &'t Engine,
    domain: PhantomData<fn() -> D>,
    _brand: Brand<'x>,
}

impl<D> HomeTx<'_, '_, D> {
    fn engine(&self) -> &Engine {
        self.tx.engine
    }
}

impl<D> HomeRead<'_, '_, D> {
    fn engine(&self) -> &Engine {
        self.engine
    }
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
                one((self.engine(), Place::Home), query, &params)
            }

            pub fn many<R: Record>(
                &self,
                query: &'static Query<D>,
                params: impl Params,
            ) -> Result<Vec<R>, StoreError> {
                many((self.engine(), Place::Home), query, &params)
            }
        }
    )+};
}

home_read!(HomeTx, HomeRead);

impl<D: Domain> HomeTx<'_, '_, D> {
    /// When the transaction began. It is read once.
    pub fn now(&self) -> WallTime {
        self.tx.now
    }

    pub fn run(
        &self,
        change: &'static Change<D>,
        params: impl Params,
    ) -> Result<Changed, StoreError> {
        run((self.tx.engine, Place::Home), change, &params)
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
        self.tx.engine.purge(D::PREFIX, self.scope, limit)
    }
}
