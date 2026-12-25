// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The home's Locus, and the only code that speaks to it.

use prima::locus::worker::Root;

/// Where a home's Locus answers, and the secret it knows the home by.
pub struct LocusEndpoint {
    /// The worker service's base URL.
    pub worker: String,
    /// Its configured id, which its keys are derived over.
    pub service: String,
    /// The base URL its runners call this home back at.
    pub host_api: String,
    pub root: Root,
}

/// The one client of a home's Locus. A home may have none: it opens, and
/// refuses to run anything.
pub struct LocusClient {
    endpoint: Option<LocusEndpoint>,
}

impl LocusClient {
    pub fn new(endpoint: Option<LocusEndpoint>) -> Self {
        Self { endpoint }
    }
}
