// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Running things: a reagent's runs, their attempts, and what each host
//! call of one may do.
//!
//! `locus` is the one place a Locus wire is spoken.
#![forbid(unsafe_code)]
// The table of statements is read one statement to a level.
#![recursion_limit = "1024"]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("opus's `testkit` feature is for tests: a release build must not enable it");

#[cfg(test)]
mod asked;
mod builds;
mod canvas;
mod card;
mod core;
mod entry;
mod feeds;
mod files;
mod handlers;
mod host;
mod kept;
mod loci;
mod locus;
mod mcp;
#[path = "gen.rs"]
pub mod ops;
mod places;
pub mod ports;
mod programs;
mod purge;
mod rest;
mod revisions;
mod rows;
mod runs;
mod schedules;
mod standing;
mod tables;
#[cfg(feature = "testkit")]
pub mod testkit;
mod toolservers;
mod triggers;
mod usage;
mod watch;
mod webhooks;

use std::sync::Arc;

use arca::{Blobs, Quota};
use compendium::Compendium;
use prima::Refusal;
use prima::task::{BoxFuture, Token};
use sanctum::{OutwardHttp, Sanctum};

pub use core::egress::EgressPolicy;
pub use core::fire::utc;
pub use feeds::Feeds;
pub use files::{FileAt, Files, OFFER_CHANGED};
pub use host::{Aloud, Spoken};
pub use loci::Loci;
pub use locus::{LocusClient, LocusEndpoint};
pub use ports::{
    DialedLocus, LocusDial, LocusPlaces, LocusRole, NoLocus, NoPlace, Placed, RoleBytes, Room,
};
pub use programs::{
    Acted, Brain, BrainAccount, BrainAnswer, BrainAsks, BrainBegan, BrainBlock, BrainCall,
    BrainChoice, BrainCounts, BrainFailure, BrainField, BrainFormat, BrainLeft, BrainModel,
    BrainModels, BrainNo, BrainOption, BrainOver, BrainPost, BrainPosted, BrainProgram,
    BrainQuestion, BrainRefused, BrainReplied, BrainReply, BrainRun, BrainSaid, BrainSession,
    BrainStart, BrainStatus, BrainStop, BrainTakes, BrainTool, BrainToolKind, BrainUpdated,
    BrainUse, PROGRAM_PERMISSION_DENIED, PROGRAMS_CHANGED, ProgramUser, Programs, SESSION_ENDED,
    SESSION_ENDS,
};
pub use runs::{
    Answered, Origin, RUN_ENDED, RUN_ENDS, RUN_EVENTS, RUN_STARTED, RunEnd, RunEnded, RunEvent,
    RunState, RunView, Runs, Stopped, UncertainPost,
};
pub use schedules::{SCHEDULE_FIRED, ScheduleFired, Schedules};
pub use toolservers::ToolServers;
pub use usage::Usage;
pub use webhooks::{Received, WEBHOOK_RECEIVED, WebhookReceived, Webhooks};

/// Opus's tables, the records its commits owe and its own consumers, for
/// `Store::open`.
pub const DOMAIN: arca::DomainSpec = arca::DomainSpec::of::<tables::OpusTables>()
    .emitting(&[RUN_ENDS, SESSION_ENDS, SCHEDULE_FIRED, WEBHOOK_RECEIVED])
    .consuming(&[
        <runs::Settled as arca::Consumer>::SPEC,
        <standing::Changes as arca::Consumer>::SPEC,
        <standing::Endings as arca::Consumer>::SPEC,
        <entry::Removals as arca::Consumer>::SPEC,
        <feeds::Results as arca::Consumer>::SPEC,
        <files::LostSeats as arca::Consumer>::SPEC,
        <purge::Purge as arca::Consumer>::SPEC,
        <usage::Counted as arca::Consumer>::SPEC,
    ]);

/// Every part of Opus. Clones are the same one.
#[derive(Clone)]
pub struct Opus {
    sanctum: Arc<Sanctum>,
    compendium: Arc<Compendium>,
    /// The home's own Locus, which may be none.
    locus: Arc<LocusClient>,
    /// That and every other the home is given a place at: which of them has what
    /// an athanor runs.
    loci: Loci,
    /// Where a person's files are kept, at the cost of whoever has them.
    blobs: Blobs,
    engine: runs::Engine,
    /// Where a request may go, whoever sends it.
    egress: Arc<EgressPolicy>,
    /// What sends a request that carries no credential.
    outward: Arc<dyn OutwardHttp>,
    /// Where a host's name is looked up.
    names: Arc<dyn ports::Names>,
    /// What each runner that called the home presented of late.
    nonces: Arc<locus::host::Nonces>,
    /// The programs of its people that this opening runs.
    held: Arc<programs::Held>,
    /// Where the files are that a run reaches.
    tree: Arc<dyn host::storage::Tree>,
    /// What a manifest says of the operations its reagent calls.
    declares: Arc<dyn host::tools::Declares>,
    /// What those said that hold a credential, and nobody may read yet.
    unsaid: Arc<host::Unsaid>,
    /// How the tool servers outside are spoken to.
    links: Arc<toolservers::Links>,
    /// Who may still wait for how a run ended.
    readers: Arc<dyn ports::RunReaders>,
    /// Which runs somebody read of late.
    lately: Arc<kept::Lately>,
    /// The room each person has at the teller.
    places: Arc<places::Places>,
}

impl Opus {
    pub fn new(
        sanctum: Arc<Sanctum>,
        compendium: Arc<Compendium>,
        loci: impl Into<Loci>,
        egress: EgressPolicy,
        outward: Arc<dyn OutwardHttp>,
        quota: Arc<dyn Quota>,
        readers: Arc<dyn ports::RunReaders>,
    ) -> Self {
        let blobs = sanctum.store().blobs(quota);
        let loci = loci.into();
        let lately = Arc::new(kept::Lately::opened(sanctum.store().now().0));
        let tree = Arc::new(files::run::Kept {
            sanctum: sanctum.clone(),
            blobs: blobs.clone(),
        });
        Self {
            sanctum,
            compendium,
            locus: loci.own_client().clone(),
            loci,
            blobs,
            engine: runs::Engine::Locus,
            egress: Arc::new(egress),
            outward,
            names: Arc::new(ports::SystemNames),
            nonces: Arc::default(),
            held: Arc::default(),
            tree,
            declares: Arc::new(host::tools::Manifests),
            unsaid: Arc::default(),
            links: Arc::default(),
            readers,
            lately,
            places: Arc::default(),
        }
    }

    pub fn runs(&self) -> Runs<'_> {
        Runs { opus: self }
    }

    /// A person's own files, and what is offered of them.
    pub fn files(&self) -> Files<'_> {
        Files { opus: self }
    }

    pub fn schedules(&self) -> Schedules<'_> {
        Schedules { opus: self }
    }

    pub fn webhooks(&self) -> Webhooks<'_> {
        Webhooks { opus: self }
    }

    pub fn feeds(&self) -> Feeds<'_> {
        Feeds { opus: self }
    }

    pub fn programs(&self) -> Programs<'_> {
        Programs { opus: self }
    }

    pub fn tool_servers(&self) -> ToolServers<'_> {
        ToolServers { opus: self }
    }

    pub fn usage(&self) -> Usage<'_> {
        Usage { opus: self }
    }

    /// Settles what the last opening left undone. It runs before the Gate
    /// opens. An attempt is its opening's: one an earlier opening gave out
    /// and left open is ended here, its worker service is told so, and a
    /// call of it names another opening and is refused. A session of a
    /// program ends with it as well.
    pub fn settle(&self) -> BoxFuture<'_, Result<(), Refusal>> {
        Box::pin(async {
            self.orphans().await?;
            self.left_sessions().await
        })
    }

    /// Starts what Opus does by itself: keeping the home on its Locus, looking
    /// after its places on nodes, ending each attempt nobody holds any more, telling the worker service to end each run that was ended
    /// here, once that end has committed, telling the runs that wait at a card
    /// what its person answered, starting each schedule and each feed at its
    /// time for as long as its standing acts, looking after the runs
    /// that are over, ending the offers whose time
    /// came or whose people parted, asking the tool servers in use what they
    /// offer, speaking for its people's programs to the service that runs
    /// them, and reading what the home's Locus counted.
    pub fn start(self: &Arc<Self>) {
        let tasks = self.sanctum.tasks();
        if self.locus.endpoint().is_ok() {
            let (locus, for_good) = (self.locus.clone(), Token::default());
            let keeps = self.keeps_on_locus(locus, for_good, tasks.clone());
            tasks.run("opus.locus", keeps);
        }
        if self.loci.is_placing() {
            tasks.run("opus.places", self.looks_after_places());
            tasks.run("opus.nodes", self.keeps_on_nodes());
        }
        tasks.run("opus.upkeep", self.upkeep());
        tasks.run("opus.triggers", self.triggers());
        tasks.run("opus.files", self.sweeps());
        tasks.run("opus.tool_servers", self.tool_servers().rounds());
        tasks.run("opus.usage_reports", self.reads_usage());
        tasks.run("opus.programs", self.speaks_for_programs());
        self.sanctum.consumes(runs::Settled(self.as_ref().clone()));
        self.sanctum
            .consumes(standing::Changes(self.as_ref().clone()));
        self.sanctum
            .consumes(standing::Endings(self.as_ref().clone()));
        self.sanctum
            .consumes(entry::Removals(self.as_ref().clone()));
        self.sanctum.consumes(feeds::Results(self.as_ref().clone()));
        self.sanctum
            .consumes(files::LostSeats(self.sanctum.clone()));
        self.sanctum.consumes(purge::Purge(self.as_ref().clone()));
        self.sanctum.consumes(usage::Counted(self.sanctum.clone()));
    }
}
