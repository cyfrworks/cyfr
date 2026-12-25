// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Everything a domain needs to keep its data, and none of the data.
//!
//! A domain declares its tables and its statements (`domain!`,
//! `statements!`) and reaches them through a transaction. A transaction is
//! opened by the one writer, which holds the home's lease, and a tenant's
//! rows are reached in it only against a witness that Sanctum minted in it.
#![forbid(unsafe_code)]
#![expect(
    unused_variables,
    reason = "a signature whose body is `todo!()` uses none of them"
)]
#![cfg_attr(
    not(feature = "testkit"),
    expect(
        dead_code,
        reason = "what `Store::open` makes, whose body is `todo!()`, only a test makes"
    )
)]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("arca's `testkit` feature is for tests: a release build must not enable it");

// The macros name this crate as its users do.
extern crate self as arca;

mod blob;
mod domain;
mod error;
mod event;
mod store;
#[cfg(feature = "testkit")]
pub mod testkit;
mod tx;
mod witness;

pub use blob::{BlobRef, Blobs, Charge, HolderId, Quota, StagedBlob};
pub use domain::{
    Change, Domain, DomainSpec, Migration, Query, SearchIndex, Shape, Statement, Statements, Table,
    TableScope,
};
pub use error::StoreError;
pub use event::{
    Consumer, ConsumerSpec, Delivered, Delivery, Head, MAX_FAILURES, OutboxRecord, Reaction,
    RecordKind, unheard,
};
pub use store::{
    FileStanding, Lane, LeaseKeeper, LeaseLost, OpenError, Opening, ReserveState, Store, WallTime,
};
pub use tx::{
    AthanorRead, AthanorTx, Changed, EitherRead, HomeRead, HomeTx, Params, PurgeTx, Purged, ReadTx,
    Record, Row, ScopedRead, ScopedTx, SecurityRead, SecurityTx, SharedRead, SharedTx, Tx, Value,
    WriteTx,
};
pub use witness::{Access, AthanorGrant, PurgeCap, SeatCheck, SecurityCap, StandingRev};
