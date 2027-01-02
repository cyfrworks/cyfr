// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Build orders, and the port one is run through.
//!
//! ```text
//! queued -> running -> ended: a version, or why there is none
//! ```
//!
//! An order is a row before anything runs, and it runs outside every
//! transaction. Whoever ordered it need not be there when it ends: it is let
//! back into their athanor as an attempt they started, for as long as they
//! may be there and its row says it is open (`ports::Fences`). One the last
//! opening left running is run again, which comes to the same.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt;
use std::sync::Arc;
use std::time::Duration;

use arca::{
    AthanorTx, BlobRef, Charge, Head, HolderId, Lane, Record, Row, ScopedRead, ScopedTx,
    StagedBlob, StoreError, Tx, Value, WriteTx,
};
use prima::digest::Digest;
use prima::entry::EntryKind;
use prima::locus::worker::MAX_LIBRARIES;
use prima::task::{BoxFuture, Exit, Token};
use prima::{
    Actor, AthanorId, Class, EntryRef, Generation, PersonId, Reason, Refusal, Revision, RunId,
    ScopeId, ScopeSet, Seq, StandingId,
};
use sanctum::asking::{About, Leave};
use sanctum::cards::Fact;
use sanctum::{Admitted, Execution, Repeat, STANDING_CHANGED};
use tokio::time::sleep;

use crate::asking::{Acted, about, has_read};
use crate::bundle::{self, Bounds, Files, is_path};
use crate::component::WIT_BOUNDS;
use crate::events::{BUILD_ENDED, BuildEnded, owe, random};
use crate::manifest::{MANIFEST, Manifest};
use crate::ops::BuildCompile;
use crate::rows::{self, CORRUPT, Columns, Count, NOT_FOUND, number, source_scopes, text_or_null};
use crate::scroll;
use crate::sources::{self, TREE_BOUNDS, Tree};
use crate::tables::{
    ADD_BUILD, ADD_ORDER, ASKED_BY, BUILD, BUILD_CALLED, CompendiumTables, DROP_BUILD, DROP_ORDER,
    END_BUILD, ENDED_BUILDS, HOLDS_BUILD, LAPSE_ORDER, LAST_BUILD, OPEN_BUILDS, ORDER, ORDERS,
    RUN_BUILD, SET_ORDER,
};
use crate::version::{Content, Embedded, Maker, Provenance, Version, page_files, wit_files};
use crate::{Core, Put, entries, lock};

/// The most of a build's outputs (`contracts/vectors/locus_builds.json`).
const OUTPUT_BOUNDS: Bounds = Bounds {
    files: 500,
    file_bytes: 64 * 1024 * 1024,
    bytes: 64 * 1024 * 1024,
};
/// The most a kept log spans. The end of one says how the build ended.
const MAX_LOG_BYTES: usize = 1024 * 1024;
/// The builds of one athanor that may be open at once.
const MAX_OPEN: usize = 4;
/// How long after a build was left unended it is gone on with.
const AGAIN: Duration = Duration::from_secs(30);
/// The builds of one entry whose logs are kept once they ended.
const KEPT: usize = 5;

/// What builds a reagent and what builds a tincture's pages, by the names
/// the builds service knows them by.
const RUST: &str = "rust";
const JAVASCRIPT: &str = "javascript";
/// A scroll, or a tincture that nothing makes: its source is the files it
/// holds, and no builder is asked.
const STATIC: &str = "static";

/// A reagent build's component, its lockfile and its WIT's folder.
const COMPONENT: &str = "reagent.wasm";
const LOCKFILE: &str = "Cargo.lock";
const WIT: &str = "wit/";

const BUILT: &str = "built";
/// Why there is no version where whoever ordered it lost the right to it
/// before it ended.
const ABANDONED: &str = "abandoned";

const NO_MANIFEST: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("manifest_missing"),
    "The source has no cyfr-manifest.json.",
);
const NOT_ITS_SOURCE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("manifest_misnamed"),
    "The source's manifest names another entry.",
);
const VERSIONED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("source_versioned"),
    "A source has no version. Name the entry without one.",
);
const LIBRARY_INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("library_invalid"),
    "A library has to be a reagent you have, with its version, and each only once.",
);
const TOO_MANY: Refusal = Refusal::new(
    Class::RateLimited,
    Reason::new("builds_open"),
    "Several builds are still running. Wait for one to finish.",
);
const SOURCE_CHANGED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("source_changed"),
    "The source changed in the meantime. Build it again.",
);
pub(crate) const VERSION_STORED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("version_exists"),
    "You already have this version. Put a new version number in the source's manifest.",
);
const STILL_BUILDING: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("entry_building"),
    "A build of this is still running.",
);
const OUTPUT_INVALID: Refusal = Refusal::new(
    Class::Corrupt,
    Reason::new("output_invalid"),
    "The build gave an unexpected result. Build it again.",
);

/// A reagent to build into another.
#[derive(Clone, PartialEq, Eq)]
pub struct Library {
    /// At its version.
    pub entry: EntryRef,
    pub digest: Digest,
    pub component: Vec<u8>,
    /// Its WIT, by path.
    pub wit: Vec<(String, Vec<u8>)>,
}

/// One build: sources in, one version out. The same order twice is the same
/// build.
#[derive(Clone, PartialEq, Eq)]
pub struct BuildOrder {
    pub build: RunId,
    /// Whose it is, which decides nothing about what is built.
    pub athanor: AthanorId,
    /// Which is what the build is of: a component, or a tincture's pages.
    pub kind: EntryKind,
    pub toolchain: String,
    /// Of the source tree.
    pub sources: Digest,
    pub files: Vec<(String, Vec<u8>)>,
    pub libraries: Vec<Library>,
}

/// One file a build made, and what its builder said it hashes to.
#[derive(Clone, PartialEq, Eq)]
pub struct Output {
    pub path: String,
    pub digest: Digest,
    pub bytes: Vec<u8>,
}

/// What a build made. It is checked like anything else a stranger sends.
#[derive(Clone, PartialEq, Eq)]
pub struct BuildOutput {
    pub outputs: Vec<Output>,
    /// What its builder says it built in.
    pub libraries: Vec<Embedded>,
    /// Of what made it, where the builder says so.
    pub toolchain: Option<Digest>,
    pub log: String,
}

/// Why there is no output: each refusal of the builds service, by its own
/// name.
#[derive(Clone, PartialEq, Eq)]
pub enum BuildRefusal {
    /// The sources do not build. The log says why.
    Failed {
        log: String,
    },
    /// The service does not read the order.
    Malformed,
    Unauthorized,
    /// It has no room for one more just now.
    Capacity,
    Timeout,
    /// The build used more memory than it may.
    Memory,
    /// The service has none to give it.
    NoMemory,
    /// Nothing builds just now, or not with that toolchain.
    Unavailable,
    ProtocolMismatch,
}

impl BuildRefusal {
    pub const fn word(&self) -> &'static str {
        match self {
            Self::Failed { .. } => "failed",
            Self::Malformed => "malformed",
            Self::Unauthorized => "unauthorized",
            Self::Capacity => "capacity",
            Self::Timeout => "timeout",
            Self::Memory => "memory",
            Self::NoMemory => "no_memory",
            Self::Unavailable => "unavailable",
            Self::ProtocolMismatch => "protocol_mismatch",
        }
    }

    /// The refusal of that word, with an empty log where it has one.
    pub fn of(word: &str) -> Option<Self> {
        let all = [
            Self::Failed { log: String::new() },
            Self::Malformed,
            Self::Unauthorized,
            Self::Capacity,
            Self::Timeout,
            Self::Memory,
            Self::NoMemory,
            Self::Unavailable,
            Self::ProtocolMismatch,
        ];
        all.into_iter().find(|refusal| refusal.word() == word)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Toolchain {
    pub name: String,
    pub digest: Digest,
}

prima::lengths_only! {
    BuildOrder { files, libraries }
    BuildOutput { outputs, log }
    Library { component, wit }
    Output { path, bytes }
}

/// Which refusal it is. A log can hold the sources.
impl fmt::Debug for BuildRefusal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Failed { log } => write!(f, "failed with a log of {} bytes", log.len()),
            _ => f.write_str(self.word()),
        }
    }
}

/// Runs build orders on Locus. Opus implements it.
pub trait BuildRunner: Send + Sync {
    fn run(&self, order: BuildOrder) -> BoxFuture<'_, Result<BuildOutput, BuildRefusal>>;
    /// What it builds the entries of `athanor` with, as far as that is known
    /// without anything being done for it: nothing where the home has no builder,
    /// and a refusal where it has one that does not say. None where it is not
    /// settled yet which one builds for them.
    fn toolchains(
        &self,
        athanor: AthanorId,
    ) -> BoxFuture<'_, Result<Option<Vec<Toolchain>>, BuildRefusal>>;
}

/// What a source makes, and with what.
#[derive(Debug, Clone, PartialEq)]
pub struct Plan {
    pub(crate) manifest: Manifest,
    pub toolchain: &'static str,
}

impl Plan {
    /// At the version it makes.
    pub fn entry(&self) -> &EntryRef {
        &self.manifest.entry
    }
}

/// Reads what the source of `entry` makes.
fn plan(entry: &EntryRef, files: &Files) -> Result<Plan, Refusal> {
    TREE_BOUNDS.hold(files)?;
    let manifest = Manifest::named(entry.kind, files.get(MANIFEST).ok_or(NO_MANIFEST)?)?;
    if manifest.entry.unversioned() != *entry {
        return Err(NOT_ITS_SOURCE);
    }
    let toolchain = match (entry.kind, &manifest.page) {
        (EntryKind::Reagent, _) => RUST,
        (EntryKind::Tincture, Some(page)) if page.tool.is_some() => JAVASCRIPT,
        (EntryKind::Tincture, _) => STATIC,
        (EntryKind::Scroll, _) => {
            let mut files = files.clone();
            files.remove(MANIFEST);
            scroll::check(&files)?;
            STATIC
        }
    };
    Ok(Plan {
        manifest,
        toolchain,
    })
}

/// Where a build order stands.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BuildState {
    Queued,
    Running,
    /// Its version is stored.
    Built,
    /// There is none, by the name of why.
    Refused(String),
}

/// One build order, as its row has it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BuildView {
    pub build: RunId,
    /// At the version it makes.
    pub entry: EntryRef,
    pub state: BuildState,
}

#[derive(Clone)]
pub(crate) struct BuildRow {
    pub(crate) view: BuildView,
    pub(crate) log: Option<BlobRef>,
    source_revision: u64,
    sources: (Digest, u64),
    toolchain: String,
    libraries: Vec<Embedded>,
    ordered_by: Actor,
    /// What it builds was written from, the libraries among it, and all that a
    /// turn which ordered it had read. So was what comes of it, and its log.
    pub(crate) drew_on: ScopeSet,
}

/// What `Record` reads, before it is known whose rows it is of.
struct Unplaced(BuildRow, Option<(Digest, u64)>);

impl Record for Unplaced {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let entry = format!("{}:{}", row.text("entry")?, row.text("version")?);
        let outcome = row.maybe("outcome")?;
        let state = match (row.text("state")?, outcome.as_deref()) {
            ("queued", _) => BuildState::Queued,
            ("running", _) => BuildState::Running,
            ("ended", Some(BUILT)) => BuildState::Built,
            ("ended", Some(why)) => BuildState::Refused(why.to_owned()),
            _ => return Err(CORRUPT),
        };
        let log = match row.maybe("log_digest")? {
            Some(digest) => {
                let digest = Digest::parse(&digest).map_err(|_| CORRUPT)?;
                Some((digest, row.count("log_bytes")?))
            }
            None => None,
        };
        let row = BuildRow {
            view: BuildView {
                build: RunId::parse(row.text("build")?).map_err(|_| CORRUPT)?,
                entry: EntryRef::parse(&entry).map_err(|_| CORRUPT)?,
                state,
            },
            log: None,
            source_revision: row.count("source_revision")?,
            sources: (row.digest("sources_digest")?, row.count("sources_bytes")?),
            toolchain: row.text("toolchain")?.to_owned(),
            libraries: serde_json::from_str(row.text("libraries")?).map_err(|_| CORRUPT)?,
            ordered_by: serde_json::from_str(row.text("ordered_by")?).map_err(|_| CORRUPT)?,
            drew_on: row.drew_on()?,
        };
        Ok(Self(row, log))
    }
}

fn placed(rows: &impl ScopedRead, found: Option<Unplaced>) -> Option<BuildRow> {
    found.map(|Unplaced(row, log)| BuildRow {
        log: log.map(|(digest, size)| BlobRef {
            scope: rows.scope(),
            digest,
            size,
        }),
        ..row
    })
}

pub(crate) fn build(rows: &impl ScopedRead, build: RunId) -> Result<Option<BuildRow>, Refusal> {
    let build = build.to_string();
    Ok(placed(
        rows,
        rows.one(BUILD, [("build", Value::Text(&build))])?,
    ))
}

/// The build of `entry` that was ordered last.
pub(crate) fn last(rows: &impl ScopedRead, entry: &EntryRef) -> Result<Option<BuildRow>, Refusal> {
    let name = entry.unversioned().to_string();
    Ok(placed(
        rows,
        rows.one(LAST_BUILD, [("entry", Value::Text(&name))])?,
    ))
}

/// Whether `build` is one of `rows` that is open, and `generation` is the
/// opening that runs it.
pub(crate) fn is_open(
    rows: &impl ScopedRead,
    build: RunId,
    generation: Generation,
) -> Result<bool, Refusal> {
    let build = build.to_string();
    let at = [
        ("build", Value::Text(&build)),
        ("generation", Value::Integer(number(generation.get())?)),
    ];
    let open: Option<Count> = rows.one(HOLDS_BUILD, at)?;
    Ok(open.is_some_and(|open| open.0 > 0))
}

/// The place among the home's records of what ordered `build`, which is open.
pub(crate) fn asked_by(rows: &impl ScopedRead, build: RunId) -> Result<Option<Seq>, Refusal> {
    let build = build.to_string();
    let record: Option<Count> = rows.one(ASKED_BY, [("build", Value::Text(&build))])?;
    Ok(record.map(|record| Seq(record.0)))
}

fn sources_holder(build: RunId) -> HolderId {
    HolderId(format!("build:{build}:sources"))
}

fn log_holder(build: RunId) -> HolderId {
    HolderId(format!("build:{build}:log"))
}

struct BuildId(RunId);

impl Record for BuildId {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let build = RunId::parse(row.text("build")?);
        build.map(Self).map_err(|_| CORRUPT)
    }
}

/// Deletes the builds of `entry` that ended, but for the last `keep`.
fn forget_ended(rows: &impl ScopedTx, entry: &EntryRef, keep: usize) -> Result<(), Refusal> {
    let name = entry.unversioned().to_string();
    let ended: Vec<BuildId> = rows.many(ENDED_BUILDS, [("entry", Value::Text(&name))])?;
    for BuildId(build) in ended.into_iter().skip(keep) {
        rows.release_blob(sources_holder(build))?;
        rows.release_blob(log_holder(build))?;
        let build = build.to_string();
        rows.run(DROP_BUILD, [("build", Value::Text(&build))])?;
    }
    Ok(())
}

/// Fails while a build of `entry` still runs: the version it makes would
/// bring back an entry that is removed.
pub(crate) fn none_runs(rows: &impl ScopedRead, entry: &EntryRef) -> Result<(), Refusal> {
    let open = unended(rows)?;
    let of_it = |row: &BuildRow| row.view.entry.unversioned() == *entry;
    (!open.iter().any(of_it))
        .then_some(())
        .ok_or(STILL_BUILDING)
}

/// Deletes every build of an entry that is removed, of which `none_runs`.
pub(crate) fn forget(rows: &impl ScopedTx, entry: &EntryRef) -> Result<(), Refusal> {
    forget_ended(rows, entry, 0)
}

/// The builds of `rows` that have not ended. Those that nobody goes on with are
/// ended first (`end_over`).
fn unended(rows: &impl ScopedRead) -> Result<Vec<BuildRow>, Refusal> {
    let found: Vec<Unplaced> = rows.many(OPEN_BUILDS, ())?;
    Ok(found.into_iter().map(|it| it.0).collect())
}

/// Ends the builds of `rows` that nobody has the right to go on with any more:
/// whose order lapsed while their person was let in no more, and is again, and
/// those from before their account was closed, whoever comes to them later.
pub(crate) fn end_over(core: &Core, tx: &WriteTx<'_>, rows: &impl ScopedTx) -> Result<(), Refusal> {
    let home = tx.home::<CompendiumTables>();
    for row in unended(rows)? {
        let build = row.view.build.to_string();
        let build = ("build", Value::Text(&build));
        match home.one::<Order>(ORDER, [build])?.filter(|it| !it.lapsed) {
            None => {
                abandon(rows, &row)?;
                home.run(DROP_ORDER, [build])?;
            }
            Some(order) => match order.enter(core, tx) {
                Err(why) if !passes(&why) => order.lapse(core, tx)?,
                _ => {}
            },
        }
    }
    Ok(())
}

/// Ends a build that nobody has the right to any more. Whoever waits for it
/// is owed word of it, as of any other that ended.
fn abandon(rows: &impl ScopedTx, row: &BuildRow) -> Result<(), Refusal> {
    let ended = Ended {
        outcome: ABANDONED,
        artifact: None,
        log: None,
    };
    ended.write(rows, row)
}

/// How a build ended, for its row and for whoever waits for it.
struct Ended<'a> {
    /// `BUILT`, or why there is no version, by its name.
    outcome: &'a str,
    artifact: Option<Digest>,
    log: Option<(StagedBlob, Charge)>,
}

impl Ended<'_> {
    fn write(self, rows: &impl ScopedTx, row: &BuildRow) -> Result<(), Refusal> {
        let build = row.view.build.to_string();
        let holder = log_holder(row.view.build);
        let artifact = self.artifact.map(|artifact| artifact.to_string());
        let blob = self.log.as_ref().map(|(staged, _)| staged.blob());
        let digest = blob.map(|blob| blob.digest.to_string());
        let size = blob.map(|blob| number(blob.size)).transpose()?;
        let held_by = digest.as_ref().map(|_| &*holder.0);
        rows.run(
            END_BUILD,
            [
                ("build", Value::Text(&build)),
                ("outcome", Value::Text(self.outcome)),
                ("artifact_digest", text_or_null(artifact.as_deref())),
                ("log_digest", text_or_null(digest.as_deref())),
                ("log_holder", text_or_null(held_by)),
                ("log_bytes", size.map_or(Value::Null, Value::Integer)),
                ("ended_at", Value::Integer(number(rows.now().0)?)),
            ],
        )?;
        if let Some((staged, charge)) = self.log {
            rows.publish_blob(staged, holder, charge)?;
        }
        forget_ended(rows, &row.view.entry, KEPT)?;
        let ended = BuildEnded {
            build: row.view.build,
            entry: row.view.entry.clone(),
            by: row.ordered_by,
            built: self.outcome == BUILT,
            drew_on: row.drew_on.clone(),
        };
        owe(rows, BUILD_ENDED, &build, Revision(1), &ended)
    }
}

/// A build order that has not ended, as the home keeps it.
#[derive(Clone, Copy)]
struct Order {
    build: RunId,
    person: PersonId,
    standing: Option<StandingId>,
    /// The opening that runs it.
    generation: Generation,
    /// Its right ended while its person was let in no more. It is not run
    /// again, and stays until its build can be ended.
    lapsed: bool,
}

impl Record for Order {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let standing = row.maybe("standing")?;
        let standing = standing.map(|text| StandingId::parse(&text).map_err(|_| CORRUPT));
        Ok(Self {
            build: RunId::parse(row.text("build")?).map_err(|_| CORRUPT)?,
            person: PersonId::parse(row.text("person")?).map_err(|_| CORRUPT)?,
            standing: standing.transpose()?,
            generation: Generation::new(row.count("generation")?).ok_or(CORRUPT)?,
            lapsed: row.count("lapsed")? > 0,
        })
    }
}

impl Order {
    /// The rows of whoever ordered it, if they may still be there and it is
    /// open.
    fn enter<'x>(&self, core: &Core, tx: &impl Tx<'x>) -> Result<arca::AthanorGrant<'x>, Refusal> {
        core.sanctum
            .enter_execution(tx, self.person, self.claim(), self.standing)
    }

    const fn claim(&self) -> Execution {
        Execution::Run {
            run: self.build,
            attempt: self.generation,
        }
    }

    /// Ends an order whose right to go on ended, and its build with it, in
    /// the rows of its own person: they may be here still though the chat they
    /// ordered it from is not, or though their account was closed since. Nothing
    /// it made is kept. Where they are not either, the order stays, lapsed, for
    /// the first who finds them let in again: `Builds::start`, or `end_over`.
    fn lapse(&self, core: &Core, tx: &WriteTx<'_>) -> Result<(), Refusal> {
        match core.sanctum.looks_after(tx, self.person, self.claim()) {
            Ok(grant) => {
                let rows = tx.athanor(&grant);
                if let Some(row) = build(&rows, self.build)? {
                    abandon(&rows, &row)?;
                }
                Ok(self.drop(tx)?)
            }
            Err(why) if passes(&why) => Err(why),
            Err(_) => {
                let build = self.build.to_string();
                let home = tx.home::<CompendiumTables>();
                home.run(LAPSE_ORDER, [("build", Value::Text(&build))])?;
                Ok(())
            }
        }
    }

    fn drop(&self, tx: &WriteTx<'_>) -> Result<(), StoreError> {
        let build = self.build.to_string();
        let home = tx.home::<CompendiumTables>();
        home.run(DROP_ORDER, [("build", Value::Text(&build))])?;
        Ok(())
    }
}

/// An order that was let in and has what it takes.
struct Begun {
    _claim: Claim,
    order: Order,
    athanor: AthanorId,
    row: BuildRow,
    /// Each library's component, and its WIT.
    libraries: Vec<(Embedded, BlobRef, Files)>,
    /// Whose code it has: what built in that is, and its source where that was forked.
    others: BTreeSet<Maker>,
}

/// What a build came to, before it is written.
enum Came {
    Version(Box<Version>, Option<Digest>, String),
    /// Why there is none, by its name, and what the build said.
    Nothing(String, String),
}

impl Came {
    /// The last of what the build said, as much as is kept of it.
    fn log(&self) -> String {
        let (Self::Version(_, _, log) | Self::Nothing(_, log)) = self;
        tail(log).to_owned()
    }
}

pub struct Builds {
    core: Arc<Core>,
}

impl Builds {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    pub async fn toolchains(
        &self,
        athanor: AthanorId,
    ) -> Result<Option<Vec<Toolchain>>, BuildRefusal> {
        self.core.builds.toolchains(athanor).await
    }

    /// Whether the source of `entry` can be built, as far as reading it
    /// tells, by a caller who is shown its `tree`.
    pub(crate) async fn validate(&self, entry: &EntryRef, tree: &BlobRef) -> Result<Plan, Refusal> {
        let entry = entry.clone();
        let planned = move |archive: Vec<u8>| plan(&entry, &bundle::read(&archive, TREE_BOUNDS)?);
        self.core.opens(tree, planned).await
    }

    /// Orders a build of an entry's source as it stands, and answers before
    /// it runs.
    pub async fn compile(&self, op: Admitted<BuildCompile>) -> Result<Acted<BuildView>, Refusal> {
        let (op, core) = (Arc::new(op), self.core.clone());
        let entry = op.args().entry.clone();
        if entry.version().is_some() {
            return Err(VERSIONED);
        }
        let named = op.args().libraries.clone().unwrap_or_default();
        let read = self.core.store().read({
            let (op, core, entry) = (op.clone(), core.clone(), entry.clone());
            move |tx| {
                let rows = tx.athanor(&op.enter(tx)?);
                let (libraries, makers, mut drew_on) = libraries(&core, &rows, &op, &named)?;
                let tree = sources::needed(&rows, &entry)?;
                has_read(&op, &tree.drew_on);
                drew_on.absorb(&tree.drew_on);
                let others = rows::forked_from(&rows, &entry)?;
                Ok::<_, Refusal>((tree, (libraries, makers, others), drew_on))
            }
        });
        let (tree, (libraries, makers, others), drew_on) = read.await?;
        // The build's own copy of the source is the source as it is.
        let planned = self.core.opens(&tree.files, {
            let entry = entry.clone();
            move |copy| Ok((plan(&entry, &bundle::read(&copy, TREE_BOUNDS)?)?, copy))
        });
        let (plan, copy) = planned.await?;
        if entry.kind != EntryKind::Reagent && !libraries.is_empty() {
            return Err(LIBRARY_INVALID);
        }
        let scope = tree.files.scope;
        let copy = core.stage(scope, sources::payer(scope)?, copy).await?;
        let planned = Planned {
            plan,
            tree,
            libraries,
            makers,
            others,
            drew_on,
        };
        let build = RunId::mint(self.core.store().now().0, random()?);
        let order = Order {
            build,
            person: op.person(),
            standing: op.standing(),
            generation: self.core.store().generation(),
            lapsed: false,
        };
        let view = BuildView {
            build,
            entry: planned.plan.entry().clone(),
            state: BuildState::Queued,
        };
        let queued = self.core.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&op.enter(tx)?);
            // It may be told that the source is another by now, or that its
            // version is stored already.
            has_read(&op, &entries::drew_on(&rows, planned.plan.entry())?);
            end_over(&core, tx, &rows)?;
            planned.stands(&rows)?;
            if let Leave::Asked(card) = core.sanctum.cards().turn(tx, &op, planned.about()?)? {
                return Ok(Acted::Asked(card));
            }
            queue(&rows, tx, &order, &op, &planned, copy)?;
            Ok::<_, Refusal>(Acted::Done(view))
        });
        let queued = queued.await?;
        if let Acted::Done(_) = queued {
            carry(&self.core, build);
        }
        Ok(queued)
    }

    /// Where the build that the same call ordered before stands now. One
    /// that had its person asked ordered none, and cannot be answered again:
    /// it is made anew, under another key, once they said yes.
    pub(crate) fn ordered(
        rows: &impl ScopedRead,
        call: &Repeat<BuildCompile>,
    ) -> Result<BuildView, Refusal> {
        let at = [("call_key", Value::Text(call.key().key()))];
        let found = placed(rows, rows.one(BUILD_CALLED, at)?);
        let found = found.ok_or(Repeat::<BuildCompile>::unanswerable())?;
        Ok(found.view)
    }

    /// Goes on with every order that nobody is at work on: those the last
    /// opening did not end, after a while those this one could not, and those
    /// that lapsed as soon as somebody's place in the home is another. A home
    /// that cannot be read is a fault, and is looked at anew as this is begun
    /// again.
    pub(crate) fn start(&self) {
        let core = self.core.clone();
        let work = move |token: Token| -> BoxFuture<'static, Exit> {
            let core = core.clone();
            Box::pin(async move {
                let mut places = core.store().signal(Head::of(STANDING_CHANGED));
                loop {
                    places.borrow_and_update();
                    let looked = goes_on(&core).await;
                    let waits = async {
                        if looked.is_ok() {
                            core.left.notified().await;
                        }
                        sleep(AGAIN).await;
                    };
                    tokio::select! {
                        () = token.cancelled() => return Exit::Done,
                        () = waits => {}
                        Ok(()) = places.changed(), if looked.is_ok() => {}
                    }
                    if let Err(why) = looked {
                        return Exit::Fault(why.reason);
                    }
                }
            })
        };
        let tasks = self.core.sanctum.tasks();
        tasks.run("compendium.builds", Box::new(work));
    }
}

/// Whether what stopped a build passes by itself: a home that could not be read
/// or written just then, or not in time.
const fn passes(why: &Refusal) -> bool {
    matches!(why.class, Class::Unavailable | Class::Timeout)
}

/// Carries every order that is open.
async fn goes_on(core: &Arc<Core>) -> Result<(), Refusal> {
    let orders = core
        .store()
        .read(|tx| tx.home::<CompendiumTables>().many::<Order>(ORDERS, ()));
    for order in orders.await? {
        carry(core, order.build);
    }
    Ok(())
}

/// A build that is to be ordered, as its source and its libraries were read.
struct Planned {
    plan: Plan,
    tree: Tree,
    libraries: Vec<Embedded>,
    /// Who made each of them, as a person reads it.
    makers: Vec<String>,
    /// Whose code the source has in it.
    others: BTreeSet<Maker>,
    /// What the source and the libraries were written from.
    drew_on: ScopeSet,
}

impl Planned {
    /// Fails where it cannot be ordered as `rows` have things now. What is
    /// built is the source its person reads as they order it.
    fn stands(&self, rows: &impl ScopedRead) -> Result<(), Refusal> {
        let entry = self.plan.entry();
        if sources::needed(rows, entry)? != self.tree {
            return Err(SOURCE_CHANGED);
        }
        if rows::find(rows, entry)?.is_some() {
            return Err(VERSION_STORED);
        }
        (unended(rows)?.len() < MAX_OPEN)
            .then_some(())
            .ok_or(TOO_MANY)
    }

    /// What a turn's person is asked before it is ordered.
    fn about(&self) -> Result<About, Refusal> {
        let (tree, makes) = (&self.tree, self.plan.entry());
        let whose = (&self.libraries, &self.makers, &self.others);
        let said = (makes, tree.revision.0, tree.files.digest, whose);
        let version = makes.version().unwrap_or_default();
        let mut facts = vec![
            Fact::written("New version", version),
            Fact::said("Source", format!("At revision {}", tree.revision.0)),
        ];
        let others = self.others.iter();
        facts.extend(others.map(|it| Fact::said("Source has code from", it)));
        for (library, maker) in self.libraries.iter().zip(&self.makers) {
            facts.push(Fact::written("Library", &library.entry));
            facts.push(Fact::said("Library from", maker));
        }
        about(makes, None, said, facts)
    }
}

/// Finds each library in the rows of whoever `op` is of, who made it, and all that
/// they were written from.
fn libraries(
    core: &Core,
    rows: &impl ScopedRead,
    op: &Admitted<BuildCompile>,
    named: &[EntryRef],
) -> Result<(Vec<Embedded>, Vec<String>, ScopeSet), Refusal> {
    let (mut found, mut drew_on): (Vec<Embedded>, _) = (Vec::new(), ScopeSet::new());
    let mut makers = Vec::new();
    for entry in named {
        let once = !found.iter().any(|it| it.entry == *entry);
        if entry.kind != EntryKind::Reagent || entry.version().is_none() || !once {
            return Err(LIBRARY_INVALID);
        }
        let held = core.held_for(op, rows, entry)?;
        drew_on.absorb(&held.drew_on);
        makers.push(held.provenance.maker());
        found.push(Embedded {
            entry: entry.clone(),
            digest: held.artifact,
        });
    }
    (found.len() as u64 <= MAX_LIBRARIES)
        .then_some((found, makers, drew_on))
        .ok_or(LIBRARY_INVALID)
}

fn queue(
    rows: &AthanorTx<'_, '_>,
    tx: &WriteTx<'_>,
    order: &Order,
    op: &Admitted<BuildCompile>,
    planned: &Planned,
    (staged, charge): Put,
) -> Result<(), Refusal> {
    let (build, entry) = (order.build.to_string(), planned.plan.entry());
    let (name, holder) = (entry.unversioned().to_string(), sources_holder(order.build));
    let (blob, generation) = (staged.blob(), number(order.generation.get())?);
    let digest = blob.digest.to_string();
    let as_text = |value: serde_json::Result<String>| value.map_err(|_| CORRUPT);
    let libraries = as_text(serde_json::to_string(&planned.libraries))?;
    let by = as_text(serde_json::to_string(&op.actor()))?;
    // A turn may have read on since it was admitted.
    let mut drew_on = op.read_scopes(tx)?;
    drew_on.absorb(&planned.drew_on);
    let sources = source_scopes(&drew_on)?;
    rows.run(
        ADD_BUILD,
        [
            ("build", Value::Text(&build)),
            ("entry", Value::Text(&name)),
            ("version", Value::Text(entry.version().unwrap_or_default())),
            (
                "source_revision",
                Value::Integer(number(planned.tree.revision.0)?),
            ),
            ("sources_digest", Value::Text(&digest)),
            ("sources_holder", Value::Text(&holder.0)),
            ("sources_bytes", Value::Integer(number(blob.size)?)),
            ("toolchain", Value::Text(planned.plan.toolchain)),
            ("libraries", Value::Text(&libraries)),
            ("state", Value::Text("queued")),
            ("generation", Value::Integer(generation)),
            ("ordered_by", Value::Text(&by)),
            ("call_key", text_or_null(op.key().map(|key| key.key()))),
            ("ordered_at", Value::Integer(number(rows.now().0)?)),
            ("source_scopes", Value::Text(&sources)),
        ],
    )?;
    rows.publish_blob(staged, holder, charge)?;
    let (person, standing) = (
        order.person.to_string(),
        order.standing.map(|it| it.to_string()),
    );
    let scope = rows.scope().to_string();
    tx.home::<CompendiumTables>().run(
        ADD_ORDER,
        [
            ("build", Value::Text(&build)),
            ("person", Value::Text(&person)),
            ("standing", text_or_null(standing.as_deref())),
            ("generation", Value::Integer(generation)),
            ("scope", Value::Text(&scope)),
            ("record", Value::Integer(number(rows.last_record()?.0)?)),
        ],
    )?;
    Ok(())
}

/// Runs an order to its end, whoever waits for it.
fn carry(core: &Arc<Core>, build: RunId) {
    let work = {
        let core = core.clone();
        async move {
            // What stops it here is the home's own trouble: its row stays
            // open. Where that may pass it is gone on with in a while, and
            // else by the next opening.
            let left = carried(&core, build).await;
            if left.is_err_and(|why| passes(&why)) {
                core.left.notify_one();
            }
        }
    };
    let tasks = core.sanctum.tasks();
    tasks.effect("compendium.build", Box::pin(work));
}

async fn carried(core: &Arc<Core>, build: RunId) -> Result<(), Refusal> {
    let Some(begun) = begin(core, build).await? else {
        return Ok(());
    };
    let came = match made(core, &begun).await {
        Ok(came) => came,
        // What the build answered is refused as a stranger's bytes are, and
        // a home that could not read its own is no answer at all.
        Err(why) if passes(&why) || why.class == Class::NotOwner => return Err(why),
        Err(why) => Came::Nothing(why.reason.as_str().to_owned(), why.message.to_string()),
    };
    let no_room =
        [StoreError::Depleted, StoreError::StorageQuota].map(|it| Refusal::from(it).reason);
    let said = came.log();
    match end(core, &begun, came).await {
        // The disk, or what its person may store, filled up once there was
        // room for it, and nothing of it is stored. It is not built again for
        // that.
        Err(why) if no_room.contains(&why.reason) => {
            let nothing = Came::Nothing(why.reason.as_str().to_owned(), said);
            end(core, &begun, nothing).await
        }
        ended => ended,
    }
}

/// A build this opening is at work on. It is no longer once this goes.
struct Claim {
    core: Arc<Core>,
    build: RunId,
}

impl Claim {
    /// Claims `build`, unless somebody here is at work on it.
    fn of(core: &Arc<Core>, build: RunId) -> Option<Self> {
        lock(&core.building).insert(build).then(|| Self {
            core: core.clone(),
            build,
        })
    }
}

impl Drop for Claim {
    fn drop(&mut self) {
        lock(&self.core.building).remove(&self.build);
    }
}

/// The order of `build` as its row has it now, claimed, and the rows of its
/// person, where it is to go on. It is taken up by one at a time: what an
/// opening finds as it starts may be ordered, taken up or over by the time it
/// comes to it. One whose right ended, whether it does now or did before, is
/// let go of here.
fn stands<'x>(
    core: &Arc<Core>,
    tx: &WriteTx<'x>,
    build: RunId,
) -> Result<Option<(Claim, Order, arca::AthanorGrant<'x>)>, Refusal> {
    let named = build.to_string();
    let home = tx.home::<CompendiumTables>();
    let order: Option<Order> = home.one(ORDER, [("build", Value::Text(&named))])?;
    let Some(order) = order else {
        return Ok(None);
    };
    // Nobody runs it any more, also while whoever did still has it claimed.
    if order.lapsed {
        order.lapse(core, tx)?;
        return Ok(None);
    }
    let Some(claim) = Claim::of(core, build) else {
        return Ok(None);
    };
    match order.enter(core, tx) {
        Ok(grant) => Ok(Some((claim, order, grant))),
        Err(why) if passes(&why) => Err(why),
        Err(_) => {
            order.lapse(core, tx)?;
            Ok(None)
        }
    }
}

/// Takes the order up in this opening, or lets go of it. There may be no room
/// to begin it: one that is over takes none, and does not wait for any.
async fn begin(core: &Arc<Core>, build: RunId) -> Result<Option<Begun>, Refusal> {
    let (this, of) = (core.store().generation(), core.clone());
    let begun = core.store().write(Lane::Normal, move |tx| {
        let Some((claim, order, grant)) = stands(&of, tx, build)? else {
            return Ok(None);
        };
        let (named, home) = (build.to_string(), tx.home::<CompendiumTables>());
        let rows = tx.athanor(&grant);
        let now = [
            ("build", Value::Text(&named)),
            ("generation", Value::Integer(number(this.get())?)),
        ];
        rows.run(RUN_BUILD, now)?;
        home.run(SET_ORDER, now)?;
        let row = self::build(&rows, order.build)?.ok_or(CORRUPT)?;
        let mut libraries = Vec::new();
        let mut others = rows::forked_from(&rows, &row.view.entry)?;
        for embedded in &row.libraries {
            // One that was removed meanwhile is not built in, nor one that was
            // made anew from more: its component may be the same, and what it
            // says of itself another.
            let held = of.held(&rows, &embedded.entry).ok();
            let held = held.filter(|held| held.artifact == embedded.digest);
            let held = held.filter(|held| held.drew_on.iter().all(|it| row.drew_on.contains(it)));
            let Some(held) = held else { continue };
            let wit = held.wit.as_deref().and_then(wit_files).unwrap_or_default();
            libraries.push((embedded.clone(), held.blob(&rows), wit));
            others.extend(held.provenance.others());
        }
        Ok(Some(Begun {
            _claim: claim,
            order: Order {
                generation: this,
                ..order
            },
            athanor: grant.athanor(),
            row,
            libraries,
            others,
        }))
    });
    let begun: Result<Option<Begun>, Refusal> = begun.await;
    let full = Refusal::from(StoreError::Depleted).reason;
    if begun.as_ref().is_err_and(|why| why.reason == full) {
        let of = core.clone();
        let ends = core
            .store()
            .write(Lane::Control, move |tx| stands(&of, tx, build).map(drop));
        ends.await?;
    }
    begun
}

/// Has the order run, and checks what came of it as anything else that is
/// to be stored.
async fn made(core: &Core, begun: &Begun) -> Result<Came, Refusal> {
    let Begun { row, athanor, .. } = begun;
    if begun.libraries.len() != row.libraries.len() {
        return Err(LIBRARY_INVALID);
    }
    let sources = BlobRef {
        scope: ScopeId::Athanor(*athanor),
        digest: row.sources.0,
        size: row.sources.1,
    };
    let entry = &row.view.entry;
    let planned = core.opens(&sources, {
        let entry = entry.unversioned();
        move |archive| {
            let files = bundle::read(&archive, TREE_BOUNDS)?;
            Ok((plan(&entry, &files)?, files))
        }
    });
    let (planned, files) = planned.await?;
    if planned.toolchain == STATIC {
        let content = match entry.kind {
            EntryKind::Scroll => Content::Scroll(files),
            _ => Content::Tincture(files),
        };
        let version = core.computes(move || Version::of(planned.manifest, content));
        let version = Box::new(version.await?);
        return Ok(Came::Version(version, None, String::new()));
    }
    let mut libraries = Vec::new();
    for (embedded, blob, wit) in &begun.libraries {
        libraries.push(Library {
            entry: embedded.entry.clone(),
            digest: embedded.digest,
            component: core.bytes(blob).await?,
            wit: wit.clone().into_iter().collect(),
        });
    }
    let order = BuildOrder {
        build: row.view.build,
        athanor: *athanor,
        kind: entry.kind,
        toolchain: planned.toolchain.to_owned(),
        sources: row.sources.0,
        files: files.clone().into_iter().collect(),
        libraries,
    };
    match core.builds.run(order).await {
        Err(BuildRefusal::Failed { log }) => Ok(Came::Nothing("failed".to_owned(), log)),
        Err(why) => Ok(Came::Nothing(why.word().to_owned(), String::new())),
        Ok(output) => {
            let (toolchain, log) = (output.toolchain, output.log.clone());
            let (kind, libraries) = (entry.kind, row.libraries.clone());
            let checked = core.computes(move || {
                let content = content(kind, files, output, &libraries)?;
                Version::of(planned.manifest, content)
            });
            match checked.await {
                Ok(version) => Ok(Came::Version(Box::new(version), toolchain, log)),
                Err(why) if why.class == Class::Unavailable => Err(why),
                Err(why) => Ok(Came::Nothing(why.reason.as_str().to_owned(), log)),
            }
        }
    }
}

/// What a build's outputs make of an entry, once each is what its builder
/// said and all of them are what was asked for.
fn content(
    kind: EntryKind,
    sources: Files,
    output: BuildOutput,
    ordered: &[Embedded],
) -> Result<Content, Refusal> {
    let mut outputs: Files = BTreeMap::new();
    for Output {
        path,
        digest,
        bytes,
    } in output.outputs
    {
        if digest != Digest::of(&bytes) || !is_path(&path) || outputs.insert(path, bytes).is_some()
        {
            return Err(OUTPUT_INVALID);
        }
    }
    OUTPUT_BOUNDS.hold(&outputs)?;
    let named = |mut libraries: Vec<Embedded>| {
        libraries.sort_by(|a, b| a.entry.cmp(&b.entry));
        libraries
    };
    if named(output.libraries) != named(ordered.to_vec()) {
        return Err(OUTPUT_INVALID);
    }
    match kind {
        EntryKind::Tincture => {
            let mut files = page_files(sources);
            files.extend(outputs);
            Ok(Content::Tincture(files))
        }
        EntryKind::Reagent => {
            let component = outputs.remove(COMPONENT).ok_or(OUTPUT_INVALID)?;
            outputs.remove(LOCKFILE);
            let below = |(path, bytes): (String, Vec<u8>)| {
                let path = path.strip_prefix(WIT)?.to_owned();
                path.ends_with(".wit").then_some((path, bytes))
            };
            let wit: Option<Files> = outputs.into_iter().map(below).collect();
            let wit = wit.ok_or(OUTPUT_INVALID)?;
            WIT_BOUNDS.hold(&wit)?;
            Ok(Content::Reagent { component, wit })
        }
        // No builder is asked for one.
        EntryKind::Scroll => Err(OUTPUT_INVALID),
    }
}

/// The last of a log, cut between characters.
fn tail(log: &str) -> &str {
    let mut from = log.len().saturating_sub(MAX_LOG_BYTES);
    while !log.is_char_boundary(from) {
        from += 1;
    }
    &log[from..]
}

/// Writes what the order came to, with its version where it made one, and
/// owes word of it.
async fn end(core: &Arc<Core>, begun: &Begun, came: Came) -> Result<(), Refusal> {
    let (order, athanor, row) = (begun.order, begun.athanor, begun.row.clone());
    let scope = ScopeId::Athanor(athanor);
    let (version, log, why) = match came {
        Came::Version(version, toolchain, log) => (Some((version, toolchain)), log, None),
        Came::Nothing(why, log) => (None, log, Some(why)),
    };
    let staged = match &version {
        Some((version, toolchain)) => {
            let provenance = Provenance::Built {
                build: order.build,
                source_revision: row.source_revision,
                toolchain: row.toolchain.clone(),
                toolchain_digest: *toolchain,
                libraries: row.libraries.clone(),
                others: begun.others.clone(),
            };
            Some(core.stage_version(athanor, version, provenance).await)
        }
        None => None,
    };
    // An end that keeps no version gives a place back and takes no room.
    let lane = match staged {
        Some(Ok(_)) => Lane::Normal,
        _ => Lane::Control,
    };
    let log = match tail(&log) {
        "" => None,
        // A log there is no room for is not why a build is lost.
        log => core
            .stage(scope, athanor, log.as_bytes().to_vec())
            .await
            .ok(),
    };
    let (of, full) = (core.clone(), Refusal::from(StoreError::Depleted).reason);
    let ended = core.store().write(lane, move |tx| {
        let grant = match order.enter(&of, tx) {
            Ok(grant) => grant,
            Err(why) if passes(&why) => return Err(why),
            // Whoever ordered it may not be here any more, and neither may
            // what it made: an entry that went stays gone.
            Err(_) => return order.lapse(&of, tx),
        };
        let rows = tx.athanor(&grant);
        let stored = match (version, staged) {
            // One that is there already, as another build of the same source
            // leaves it, takes no room. Another of its name refuses it before
            // anything of it is written.
            (Some((version, _)), Some(staged)) => match rows::holds(&rows, &version) {
                Ok(true) => Ok(version.digest),
                Ok(false) => staged
                    .and_then(|staged| rows::store(&rows, &version, staged, &row.drew_on))
                    .map(|()| version.digest),
                Err(why) => Err(why),
            },
            _ => Err(NOT_FOUND),
        };
        let (outcome, artifact) = match (stored, why) {
            (Ok(artifact), _) => (BUILT.to_owned(), Some(artifact)),
            (Err(_), Some(why)) => (why, None),
            // A disk with no room for what it made is why there is none.
            (Err(why), None) if passes(&why) && why.reason != full => return Err(why),
            (Err(why), None) => (why.reason.as_str().to_owned(), None),
        };
        order.drop(tx)?;
        let ended = Ended {
            outcome: &outcome,
            artifact,
            log,
        };
        ended.write(&rows, &row)
    });
    ended.await
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;

    use prima::Operation;
    use prima::testkit::vectors;
    use sanctum::testing::{self, Inline, LiveGate, NoQuota, Outside, Parts, people, person};
    use sanctum::{Caller, RawCall, Sanctum};
    use serde::Serialize;

    use super::*;
    use crate::Compendium;
    use crate::ops::source::Content as Written;
    use crate::ops::{
        BuildCompileAnswer, BuildCompileArgs, BuildHandlers, EntryHandlers, EntryInspect,
        SourceHandlers, SourceWrite, SourceWriteArgs,
    };
    use crate::ports::{Facts, Fences};
    use crate::testkit::FakeBuilds;

    fn entry(text: &str) -> EntryRef {
        EntryRef::parse(text).unwrap()
    }

    fn tree(files: &[(&str, &str)]) -> Files {
        let file = |(path, text): &(&str, &str)| ((*path).to_owned(), text.as_bytes().to_vec());
        files.iter().map(file).collect()
    }

    async fn admits<O: Operation<Args: Serialize>>(
        sanctum: &Sanctum,
        me: &Caller,
        args: O::Args,
    ) -> Admitted<O> {
        let raw = RawCall::of(&args).unwrap();
        sanctum.gate().admit(me, raw).await.unwrap()
    }

    /// Whoever is let in again hears what became of a build that lapsed as it
    /// ended, though the work that ended it has not let go of it yet, and
    /// though the disk is full by then: nothing else has it looked at.
    #[tokio::test]
    async fn a_build_that_lapsed_ends_while_it_is_still_claimed() {
        for is_full in [false, true] {
            lapses_as_it_ends(is_full).await;
        }
    }

    async fn lapses_as_it_ends(is_full: bool) {
        const MADE: &str = r#"{"name":"made","publisher":"local","version":"1.0.0"}"#;
        let tasks = Arc::new(Inline::default());
        let parts = Parts {
            catalog: crate::ops::declare(Parts::default().catalog),
            entries: Arc::new(Facts),
            fences: Arc::new(Fences),
            tasks: tasks.clone(),
            ..Parts::default()
        };
        let clock = parts.clock.clone();
        let sanctum = Arc::new(LiveGate.sanctum(parts.with_domains(&[crate::DOMAIN])));
        let builds = Arc::new(FakeBuilds::default());
        let home = Compendium::new(
            sanctum.clone(),
            builds,
            Arc::new(Outside::default()),
            Arc::new(NoQuota),
            Vec::new(),
        );
        let whose = people().seated[0];
        let me = person(whose);
        testing::known(&sanctum, &[&me]).await;
        let write = SourceWriteArgs {
            at: 0,
            content: Some(Written::Text(MADE.to_owned())),
            entry: entry("r:local.made"),
            path: MANIFEST.to_owned(),
            remove: None,
        };
        let write = admits::<SourceWrite>(&sanctum, &me, write).await;
        SourceHandlers::write(&home, write).await.unwrap();
        let order = BuildCompileArgs {
            entry: entry("r:local.made"),
            libraries: None,
        };
        let order = admits::<BuildCompile>(&sanctum, &me, order).await;
        let BuildCompileAnswer::Build(ordered) =
            BuildHandlers::compile(&home, order).await.unwrap()
        else {
            panic!("nobody is asked")
        };

        let core = &home.core;
        let begun = begin(core, ordered.build).await.unwrap().unwrap();
        testing::deny(&sanctum, whose).await;
        let came = Came::Nothing("failed".to_owned(), String::new());
        end(core, &begun, came).await.unwrap();
        testing::readmit(&sanctum, whose).await;
        if is_full {
            clock.leave_free(0);
            arca::testkit::look_at_disk(core.store());
        }
        goes_on(core).await.unwrap();
        tasks.settle().await;

        let asks = serde_json::from_str(r#"{"entry":"r:local.made"}"#).unwrap();
        let asks = admits::<EntryInspect>(&sanctum, &me, asks).await;
        let answer = EntryHandlers::inspect(&home, asks).await.unwrap();
        let answer = serde_json::to_value(answer).unwrap();
        let build = &answer["entry"]["build"];
        assert_eq!(
            (&build["state"], &build["reason"]),
            (&"refused".into(), &"abandoned".into())
        );
        // It lets go of nothing that is there still.
        drop(begun);
        let orders = core
            .store()
            .read(|tx| tx.home::<CompendiumTables>().many::<Order>(ORDERS, ()));
        assert!(orders.await.unwrap().is_empty());
    }

    #[test]
    fn a_source_says_what_it_makes_and_with_what() {
        let manifest =
            |more: &str| format!(r#"{{"name":"a","publisher":"local","version":"1.0.0"{more}}}"#);
        let page = r#","tincture":{"entry":"index.html"}"#;
        let built = r#","tincture":{"entry":"dist/index.html","build":{"tool":"vite"}}"#;
        for (kind, more, toolchain) in [
            ("r", "", RUST),
            ("t", page, STATIC),
            ("t", built, JAVASCRIPT),
            ("s", r#","scroll":{}"#, STATIC),
        ] {
            let named = entry(&format!("{kind}:local.a"));
            let files = tree(&[(MANIFEST, &manifest(more)), ("SKILL.md", "")]);
            let planned = plan(&named, &files).unwrap();
            assert_eq!(planned.toolchain, toolchain);
            assert_eq!(planned.entry().version(), Some("1.0.0"));
        }
        let files = tree(&[(MANIFEST, &manifest(""))]);
        assert_eq!(plan(&entry("r:local.b"), &files), Err(NOT_ITS_SOURCE));
        assert_eq!(plan(&entry("r:local.a"), &Files::new()), Err(NO_MANIFEST));
        // The builds service knows the two by the same names.
        let known = vectors("locus_builds").texts("languages");
        assert_eq!(known, [RUST, JAVASCRIPT]);
    }

    #[test]
    fn the_bounds_and_the_refusals_are_the_builds_services() {
        let vectors = vectors("locus_builds");
        let bounds = vectors.section("bounds");
        let bound = |name: &str| usize::try_from(bounds[name].as_u64().unwrap()).unwrap();
        assert_eq!(bound("max_source_files"), TREE_BOUNDS.files);
        assert_eq!(bound("max_source_bytes"), TREE_BOUNDS.bytes);
        assert_eq!(bound("max_output_files"), OUTPUT_BOUNDS.files);
        assert_eq!(bound("max_output_bytes"), OUTPUT_BOUNDS.bytes);
        assert_eq!(bound("max_library_wit_files"), WIT_BOUNDS.files);
        assert_eq!(vectors.section("reagent_wasm"), COMPONENT);
        assert_eq!(vectors.section("reagent_lockfile"), LOCKFILE);
        assert_eq!(
            vectors.section("reagent_wit").as_str().unwrap().to_owned() + "/",
            WIT
        );
        let statuses = vectors.section("statuses").as_object().unwrap();
        for word in statuses.keys() {
            assert_eq!(BuildRefusal::of(word).unwrap().word(), word);
        }
        assert_eq!(statuses.len(), 9);
        assert_eq!(BuildRefusal::of("built"), None);
    }

    /// Whoever is shown why a build made nothing is told what to do about it:
    /// each reason that these files can end one by is one everybody knows, or
    /// is said here to end none.
    #[test]
    fn why_a_build_made_nothing_is_one_of_the_reasons_everybody_is_told() {
        let known = |why: &str| {
            let named = serde_json::Value::from(why);
            let (one, other) = (named.clone(), named);
            serde_json::from_value::<crate::ops::build::Why>(one).is_ok()
                && serde_json::from_value::<crate::ops::entry::Why>(other).is_ok()
        };
        // They are refused before anything is ordered, or are of something else.
        let ends_none = [
            "archive_invalid",
            "archive_unwritten",
            "builds_open",
            "default_unknown",
            "entry_building",
            "entry_kind_wrong",
            "limit_past_ceiling",
            "manifest_invalid",
            "manifest_misnamed",
            "manifest_missing",
            "manifest_too_large",
            "scroll_too_large_to_change",
            "scrolls_too_large",
            "source_changed",
            "source_versioned",
            "version_exists",
        ];
        let files = [
            include_str!("builds.rs"),
            include_str!("bundle.rs"),
            include_str!("component.rs"),
            include_str!("manifest.rs"),
            include_str!("scroll.rs"),
            include_str!("version.rs"),
        ];
        let named = |text: &'static str| {
            let after = text.split("Reason::new(\"").skip(1);
            after.map(|it| it.split('"').next().unwrap())
        };
        let found: BTreeSet<&str> = files.into_iter().flat_map(named).collect();
        assert!(found.len() > 20, "{found:?}");
        for why in &found {
            assert_ne!(known(why), ends_none.contains(why), "{why}");
        }
        let builders = vectors("locus_builds");
        let builders = builders.section("statuses").as_object().unwrap();
        for why in builders.keys().map(String::as_str).chain([ABANDONED]) {
            assert!(known(why), "{why}");
        }
        let kept = [StoreError::Depleted, StoreError::StorageQuota];
        let kept = kept.map(|why| Refusal::from(why).reason);
        assert!(kept.iter().all(|why| known(why.as_str())));
        assert!(known(crate::rows::CHANGED.reason.as_str()) && !known("another"));
    }

    #[test]
    fn an_output_is_held_to_what_its_builder_said_and_to_what_was_asked() {
        let output = |path: &str, bytes: &[u8]| Output {
            path: path.to_owned(),
            digest: Digest::of(bytes),
            bytes: bytes.to_vec(),
        };
        let library = Embedded {
            entry: entry("r:local.lib:1.0.0"),
            digest: Digest::of(b"lib"),
        };
        let came = |outputs: Vec<Output>, libraries: Vec<Embedded>| BuildOutput {
            outputs,
            libraries,
            toolchain: None,
            log: String::new(),
        };
        let check = |kind, came| {
            content(kind, Files::new(), came, std::slice::from_ref(&library)).map(drop)
        };
        let whole = || {
            vec![
                output(COMPONENT, b"wasm"),
                output(LOCKFILE, b"lock"),
                output("wit/world.wit", b"world"),
            ]
        };
        let named = || vec![library.clone()];
        assert_eq!(check(EntryKind::Reagent, came(whole(), named())), Ok(()));
        let lies = {
            let mut outputs = whole();
            outputs[0].digest = Digest::of(b"another");
            came(outputs, named())
        };
        let more = {
            let mut outputs = whole();
            outputs.push(output("target/debug/a", b"x"));
            came(outputs, named())
        };
        let twice = {
            let mut outputs = whole();
            outputs.push(output(COMPONENT, b"wasm"));
            came(outputs, named())
        };
        let none = came(vec![output(LOCKFILE, b"lock")], named());
        let up = came(
            vec![output(COMPONENT, b""), output("wit/../a.wit", b"")],
            named(),
        );
        let unasked = came(whole(), Vec::new());
        let mut other = library.clone();
        other.digest = Digest::of(b"another");
        let swapped = came(whole(), vec![other]);
        for wrong in [lies, more, twice, none, up, unasked, swapped] {
            assert_eq!(check(EntryKind::Reagent, wrong), Err(OUTPUT_INVALID));
        }
    }

    #[test]
    fn a_long_log_keeps_its_end() {
        let log = format!("é{}", "x".repeat(MAX_LOG_BYTES - 1));
        assert_eq!(tail(&log).len(), MAX_LOG_BYTES - 1);
        assert_eq!(tail("short"), "short");
    }
}
