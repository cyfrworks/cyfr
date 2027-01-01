// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Opus answers for the crates below it, and what it asks of the home it
//! is in.

use std::net::IpAddr;
use std::sync::Arc;

use arca::AthanorRead;
use prima::locus::identity::Identities;
use prima::locus::stream::Unwelcome;
use prima::task::BoxFuture;
use prima::{EntryId, Generation, OpName, Refusal, RunId, ScopeSet, Seq, StandingId, ThreadId};
use sanctum::cards::{Defined, Defining, Definition};
use sanctum::{BegunBy, Definitions, ToolFacts, ToolProxy};
use tokio::io::{AsyncRead, AsyncWrite};

pub use crate::builds::BuildClient;
use crate::locus::LocusEndpoint;
use crate::{EgressPolicy, Programs, toolservers, triggers, webhooks};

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

/// A connection to a home's Locus, whose other end proved to be it.
pub struct DialedLocus {
    pub from: Box<dyn AsyncRead + Send + Unpin>,
    pub to: Box<dyn AsyncWrite + Send + Unpin>,
    /// What both ends draw from this connection, and nobody else can.
    pub exporter: [u8; 32],
}

/// A role of a Locus that is asked over a connection of its own, one for each
/// question.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum LocusRole {
    Builds,
    /// The one that runs people's programs.
    Backends,
}

impl LocusRole {
    /// What its Locus certifies it as.
    pub const fn name(self) -> &'static str {
        match self {
            Self::Builds => "builds",
            Self::Backends => "backends",
        }
    }
}

/// The bytes of a connection, both ways.
pub trait Bytes: AsyncRead + AsyncWrite + Send + Unpin {}

impl<T: AsyncRead + AsyncWrite + Send + Unpin> Bytes for T {}

/// A connection to a role, whose other end proved to be it.
pub type RoleBytes = Box<dyn Bytes>;

/// Why a home is not on its Locus, or does not reach a role of one.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NoLocus {
    /// No connection to it could be made, and why.
    Unreached(String),
    /// Whoever answers there did not prove to be it, and why.
    Another(String),
    /// It does not take this home, or this opening of it.
    Refused(Unwelcome),
    /// It said nothing that reads.
    Silent,
}

/// What dials the home's Locus. Opus speaks TLS to nobody, and `cyfrd`
/// implements it.
pub trait LocusDial: Send + Sync {
    /// Makes one connection to its runtime, or says why there is none.
    fn dial(&self) -> BoxFuture<'_, Result<DialedLocus, NoLocus>>;
    /// Makes one connection to its role `role`, which listens at the host and
    /// port `at`, or says why there is none, in a time of its own.
    fn reaches<'a>(
        &'a self,
        role: LocusRole,
        at: &'a str,
    ) -> BoxFuture<'a, Result<RoleBytes, NoLocus>>;
    /// Whom it takes for the Locus, where whoever placed the home there said.
    /// None for the home's own, which says so itself.
    fn whom(&self) -> Option<&Identities> {
        None
    }
    /// What came of a dial, once the Locus answered the home on it or did not.
    fn comes_to(&self, told: Result<(), &NoLocus>);
    /// Whether `signature` is of `statement`, by the key that the Locus called
    /// `name` is known by to the home.
    fn vouches(&self, name: &str, statement: &str, signature: &[u8]) -> bool;
}

/// How much what a home asks a place for takes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Room {
    pub memory_bytes: u64,
    pub processors: u64,
}

/// A place on a node of the hosting group.
pub struct Placed {
    pub node: String,
    /// Where that node's Locus is, and what the home is known there by.
    pub endpoint: LocusEndpoint,
}

/// Why there is no place.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NoPlace {
    /// No node has room for it, or not the one it is to be on.
    Full,
    /// Nobody can say, or the one it is to be on is not to be had now.
    Unavailable,
}

/// Whoever hosts the home, and gives it places on nodes of the hosting group
/// that run virtual machines. `cyfrd` implements it.
pub trait LocusPlaces: Send + Sync {
    /// A place for what the home calls `handle`, which says nothing of whom or
    /// what that is: on `node` or nowhere, where one is named. By then the home
    /// is known to that node's Locus. Asked again it is the same.
    fn place<'a>(
        &'a self,
        handle: &'a str,
        room: Room,
        node: Option<&'a str>,
    ) -> BoxFuture<'a, Result<Placed, NoPlace>>;
    /// What had `memory_bytes` held for it on `node` is there no more, and
    /// `last` that nothing of the home is: then it is known there no more. True
    /// once that was heard.
    fn release<'a>(
        &'a self,
        handle: &'a str,
        node: &'a str,
        memory_bytes: u64,
        last: bool,
    ) -> BoxFuture<'a, bool>;
}

/// Which attempt of each run is open, and what else goes on for a person by
/// itself, as the rows it is asked in say: looking after their runs that
/// are over, a transfer of theirs, and asking a
/// tool server of theirs what it offers while that server is as it was.
pub struct Fences;

impl Fences {
    /// Whether `run` is one of `rows` and `attempt` is the one it has open
    /// at the time of the transaction `rows` are read in: not one that
    /// ended, was taken over, or never was, and not one nobody holds any
    /// more, whether or not anything has ended it yet. What looks after
    /// their runs is open in the transaction that does. What a person's
    /// transfers go on as is open while there is one of theirs to see to, and
    /// a session of a program until it ended or another holds it.
    pub fn holds(
        &self,
        rows: &AthanorRead<'_, '_>,
        run: RunId,
        attempt: Generation,
    ) -> Result<bool, Refusal> {
        Ok(crate::rows::holds(rows, run, attempt)?
            || crate::kept::holds(rows, run, attempt)?
            || crate::files::holds(rows, run, attempt)?
            || crate::programs::holds(rows, run, attempt)?
            || crate::toolservers::holds(rows, run, attempt)?)
    }

    /// The place among the home's records of what asked for `run`, a run or a
    /// session of a program, while `attempt` is the one it has open. None for
    /// whatever else goes on as an attempt: what the home does by itself with
    /// what is a person's already, such as putting files they accepted in their
    /// places.
    pub fn asked_by(
        &self,
        rows: &AthanorRead<'_, '_>,
        run: RunId,
        attempt: Generation,
    ) -> Result<Option<Seq>, Refusal> {
        if !crate::rows::holds(rows, run, attempt)? && !crate::programs::holds(rows, run, attempt)?
        {
            return Ok(None);
        }
        Ok(crate::rows::asked_by(rows, run)?)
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

/// What a thread is called where a note in it is asked about.
pub enum Called {
    /// The day it is of: nothing is said in it after that.
    Daily(String),
    /// What its person titled it.
    Titled(String),
}

/// Who waits for how a run ended, beside whoever hears of ends from the outbox:
/// what it returned is kept until they have it. Their threads have names, which
/// it says as well. `aqua` implements it.
pub trait RunReaders: Send + Sync {
    /// Whether anything of this athanor still waits for `run`.
    fn waits(&self, rows: &AthanorRead<'_, '_>, run: RunId) -> Result<bool, Refusal>;

    /// By when whoever waits in `thread` for what they started there has waited
    /// for as long as they do, as things stand: what they started is over with
    /// them. None where nobody there waits.
    fn waits_until(
        &self,
        _rows: &AthanorRead<'_, '_>,
        _thread: ThreadId,
    ) -> Result<Option<u64>, Refusal> {
        Ok(None)
    }

    /// What `thread`, one of this athanor's own, is called to its person, who
    /// is asked about a note in it. None where nobody has it.
    fn called(
        &self,
        rows: &AthanorRead<'_, '_>,
        thread: ThreadId,
    ) -> Result<Option<Called>, Refusal>;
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
        toolservers::declared(rows, server, tool)
    }
}

/// What a person defined here, as their rows have it, and where it may be.
pub struct DefinitionTable {
    pub egress: EgressPolicy,
    /// Whose threads a schedule or a webhook may write in, which have names.
    pub readers: Arc<dyn RunReaders>,
}

impl Definitions for DefinitionTable {
    fn shows(
        &self,
        rows: &AthanorRead<'_, '_>,
        operation: &OpName,
        args: &str,
        lost: &dyn Fn(&Definition) -> Result<Vec<EntryId>, Refusal>,
        fits: &dyn Fn(&Definition) -> Result<Vec<String>, Refusal>,
    ) -> Result<Defining, Refusal> {
        if let Some(shown) = webhooks::shows(&*self.readers, rows, operation, args)? {
            return Ok(shown);
        }
        if let Some(shown) = triggers::goes_on(&*self.readers, rows, operation, args)? {
            return Ok(shown);
        }
        let shown = toolservers::shows(&self.egress, rows, operation, args, lost, fits)?;
        let shown = match shown {
            None => Programs::shows(&self.egress, rows, operation, args, lost, fits)?,
            of_a_server => of_a_server,
        };
        Ok(shown.unwrap_or_default())
    }

    fn signed(
        &self,
        rows: &AthanorRead<'_, '_>,
        named: Defined<'_>,
    ) -> Result<Option<Definition>, Refusal> {
        Ok(match named {
            Defined::ToolServer(name) => {
                toolservers::signed(rows, name)?.map(Definition::ToolServer)
            }
            Defined::Program(server) => Programs::signed(rows, server)?.map(Definition::Program),
        })
    }

    fn called(
        &self,
        rows: &AthanorRead<'_, '_>,
        standing: StandingId,
    ) -> Result<Option<String>, Refusal> {
        Ok(triggers::called(rows, standing)?)
    }
}
