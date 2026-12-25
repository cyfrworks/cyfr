// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Bytes stored by what they hash to, within one scope.
//!
//! They come in three steps: their payer is charged for them, they are
//! staged, and a transaction publishes them with the row that refers to
//! them. That row is of a column its domain declared in `blobs { … }`, and
//! holds the digest as text. Whatever is let go of, or was never published,
//! is deleted by `Store::collect`.
//!
//! A charge is made by `Blobs::charge` alone, and published with once:
//!
//! ```
//! # use arca::{Charge, HolderId, ScopedTx, StagedBlob, StoreError};
//! fn publish(rows: &impl ScopedTx, staged: StagedBlob, by: HolderId, charge: Charge) {
//!     let _ = rows.publish_blob(staged, by, charge);
//! }
//! ```
//!
//! ```compile_fail,E0382
//! # use arca::{Charge, HolderId, ScopedTx, StagedBlob, StoreError};
//! fn twice(rows: &impl ScopedTx, staged: [StagedBlob; 2], by: HolderId, charge: Charge) {
//!     let [one, two] = staged;
//!     let _ = rows.publish_blob(one, by.clone(), charge);
//!     let _ = rows.publish_blob(two, by, charge);
//! }
//! ```
//!
//! ```compile_fail,E0451
//! # use arca::Charge;
//! fn more(charge: Charge) -> Charge {
//!     Charge { bytes: u64::MAX, ..charge }
//! }
//! ```

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use prima::digest::Digest;
use prima::limits::CapacityCeiling;
use prima::task::BoxFuture;
use prima::{Activation, AthanorId, Class, Reason, Refusal, ScopeId};

use crate::engine::Engine;
use crate::error::StoreError;
use crate::objects::Objects;
use crate::store::{Lane, OpeningId, Store};

/// How much one person may store. Sanctum answers it, and Arca adds up what
/// they already do.
pub trait Quota: Send + Sync {
    fn ceiling(&self, payer: AthanorId) -> BoxFuture<'_, Result<CapacityCeiling, Refusal>>;
}

/// What this opening knows of bytes and no row says.
pub(crate) struct Depot {
    pub(crate) objects: Objects,
    activation: Activation,
    /// Every staging that somebody still has, and how many of its bytes are
    /// yet to be written.
    stagings: Mutex<HashMap<String, u64>>,
    /// What each payer was promised and has not stored.
    promised: Mutex<HashMap<AthanorId, u64>>,
    made: AtomicU64,
}

fn lock<T>(held: &Mutex<T>) -> MutexGuard<'_, T> {
    // Nothing panics while it holds one of these.
    held.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Depot {
    pub(crate) fn new(objects: Objects, activation: Activation) -> Self {
        Self {
            objects,
            activation,
            stagings: Mutex::default(),
            promised: Mutex::default(),
            made: AtomicU64::new(0),
        }
    }

    /// How many bytes are still to be written, of every staging.
    pub(crate) fn unwritten(&self) -> u64 {
        let stagings = lock(&self.stagings);
        stagings.values().fold(0, |sum, it| sum.saturating_add(*it))
    }

    /// The stagings somebody has.
    pub(crate) fn stagings(&self) -> Vec<String> {
        lock(&self.stagings).keys().cloned().collect()
    }

    /// Promises `payer` this many bytes if `room` is left for them, beside
    /// all they were promised before.
    pub(crate) fn promise(&self, payer: AthanorId, bytes: u64, room: u64) -> bool {
        let mut promised = lock(&self.promised);
        let so_far = promised.get(&payer).copied().unwrap_or(0);
        match so_far.checked_add(bytes) {
            Some(all) if all <= room => {
                promised.insert(payer, all);
                true
            }
            _ => false,
        }
    }

    fn unpromise(&self, payer: AthanorId, bytes: u64) {
        let mut promised = lock(&self.promised);
        if let Some(left) = promised.get_mut(&payer) {
            *left = left.saturating_sub(bytes);
            if *left == 0 {
                promised.remove(&payer);
            }
        }
    }
}

/// One charge, as those who draw on it share it.
struct Tab {
    depot: Arc<Depot>,
    payer: AthanorId,
    /// What was not drawn yet.
    left: Mutex<u64>,
}

impl Drop for Tab {
    fn drop(&mut self) {
        let left = *lock(&self.left);
        self.depot.unpromise(self.payer, left);
    }
}

/// Room its payer was charged before the first byte came. One covers every
/// copy a move holds at once, so the second cannot fail half way: each copy
/// that is staged draws on it, and `part` gives each its own to be published
/// with. What nobody drew is the payer's again once it is gone.
#[must_use]
pub struct Charge {
    tab: Arc<Tab>,
    bytes: u64,
}

impl Charge {
    fn of(depot: Arc<Depot>, payer: AthanorId, bytes: u64) -> Self {
        let left = Mutex::new(bytes);
        let tab = Arc::new(Tab { depot, payer, left });
        Self { tab, bytes }
    }

    pub fn payer(&self) -> AthanorId {
        self.tab.payer
    }

    /// What it was made for, drawn or not.
    pub fn bytes(&self) -> u64 {
        self.bytes
    }

    /// Takes `bytes` of what was not drawn yet into a charge of their own.
    /// Nobody is asked: they were charged with the rest.
    pub fn part(&mut self, bytes: u64) -> Result<Self, Refusal> {
        let mut drawn = self.draw(bytes)?;
        self.bytes -= bytes;
        drawn.bytes = 0;
        Ok(Self::of(self.tab.depot.clone(), self.tab.payer, bytes))
    }

    fn draw(&self, bytes: u64) -> Result<Drawn, Refusal> {
        let mut left = lock(&self.tab.left);
        *left = left.checked_sub(bytes).ok_or(UNCHARGED)?;
        drop(left);
        let tab = self.tab.clone();
        Ok(Drawn { tab, bytes })
    }
}

/// What one copy drew. It goes back unless its row is there.
pub(crate) struct Drawn {
    tab: Arc<Tab>,
    bytes: u64,
}

impl Drawn {
    /// The row says it now, and the promise does not any more.
    fn stored(mut self) {
        let bytes = std::mem::take(&mut self.bytes);
        self.tab.depot.unpromise(self.tab.payer, bytes);
    }
}

impl Drop for Drawn {
    fn drop(&mut self) {
        *lock(&self.tab.left) += self.bytes;
    }
}

/// What keeps some bytes: a message, a file, an entry's version. It is told
/// from every other of its scope by its text.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct HolderId(pub String);

/// The name a staging has while it holds its own bytes. No domain's holder
/// begins so.
pub(crate) const STAGING: &str = "staged:";

/// A staging somebody has. Once nobody does, `Store::collect` may let go of
/// what it was for.
pub(crate) struct Staging {
    depot: Arc<Depot>,
    pub(crate) name: String,
}

impl Staging {
    pub(crate) fn begin(depot: Arc<Depot>, bytes: u64) -> Self {
        let number = depot.made.fetch_add(1, Ordering::Relaxed);
        let name = format!("{STAGING}{}.{number}", depot.activation);
        lock(&depot.stagings).insert(name.clone(), bytes);
        Self { depot, name }
    }

    /// What its bytes are called while they are written.
    fn file(&self) -> &str {
        &self.name[STAGING.len()..]
    }

    /// Its bytes are on the disk, or will not be.
    pub(crate) fn written(&self) {
        if let Some(left) = lock(&self.depot.stagings).get_mut(&self.name) {
            *left = 0;
        }
    }
}

impl Drop for Staging {
    fn drop(&mut self) {
        lock(&self.depot.stagings).remove(&self.name);
    }
}

/// Bytes on disk that no row holds yet. A transaction of the opening that
/// staged them publishes them.
#[must_use]
pub struct StagedBlob {
    blob: BlobRef,
    pub(crate) payer: AthanorId,
    pub(crate) opening: OpeningId,
    pub(crate) staging: Staging,
}

impl StagedBlob {
    pub fn blob(&self) -> BlobRef {
        self.blob
    }
}

/// Bytes a row holds.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct BlobRef {
    pub scope: ScopeId,
    pub digest: Digest,
    pub size: u64,
}

/// More was staged than was charged for. Whoever moves bytes charges for all
/// of them first.
const UNCHARGED: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("storage_not_charged"),
    "Something went wrong.",
);

const OVER_QUOTA: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("storage_quota_reached"),
    "There is no room left in this person's storage.",
);

const NOT_THERE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("blob_not_found"),
    "This is not stored any more.",
);

/// Staging and reading bytes, outside any transaction.
#[derive(Clone)]
pub struct Blobs {
    pub(crate) store: Store,
    pub(crate) quota: Arc<dyn Quota>,
}

impl Blobs {
    /// Charges `payer` for `bytes`, or refuses before any arrives. What they
    /// store and what they were charged for besides both count.
    pub async fn charge(&self, payer: AthanorId, bytes: u64) -> Result<Charge, Refusal> {
        let ceiling = self.quota.ceiling(payer).await?;
        let limit = match ceiling {
            CapacityCeiling::Unlimited => None,
            CapacityCeiling::At(0) => return Err(OVER_QUOTA),
            CapacityCeiling::At(limit) => Some(limit),
        };
        // The writer adds it up, so that two that come at once are one after
        // the other, and each sees the other's.
        let charge = move |engine: &Engine| {
            engine.takes(Lane::Normal)?;
            engine.promised(payer, bytes, limit)
        };
        let promised = self.store.ask::<_, StoreError>(Lane::Normal, false, charge);
        if promised.await? {
            Ok(Charge::of(self.store.depot().clone(), payer, bytes))
        } else {
            Err(OVER_QUOTA)
        }
    }

    /// Writes `bytes` in `scope`, to be published by a transaction of this
    /// opening. They are on the disk once it answers. Room is held for them
    /// first, so that two that fit only one at a time do not both begin.
    ///
    /// It goes on though nobody waits for it any more. What it staged then
    /// is nobody's, and is collected.
    pub async fn stage(
        &self,
        scope: ScopeId,
        charge: &Charge,
        bytes: Vec<u8>,
    ) -> Result<StagedBlob, Refusal> {
        let drawn = charge.draw(bytes.len() as u64)?;
        let stage = move |store: &Store| stage(store, scope, drawn, &bytes);
        Ok(self.store.handle(stage).await?)
    }

    /// The bytes of a blob somebody still holds. They are held to its
    /// digest: ones the disk changed are not given out.
    pub async fn read(&self, blob: &BlobRef) -> Result<Vec<u8>, Refusal> {
        let blob = *blob;
        let found = self.store.handle(move |store: &Store| read(store, &blob));
        found.await?.ok_or(NOT_THERE)
    }
}

fn stage(
    store: &Store,
    scope: ScopeId,
    drawn: Drawn,
    bytes: &[u8],
) -> Result<StagedBlob, StoreError> {
    let (size, payer) = (drawn.bytes, drawn.tab.payer);
    let blob = BlobRef {
        scope,
        digest: Digest::of(bytes),
        size,
    };
    let depot = store.depot();
    let staging = Staging::begin(depot.clone(), size);
    let name = staging.name.clone();
    // Its row is there before its bytes are, so that nobody takes them for
    // bytes that nobody holds.
    store.ask_now(false, move |engine| {
        engine.takes(Lane::Normal)?;
        engine.staged(&blob, &name, payer, move || drawn.stored())
    })?;
    let object = (scope, blob.digest);
    let put = depot.objects.put(&object, staging.file(), bytes);
    staging.written();
    store.ask_now(false, Engine::unhold)?;
    put.map_err(|_| StoreError::Unavailable)?;
    Ok(StagedBlob {
        blob,
        payer,
        opening: store.opening(),
        staging,
    })
}

fn read(store: &Store, blob: &BlobRef) -> Result<Option<Vec<u8>>, StoreError> {
    let object = (blob.scope, blob.digest);
    let held = || store.ask_now(true, move |engine| engine.holds(&object));
    if !held()? {
        return Ok(None);
    }
    let corrupt = StoreError::Corrupt { statement: "blobs" };
    match store.depot().objects.get(&object) {
        Ok(bytes) if Digest::of(&bytes) == blob.digest => Ok(Some(bytes)),
        Ok(_) => Err(corrupt),
        // It may have been let go of meanwhile, and then it is not missing.
        Err(why) if why.kind() == std::io::ErrorKind::NotFound => {
            if held()? {
                Err(corrupt)
            } else {
                Ok(None)
            }
        }
        Err(_) => Err(StoreError::Unavailable),
    }
}
