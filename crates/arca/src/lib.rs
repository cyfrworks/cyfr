// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Everything a domain needs to keep its data, and none of the data.
//!
//! A domain declares its tables and its statements (`domain!`,
//! `statements!`) and reaches them through a transaction. A transaction is
//! opened by the one writer, which holds the home's lease, and a tenant's
//! rows are reached in it only against a witness that Sanctum minted in it.
#![forbid(unsafe_code)]
#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("arca's `testkit` feature is for tests: a release build must not enable it");

// The macros name this crate as its users do.
extern crate self as arca;

mod aside;
mod blob;
mod db;
mod disk;
mod domain;
mod engine;
mod error;
mod event;
mod guard;
mod holding;
mod lease;
mod log;
mod objects;
mod open;
mod parked;
mod plan;
mod points;
mod queue;
mod replica;
mod reserve;
mod schema;
mod sql;
mod storage;
mod store;
#[cfg(feature = "testkit")]
pub mod testkit;
mod tx;
mod wait;
mod witness;

pub use aside::{Holder, schema_fingerprint};
pub use blob::{BlobRef, Blobs, Charge, HolderId, PIECE_BYTES, Quota, StagedBlob};
pub use domain::{
    BlobColumn, Change, Domain, DomainSpec, End, Export, Migration, Query, RowBytes, SearchIndex,
    Shape, SourceColumn, Sourceless, Statement, Statements, Table, TableScope,
};
pub use engine::Watch;
pub use error::{StoreError, ran_over};
pub use event::{
    Consumer, ConsumerSpec, Delivered, Delivery, Head, MAX_FAILURES, OutboxRecord, RECORDS_KEPT,
    Reaction, RecordKind, Told, backoff, unheard,
};
pub use parked::{Became, LOG_KEPT, Parked, SeenTo, Unseen};
pub use replica::{CopyStatus, Replica, Upkeep};
pub use storage::{RowQuota, StorageAllowance, StorageCeiling};
pub use store::{
    FileStanding, LONGEST, Lane, LeaseKeeper, LeaseLost, OpenError, Opening, ReserveState, Store,
    Waits, WallTime,
};
pub use tx::{
    AthanorRead, AthanorTx, Changed, EitherRead, HomeRead, HomeTx, Params, PurgeTx, Purged, ReadTx,
    Record, Row, ScopedRead, ScopedTx, SecurityRead, SecurityTx, SharedRead, SharedTx, Tx, Value,
    WriteTx,
};
pub use witness::{AthanorGrant, EndingCap, PurgeCap, SeatCheck, SecurityCap, StandingRev};
