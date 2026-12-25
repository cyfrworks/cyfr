// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Build orders, and the port one is run through.

use std::fmt;

use prima::digest::Digest;
use prima::task::BoxFuture;

/// One build: sources in, one artifact out. The same order twice is the
/// same build.
#[derive(Clone, PartialEq, Eq)]
pub struct BuildOrder {
    /// Of the source tree.
    pub sources: Digest,
    pub toolchain: String,
    pub files: Vec<(String, Vec<u8>)>,
}

/// What a build made. It is checked like anything else a stranger sends.
#[derive(Clone, PartialEq, Eq)]
pub struct BuildOutput {
    pub artifact: Vec<u8>,
    /// As the builder reported it.
    pub digest: Digest,
    pub log: String,
}

#[derive(Clone, PartialEq, Eq)]
pub enum BuildRefusal {
    /// The sources do not build. The log says why.
    Failed { log: String },
    /// Nothing builds just now.
    Unavailable,
    /// There is no such toolchain.
    UnknownToolchain,
    /// It ran past its time or its size.
    PastLimit,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Toolchain {
    pub name: String,
    pub digest: Digest,
}

prima::lengths_only! {
    BuildOrder { files }
    BuildOutput { artifact, log }
}

/// Which refusal it is. A log can hold the sources.
impl fmt::Debug for BuildRefusal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Failed { log } => write!(f, "failed with a log of {} bytes", log.len()),
            Self::Unavailable => f.write_str("unavailable"),
            Self::UnknownToolchain => f.write_str("unknown toolchain"),
            Self::PastLimit => f.write_str("past its limit"),
        }
    }
}

/// Runs build orders on Locus. Opus implements it.
pub trait BuildRunner: Send + Sync {
    fn run(&self, order: BuildOrder) -> BoxFuture<'_, Result<BuildOutput, BuildRefusal>>;
    fn toolchains(&self) -> BoxFuture<'_, Result<Vec<Toolchain>, BuildRefusal>>;
}
