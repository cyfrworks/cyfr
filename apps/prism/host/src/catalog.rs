// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the host knows of the wire catalog: which operations and streams
//! there are, whose each is, and by which door it goes. The tables are
//! generated (`gen/catalog.rs`), and a name they do not list is nobody's to
//! call.

use prima::digest::Digest;
use prima::op::{Lane, Replay};

use crate::generated::catalog as generated;

/// One operation a client may ask a home for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Operation {
    pub name: &'static str,
    /// Only a host's own code calls it.
    pub kernel_only: bool,
    /// It goes over HTTP, and never over `/sync` (`door: http`).
    pub http: bool,
    pub replay: Replay,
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
    /// The one every shipped host has.
    pub const GENERATED: Self =
        Self::of(generated::DIGEST, generated::OPERATIONS, generated::STREAMS);

    pub(crate) const fn of(
        digest: &'static str,
        operations: &'static [Operation],
        streams: &'static [Stream],
    ) -> Self {
        Self {
            digest,
            operations,
            streams,
        }
    }

    /// Whether a home that says `said` is on this very catalog.
    pub fn agrees(&self, said: Option<Digest>) -> bool {
        said.is_some_and(|said| said.to_string() == self.digest)
    }

    pub fn operation(&self, name: &str) -> Option<&'static Operation> {
        self.operations.iter().find(|it| it.name == name)
    }

    pub fn stream(&self, name: &str) -> Option<&'static Stream> {
        self.streams.iter().find(|it| it.name == name)
    }
}
