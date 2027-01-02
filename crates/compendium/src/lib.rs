// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What an entry is, which versions an athanor holds and how each was made.
//!
//! Compendium parses what strangers wrote and runs none of it. It opens no
//! connection and holds no credential: a registry is asked through
//! Sanctum's `Custody`, or by whoever stands behind `OutwardHttp` where it is
//! asked without a credential, and a build is run by whoever stands behind
//! `BuildRunner`.
#![forbid(unsafe_code)]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("compendium's `testkit` feature is for tests: a release build must not enable it");

mod activation;
mod asking;
mod builds;
mod bundle;
mod component;
mod defaults;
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
mod started;
mod tables;
#[cfg(feature = "testkit")]
pub mod testkit;
mod version;

use std::collections::BTreeSet;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use arca::{BlobRef, Blobs, Charge, Quota, StagedBlob, Store};
use prima::task::BoxFuture;
use prima::{AthanorId, Class, EntryRef, Reason, Refusal, RunId, ScopeId};
use sanctum::{Admitted, OutwardHttp, Sanctum};
use tokio::sync::{OwnedSemaphorePermit, Semaphore, oneshot};

use keep::Keep;
use version::Version;

pub use activation::Follows;
pub use asking::Acted;
pub use builds::{
    BuildOrder, BuildOutput, BuildRefusal, BuildRunner, BuildState, BuildView, Builds, Library,
    Output, Plan, Toolchain,
};
pub use defaults::Moved;
pub use entries::{Activation, Began, Entries, EntryView, Forked, Runnable};
pub use events::{
    BUILD_ENDED, BuildEnded, ENTRY_ACTIVATED, ENTRY_DEACTIVATED, ENTRY_PUBLISHED, ENTRY_REMOVED,
    EntryActivated, EntryDeactivated, EntryRemoved,
};
pub use manifest::{MANIFEST, MAX_MANIFEST_BYTES, Manifest, Need, Storage};
pub use registry::{Published, Pulled, Registries, Released};
pub use scroll::{ActiveScroll, ScrollFile};
pub use seed::{Filling, SHIPPED, Seed, Shipped};
pub use sources::{SourceWritten, Sources};
pub use started::{DELIVERY_ARGUMENT, Start, content, described, is_used, start, takes_delivery};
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

/// How many go through what an entry is at once: an archive that is opened, a
/// component that is checked. Each is held whole meanwhile.
const COMPUTED_AT_ONCE: usize = 2;
/// How many pulls have what a registry sends of a version at once, up to
/// 32 MiB each: as it comes, as it waits to be gone through, and until it was.
/// A registry that is slow holds up other pulls alone.
const TAKEN_AT_ONCE: usize = 4;

/// The home closes, and takes up nothing more of the kind.
const NOT_COMPUTED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("home_closing"),
    "This CYFR is shutting down. Try again once it is back.",
);

/// What every part of Compendium works with.
pub(crate) struct Core {
    sanctum: Arc<Sanctum>,
    builds: Arc<dyn BuildRunner>,
    blobs: Blobs,
    /// What every athanor is filled with as it is made, and follows after.
    shipped: Vec<Shipped>,
    names: Arc<dyn registry::Names>,
    /// What asks a registry that takes no credential.
    outward: Arc<dyn OutwardHttp>,
    /// What each person has open at registries.
    pulls: registry::Pulls,
    /// The builds this opening is at work on.
    building: Mutex<BTreeSet<RunId>>,
    /// The places of those who go through what an entry is.
    computing: Arc<Semaphore>,
    /// The places of those who take a version from a registry.
    taking: Arc<Semaphore>,
    /// Told of a build that the home's own trouble left unended.
    left: tokio::sync::Notify,
    /// The entries a test lists, in place of the athanor's own rows.
    #[cfg(feature = "testkit")]
    listed: Option<testkit::Shelf>,
}

impl Core {
    fn new(
        sanctum: Arc<Sanctum>,
        builds: Arc<dyn BuildRunner>,
        outward: Arc<dyn OutwardHttp>,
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
            outward,
            pulls: registry::Pulls::default(),
            building: Mutex::default(),
            computing: Arc::new(Semaphore::new(COMPUTED_AT_ONCE)),
            taking: Arc::new(Semaphore::new(TAKEN_AT_ONCE)),
            left: tokio::sync::Notify::new(),
            #[cfg(feature = "testkit")]
            listed: None,
        }
    }

    fn store(&self) -> &Store {
        self.sanctum.store()
    }

    /// The version `entry` names in `rows` (`rows::held`), or in a test the one
    /// it lists.
    fn held(&self, rows: &impl arca::ScopedRead, entry: &EntryRef) -> Result<rows::Held, Refusal> {
        #[cfg(feature = "testkit")]
        if let Some(shelf) = &self.listed {
            return shelf.held(entry).ok_or(rows::NOT_FOUND);
        }
        rows::held(rows, entry)
    }

    /// The same for `call`, whose caller has read what that version was written
    /// from. One that is refused is told of what there is of the entry: that it
    /// has no such version, or is switched off.
    fn held_for<O: prima::Operation>(
        &self,
        call: &Admitted<O>,
        rows: &impl arca::ScopedRead,
        entry: &EntryRef,
    ) -> Result<rows::Held, Refusal> {
        let held = self.held(rows, entry);
        match &held {
            Ok(held) => asking::has_read(call, &held.drew_on),
            Err(_) => asking::has_read(call, &entries::drew_on(rows, entry)?),
        }
        held
    }

    /// The source of `entry` for `call`, whose caller has read what that was written
    /// from, as of a version (`held_for`): one that there is none of is told so of
    /// what there is of the entry.
    fn source_for<O: prima::Operation>(
        &self,
        call: &Admitted<O>,
        rows: &impl arca::ScopedRead,
        entry: &EntryRef,
    ) -> Result<sources::Tree, Refusal> {
        let tree = sources::needed(rows, entry);
        match &tree {
            Ok(tree) => asking::has_read(call, &tree.drew_on),
            Err(_) => asking::has_read(call, &entries::drew_on(rows, entry)?),
        }
        tree
    }

    /// What the person of `rows` changed of the defaults of `entry`, which is
    /// of every version of it.
    fn changes(
        &self,
        rows: &impl arca::ScopedRead,
        entry: &EntryRef,
    ) -> Result<Option<rows::Changes>, Refusal> {
        #[cfg(feature = "testkit")]
        if self.listed.is_some() {
            return Ok(None);
        }
        let active = rows::activated(rows, entry)?;
        Ok(rows::last(rows, entry, active.as_ref())?.changes)
    }

    /// The bytes some row of this crate's said it holds.
    async fn bytes(&self, blob: &BlobRef) -> Result<Vec<u8>, Refusal> {
        #[cfg(feature = "testkit")]
        if let Some(bytes) = self.listed.as_ref().and_then(|it| it.bytes(blob.digest)) {
            return Ok(bytes);
        }
        self.blobs.read(blob).await
    }

    /// Does `work` where it keeps no thread from anyone who waits. Whoever
    /// asked may be gone before it is done: its place is given back with it and
    /// not before.
    async fn computes<T: Send + 'static>(
        &self,
        work: impl FnOnce() -> Result<T, Refusal> + Send + 'static,
    ) -> Result<T, Refusal> {
        self.computes_in(place(&self.computing).await?, work).await
    }

    /// Has `looks` have the archive that `blob` is, as `computes` does its work.
    /// No more of them are held than are gone through.
    async fn opens<T: Send + 'static>(
        &self,
        blob: &BlobRef,
        looks: impl FnOnce(Vec<u8>) -> Result<T, Refusal> + Send + 'static,
    ) -> Result<T, Refusal> {
        self.opens_both(blob, None, |archive, _| looks(archive))
            .await
    }

    /// The same of two that are gone through together, where there is another:
    /// neither is held by whoever waits for a place.
    async fn opens_both<T: Send + 'static>(
        &self,
        blob: &BlobRef,
        other: Option<&BlobRef>,
        looks: impl FnOnce(Vec<u8>, Option<Vec<u8>>) -> Result<T, Refusal> + Send + 'static,
    ) -> Result<T, Refusal> {
        let place = place(&self.computing).await?;
        let archive = self.bytes(blob).await?;
        let other = match other {
            Some(other) => Some(self.bytes(other).await?),
            None => None,
        };
        self.computes_in(place, move || looks(archive, other)).await
    }

    /// A place to take what a registry sends of a version, which is kept until
    /// that was gone through.
    async fn takes(&self) -> Result<OwnedSemaphorePermit, Refusal> {
        place(&self.taking).await
    }

    async fn computes_in<T: Send + 'static>(
        &self,
        place: OwnedSemaphorePermit,
        work: impl FnOnce() -> Result<T, Refusal> + Send + 'static,
    ) -> Result<T, Refusal> {
        let (answers, answered) = oneshot::channel();
        let computes = move || {
            let came = work();
            drop(place);
            drop(answers.send(came));
        };
        let tasks = self.sanctum.tasks();
        tasks.computes("compendium.entry", Box::new(computes));
        answered.await.map_err(|_| NOT_COMPUTED)?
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

async fn place(of: &Arc<Semaphore>) -> Result<OwnedSemaphorePermit, Refusal> {
    let place = of.clone().acquire_owned().await;
    place.map_err(|_| NOT_COMPUTED)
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
        outward: Arc<dyn OutwardHttp>,
        quota: Arc<dyn Quota>,
        shipped: Vec<Shipped>,
    ) -> Self {
        Self::of(Core::new(sanctum, builds, outward, quota, shipped))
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
