// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What an entry is, which versions an athanor holds and how each was made.
//!
//! Compendium parses what strangers wrote and runs none of it. It opens no
//! connection and holds no credential: a registry is asked through
//! Sanctum's `Custody`, and a build is run by whoever stands behind
//! `BuildRunner`.
#![forbid(unsafe_code)]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("compendium's `testkit` feature is for tests: a release build must not enable it");

mod activation;
mod asking;
mod builds;
mod bundle;
mod component;
mod entries;
mod events;
mod handlers;
mod keep;
mod manifest;
#[expect(
    clippy::large_enum_variant,
    reason = "an answer is made once and written out, and never kept in number"
)]
#[path = "gen.rs"]
pub mod ops;
pub mod ports;
mod purge;
mod registry;
mod rows;
mod scroll;
mod seed;
mod shape;
mod sources;
mod tables;
#[cfg(feature = "testkit")]
pub mod testkit;
mod version;

use std::collections::BTreeSet;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use arca::{BlobRef, Blobs, Charge, Quota, StagedBlob, Store};
use prima::task::BoxFuture;
use prima::{AthanorId, Class, EntryRef, Reason, Refusal, RunId, ScopeId};
use sanctum::Sanctum;
use tokio::sync::{Semaphore, oneshot};

use keep::Keep;
use version::Version;

pub use activation::Follows;
pub use asking::Acted;
pub use builds::{
    BuildOrder, BuildOutput, BuildRefusal, BuildRunner, BuildState, BuildView, Builds, Library,
    Output, Plan, Toolchain,
};
pub use entries::{Activation, Entries, EntryView, Forked, Runnable};
pub use events::{
    BUILD_ENDED, BuildEnded, ENTRY_ACTIVATED, ENTRY_DEACTIVATED, ENTRY_PUBLISHED, ENTRY_REMOVED,
    EntryActivated, EntryDeactivated, EntryRemoved,
};
pub use manifest::{MANIFEST, MAX_MANIFEST_BYTES, Manifest, Need, Storage};
pub use registry::{Published, Pulled, Registries, Unpublished};
pub use scroll::{ActiveScroll, ScrollFile};
pub use seed::{Filling, SHIPPED, Seed, Shipped};
pub use sources::{SourceWritten, Sources};
pub use version::{Embedded, Origin, Provenance, VersionId};

/// Compendium's tables, the records its commits owe and its own consumers,
/// for `Store::open`.
pub const DOMAIN: arca::DomainSpec = arca::DomainSpec::of::<tables::CompendiumTables>()
    .emitting(&[
        ENTRY_ACTIVATED,
        ENTRY_DEACTIVATED,
        ENTRY_REMOVED,
        BUILD_ENDED,
    ])
    .consuming(&[
        <seed::Fill as arca::Consumer>::SPEC,
        <purge::Purge as arca::Consumer>::SPEC,
    ]);

pub(crate) fn lock<T>(held: &Mutex<T>) -> MutexGuard<'_, T> {
    // Nothing panics while it holds one of these.
    held.lock().unwrap_or_else(PoisonError::into_inner)
}

/// How many archives are opened at once. Each is held whole meanwhile.
const OPENED_AT_ONCE: usize = 2;

const NOT_OPENED: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("archive_unopened"),
    "Something went wrong.",
);

/// What every part of Compendium works with.
pub(crate) struct Core {
    sanctum: Arc<Sanctum>,
    builds: Arc<dyn BuildRunner>,
    blobs: Blobs,
    /// What every athanor is filled with as it is made, and follows after.
    shipped: Vec<Shipped>,
    names: Arc<dyn registry::Names>,
    /// The builds this opening is at work on.
    building: Mutex<BTreeSet<RunId>>,
    /// Told of a build that the home's own trouble left unended.
    left: tokio::sync::Notify,
    /// The places of those whose archives are open.
    opening: Arc<Semaphore>,
    /// The entries a test lists, in place of the athanor's own rows.
    #[cfg(feature = "testkit")]
    listed: Option<testkit::Shelf>,
}

impl Core {
    fn new(
        sanctum: Arc<Sanctum>,
        builds: Arc<dyn BuildRunner>,
        quota: Arc<dyn Quota>,
        shipped: Vec<Shipped>,
    ) -> Self {
        let blobs = sanctum.store().blobs(quota);
        Self {
            sanctum,
            builds,
            blobs,
            shipped,
            names: Arc::new(registry::SystemNames),
            building: Mutex::default(),
            left: tokio::sync::Notify::new(),
            opening: Arc::new(Semaphore::new(OPENED_AT_ONCE)),
            #[cfg(feature = "testkit")]
            listed: None,
        }
    }

    fn store(&self) -> &Store {
        self.sanctum.store()
    }

    /// The version `entry` names in `rows`, or the refusal of one that is
    /// not there.
    fn held(&self, rows: &impl arca::ScopedRead, entry: &EntryRef) -> Result<rows::Held, Refusal> {
        #[cfg(feature = "testkit")]
        if let Some(shelf) = &self.listed {
            return shelf.held(entry).ok_or(rows::NOT_FOUND);
        }
        rows::find(rows, entry)?.ok_or(rows::NOT_FOUND)
    }

    /// The bytes some row of this crate's said it holds.
    async fn bytes(&self, blob: &BlobRef) -> Result<Vec<u8>, Refusal> {
        #[cfg(feature = "testkit")]
        if let Some(bytes) = self.listed.as_ref().and_then(|it| it.bytes(blob.digest)) {
            return Ok(bytes);
        }
        self.blobs.read(blob).await
    }

    /// Has `looks` have the archive that `blob` is, where that keeps no thread
    /// from anyone who waits. Whoever asked may be gone before it is done: its
    /// place is given back with it and not before.
    async fn opens<T: Send + 'static>(
        &self,
        blob: &BlobRef,
        looks: impl FnOnce(&[u8]) -> Result<T, Refusal> + Send + 'static,
    ) -> Result<T, Refusal> {
        let held = self.opening.clone().acquire_owned().await;
        let held = held.map_err(|_| NOT_OPENED)?;
        let archive = self.bytes(blob).await?;
        let (answers, answered) = oneshot::channel();
        let work = move || {
            let looked = looks(&archive);
            drop((archive, held));
            drop(answers.send(looked));
        };
        let tasks = self.sanctum.tasks();
        tasks.computes("compendium.opens", Box::new(work));
        answered.await.map_err(|_| NOT_OPENED)?
    }

    /// Charges `payer` for `bytes`, or refuses what there is no room for,
    /// before they are put anywhere. Let go of, it costs nobody anything.
    async fn fits(&self, payer: AthanorId, bytes: Vec<u8>) -> Result<Fits, Refusal> {
        let charge = self.blobs.charge(payer, bytes.len() as u64).await?;
        Ok(Fits { bytes, charge })
    }

    /// The same of `version`, which is from where `provenance` says, with what
    /// its row keeps beside its artifact.
    async fn fits_version(
        &self,
        payer: AthanorId,
        version: &Version,
        provenance: Provenance,
    ) -> Result<(Fits, Keep), Refusal> {
        let (charge, keep) = Keep::of(&self.blobs, payer, version, provenance).await?;
        let bytes = version.artifact.clone();
        Ok((Fits { bytes, charge }, keep))
    }

    /// Puts what there is room for where a row of `scope` can take it.
    async fn put(&self, scope: ScopeId, fits: Fits) -> Result<Put, Refusal> {
        let Fits { bytes, charge } = fits;
        let staged = self.blobs.stage(scope, &charge, bytes).await?;
        Ok((staged, charge))
    }

    /// Puts `bytes` where a row of `scope` can take them, at the cost of
    /// `payer`.
    async fn stage(
        &self,
        scope: ScopeId,
        payer: AthanorId,
        bytes: Vec<u8>,
    ) -> Result<Put, Refusal> {
        self.put(scope, self.fits(payer, bytes).await?).await
    }

    /// The same of `version`, for its row to be stored.
    async fn stage_version(
        &self,
        athanor: AthanorId,
        version: &Version,
        provenance: Provenance,
    ) -> Result<(Put, Keep), Refusal> {
        let (fits, keep) = self.fits_version(athanor, version, provenance).await?;
        Ok((self.put(ScopeId::Athanor(athanor), fits).await?, keep))
    }
}

/// Bytes there is room for, and nothing holds yet.
struct Fits {
    bytes: Vec<u8>,
    charge: Charge,
}

/// Bytes that a row can take, and what they cost.
type Put = (StagedBlob, Charge);

pub struct Compendium {
    core: Arc<Core>,
}

impl Compendium {
    /// `shipped` is what every athanor made from here on is filled with, and
    /// what those there are follow.
    pub fn new(
        sanctum: Arc<Sanctum>,
        builds: Arc<dyn BuildRunner>,
        quota: Arc<dyn Quota>,
        shipped: Vec<Shipped>,
    ) -> Self {
        Self::of(Core::new(sanctum, builds, quota, shipped))
    }

    pub(crate) fn of(core: Core) -> Self {
        Self {
            core: Arc::new(core),
        }
    }

    pub fn entries(&self) -> Entries {
        Entries::new(self.core.clone())
    }

    pub fn builds(&self) -> Builds {
        Builds::new(self.core.clone())
    }

    /// The source trees a person edits, which a build order is of.
    pub fn sources(&self) -> Sources {
        Sources::new(self.core.clone())
    }

    pub fn registries(&self) -> Registries {
        Registries::new(self.core.clone())
    }

    /// Loading the entries a release ships into an athanor.
    pub fn seed(&self) -> Seed {
        Seed::new(self.core.clone())
    }

    /// Settles what the last opening left undone. It runs before the Gate
    /// opens. A build it was running is gone on with by `start`, since
    /// whoever ordered it may have to be let in for that.
    pub fn settle(&self) -> BoxFuture<'_, Result<(), Refusal>> {
        Box::pin(async { Ok(()) })
    }

    /// Starts what Compendium does by itself: it gives each athanor what the
    /// release ships, deletes what an erased one left, and goes on with every
    /// build that was left unended, by the last opening or in this one.
    pub fn start(&self) {
        seed::Fill::start(&self.core);
        self.core.sanctum.consumes(purge::Purge::new(&self.core));
        self.builds().start();
    }
}
