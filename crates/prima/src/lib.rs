// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Shared types, grammars, codecs and pure rules: what two crates must read
//! alike, and nothing one crate reads alone.
//!
//! Prima does no I/O. A function that needs the time or randomness takes it
//! as an argument, every parser answers a value or a typed refusal for any
//! input, and every `match` on a closed enum names its variants.
#![forbid(unsafe_code)]
#![deny(clippy::wildcard_enum_match_arm)]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("prima's `testkit` feature is for tests: a release build must not enable it");

pub mod actor;
pub mod answer;
pub mod b64;
pub mod canvas;
pub mod chat;
pub mod confirm;
pub mod dest;
pub mod device;
pub mod digest;
pub mod entry;
pub mod file;
pub mod flow;
pub mod id;
pub mod identity;
pub mod ingress;
pub mod jcs;
pub mod json;
pub mod limits;
pub mod link;
pub mod locus;
pub mod mac;
pub mod mask;
pub mod model;
pub mod net;
pub mod op;
pub mod picture;
pub mod piece;
pub mod placement;
pub mod refusal;
pub mod seal;
pub mod secret;
pub mod task;
pub mod teller;
#[cfg(feature = "testkit")]
pub mod testkit;
#[cfg(feature = "websocket")]
pub mod websocket;
pub mod words;

pub use actor::Actor;
pub use entry::EntryRef;
pub use id::{
    Activation, AthanorId, CardId, EntryId, Generation, HomeId, InvalidId, Mark, MessageId,
    OfferId, PersonId, RestoreId, Revision, RunId, ScopeId, ScopeSet, Seq, SessionId, ShareId,
    SharedThreadId, StandingId, ThreadId, ThreadRef, TileId, TurnId,
};
pub use ingress::{AcceptedIngress, AdmissionEntry, Ingress, OriginRule, Peer};
pub use op::{Catalog, OpDecl, OpName, Operation, Plane, Stream, StreamDecl, StreamName};
pub use refusal::{Class, FAULT, GateRejection, GuestCase, Reason, Refusal, Stage};
pub use secret::Secret;
