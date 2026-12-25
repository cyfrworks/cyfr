// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home is told of itself when it starts.

use std::path::{Path, PathBuf};

use opus::LocusEndpoint;
use prima::HomeId;

use crate::opening::Stop;

/// One home's description. It is read once, whole, and nothing overrides a
/// field of it.
pub(crate) struct Description {
    pub(crate) home_id: HomeId,
    /// The home's own folder, which no other user reads.
    pub(crate) folder: PathBuf,
    /// The teller's socket.
    pub(crate) teller: PathBuf,
    /// The account directory's base URL.
    pub(crate) directory: String,
    /// None for a home that runs nothing.
    pub(crate) locus: Option<LocusEndpoint>,
}

impl Description {
    /// The description at `path`. One that is unknown, contradictory or
    /// unsafe is refused by name.
    pub(crate) fn read(path: &Path) -> Result<Self, Stop> {
        todo!()
    }
}
