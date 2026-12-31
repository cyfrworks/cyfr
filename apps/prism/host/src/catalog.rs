// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the host knows of the wire catalog: which operations and streams
//! there are, whose each is, and by which door it goes. The tables are what
//! `contracts-gen` writes (`gen/catalog.rs`), and a name they do not list is
//! nobody's to call.

use prima::digest::Digest;
use prima::op::{Lane, Replay};

use crate::generated::catalog as generated;

/// One operation a client may ask a home for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Operation {
    pub name: &'static str,
    /// It changes nothing (`effect: read`).
    pub reads: bool,
    /// Only a host's own code calls it.
    pub kernel_only: bool,
    /// It goes over HTTP, and never over `/sync` (`door: http`).
    pub http: bool,
    pub replay: Replay,
    /// Its person signs for it (`fresh`): a call that names no card only asks
    /// for one, and what names it is done once.
    pub signed: bool,
}

/// One stream a client may read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Stream {
    pub name: &'static str,
    /// Only a host's own code reads it.
    pub kernel_only: bool,
    pub lane: Lane,
}

/// The catalog a host is built with.
#[derive(Debug, Clone, Copy)]
pub struct Catalog {
    digest: &'static str,
    operations: &'static [Operation],
    streams: &'static [Stream],
}

impl Catalog {
    /// The one there is.
    pub const GENERATED: Self = Self {
        digest: generated::CATALOG_DIGEST,
        operations: generated::OPERATIONS,
        streams: generated::STREAMS,
    };

    /// Whether a home that says `said` is on this very catalog.
    pub fn agrees(&self, said: Option<Digest>) -> bool {
        said.is_some_and(|said| said.to_string() == self.digest)
    }

    pub const fn operations(&self) -> &'static [Operation] {
        self.operations
    }

    pub const fn streams(&self) -> &'static [Stream] {
        self.streams
    }

    pub fn operation(&self, name: &str) -> Option<&'static Operation> {
        self.operations.iter().find(|it| it.name == name)
    }

    pub fn stream(&self, name: &str) -> Option<&'static Stream> {
        self.streams.iter().find(|it| it.name == name)
    }
}
