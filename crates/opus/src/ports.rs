// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Opus answers for the crates below it, and what it asks of the one
//! above.

use std::net::{IpAddr, SocketAddr};

use arca::{AthanorGrant, AthanorRead, BlobRef, ReadTx};
use prima::locus::stream::Unwelcome;
use prima::task::BoxFuture;
use prima::teller::{RequestHead, SendLimits};
use prima::{Generation, Refusal, RunId, ScopeSet};
use sanctum::{Attached, BegunBy, ToolFacts, ToolProxy};
use tokio::io::{AsyncRead, AsyncWrite};

pub use crate::builds::BuildClient;

/// Where a host's name is looked up before a request is pinned to one of
/// its addresses.
pub(crate) trait Names: Send + Sync {
    /// Every address of `host`, or none when it has none.
    fn lookup<'a>(&'a self, host: &'a str) -> BoxFuture<'a, Vec<IpAddr>>;
}

/// The machine's own resolver.
pub(crate) struct SystemNames;

impl Names for SystemNames {
    fn lookup<'a>(&'a self, host: &'a str) -> BoxFuture<'a, Vec<IpAddr>> {
        Box::pin(async move {
            let found = tokio::net::lookup_host((host, 0)).await;
            found.map_or_else(|_| Vec::new(), |found| found.map(|at| at.ip()).collect())
        })
    }
}

/// One request that carries no credential, as Opus decided that it goes.
#[derive(Clone, PartialEq, Eq)]
pub struct Unattached {
    /// Its URL is an http or https one, whose host is the name the other end
    /// is to be known by.
    pub head: RequestHead,
    /// The one address it goes to, of those its host is at.
    pub address: SocketAddr,
    pub limits: SendLimits,
    pub body: Vec<u8>,
}

/// What is sent, and never what it says.
impl std::fmt::Debug for Unattached {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{:?} and a body of {} bytes", self.head, self.body.len())
    }
}

/// What sends a request out of the home that carries no credential: one that
/// does goes by the teller. Opus speaks TLS to nobody, and `cyfrd`
/// implements it.
pub trait OutwardHttp: Send + Sync {
    /// Sends `request` once, to its address and nowhere else, and answers
    /// what came back as it came: a redirect is an answer like any other. A
    /// refusal of class `uncertain` says that it may have left, and any other
    /// that it did not.
    fn send(&self, request: Unattached) -> BoxFuture<'_, Result<Attached, Refusal>>;
}

/// A connection to a home's Locus, whose other end proved to be it.
pub struct DialedLocus {
    pub from: Box<dyn AsyncRead + Send + Unpin>,
    pub to: Box<dyn AsyncWrite + Send + Unpin>,
    /// What both ends draw from this connection, and nobody else can.
    pub exporter: [u8; 32],
}

/// Why a home is not on its Locus.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NoLocus {
    /// No connection to it could be made, and why.
    Unreached(String),
    /// It does not take this home, or this opening of it.
    Refused(Unwelcome),
    /// It said nothing that reads.
    Silent,
}

/// What dials the home's Locus. Opus speaks TLS to nobody, and `cyfrd`
/// implements it.
pub trait LocusDial: Send + Sync {
    /// Makes one connection, or says why there is none.
    fn dial(&self) -> BoxFuture<'_, Result<DialedLocus, String>>;
    /// What came of a dial, once the Locus answered the home on it or did not.
    fn comes_to(&self, told: Result<(), &NoLocus>);
}

/// Files a program session sees and cannot change.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PackMount {
    /// Where the session finds it.
    pub path: String,
    pub blob: BlobRef,
}

/// The packs of a session's person. Aqua implements it.
pub trait PackSource: Send + Sync {
    /// Reads in the transaction Opus holds. The grant is that transaction's
    /// own: a person's id opens nothing.
    fn packs<'x>(
        &self,
        tx: &ReadTx<'x>,
        grant: &AthanorGrant<'x>,
    ) -> Result<Vec<PackMount>, Refusal>;
}

/// Which attempt of each run is open, and what else goes on for a person by
/// itself, as the rows it is asked in say: a transfer of theirs, and asking a
/// tool server of theirs what it offers while that server is as it was.
pub struct Fences;

impl Fences {
    /// Whether `run` is one of `rows` and `attempt` is the one it has open
    /// at the time of the transaction `rows` are read in: not one that
    /// ended, was taken over, or never was, and not one nobody holds any
    /// more, whether or not anything has ended it yet. What a person's
    /// transfers go on as is open while there is one of theirs to see to, and
    /// a session of a program until it ended or another holds it.
    pub fn holds(
        &self,
        rows: &AthanorRead<'_, '_>,
        run: RunId,
        attempt: Generation,
    ) -> Result<bool, Refusal> {
        Ok(crate::rows::holds(rows, run, attempt)?
            || crate::files::holds(rows, run, attempt)?
            || crate::programs::holds(rows, run, attempt)?
            || crate::toolservers::holds(rows, run, attempt)?)
    }

    /// Everything `run` was shown so far, while `attempt` is the one it has
    /// open. What goes on as an attempt and is no run, a transfer or a
    /// session of a program, keeps no such account and has none.
    pub fn read_scopes(
        &self,
        rows: &AthanorRead<'_, '_>,
        run: RunId,
        attempt: Generation,
    ) -> Result<Option<ScopeSet>, Refusal> {
        if !crate::rows::holds(rows, run, attempt)? {
            return Ok(None);
        }
        let run = crate::rows::run(rows, run)?;
        Ok(run.map(|run| run.read_scopes))
    }

    /// What began `run`, or whatever asked for it, while `attempt` is the one
    /// it has open. None for what goes on as an attempt and is no run.
    pub fn begun_by(
        &self,
        rows: &AthanorRead<'_, '_>,
        run: RunId,
        attempt: Generation,
    ) -> Result<Option<BegunBy>, Refusal> {
        if !crate::rows::holds(rows, run, attempt)? {
            return Ok(None);
        }
        let run = crate::rows::run(rows, run)?;
        Ok(run.map(|run| run.standing.into()))
    }
}

/// The tools outside servers offer, as each last declared them.
pub struct ToolTable;

impl ToolProxy for ToolTable {
    fn tool(
        &self,
        rows: &AthanorRead<'_, '_>,
        server: &str,
        tool: &str,
    ) -> Result<Option<ToolFacts>, Refusal> {
        crate::toolservers::declared(rows, server, tool)
    }
}
