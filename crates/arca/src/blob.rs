// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Bytes stored by what they hash to, within one scope.
//!
//! They come in three steps: their payer is charged for them, they are
//! staged, and a transaction publishes them with the row that refers to
//! them. That row is of a table its domain declared in `blobs { … }`, with a
//! column of the digest and one of its holder, both as text. Whatever is let go of, or was never published,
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

use std::collections::{HashMap, HashSet};
use std::io::ErrorKind;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use prima::digest::Digest;
use prima::task::BoxFuture;
use prima::{Activation, AthanorId, Class, Reason, Refusal, ScopeId};

use crate::engine::Engine;
use crate::error::StoreError;
use crate::objects::{Object, Objects};
use crate::storage::{StorageAllowance, StorageCeiling};
use crate::store::{Lane, OpeningId, Store};

/// How much one person may store. Sanctum supplies the policy, and Arca reads
/// it and adds up what the person stores in the transaction that charges them.
pub trait Quota: Send + Sync {
    fn ceiling(&self, payer: AthanorId) -> BoxFuture<'_, Result<StorageCeiling, Refusal>>;
}

/// What this opening knows of bytes and no row says.
pub(crate) struct Depot {
    pub(crate) objects: Objects,
    opening: OpeningId,
    activation: Activation,
    /// Every staging that somebody still has.
    stagings: Mutex<HashSet<String>>,
    owed: Mutex<Owed>,
    made: AtomicU64,
}

/// What was charged and is not there yet.
#[derive(Default)]
struct Owed {
    /// Of each payer: what no row of theirs says.
    by_payer: HashMap<AthanorId, u64>,
    /// Of the disk: what is yet to be written.
    unwritten: u64,
}

fn lock<T>(held: &Mutex<T>) -> MutexGuard<'_, T> {
    // Nothing panics while it holds one of these.
    held.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Depot {
    pub(crate) fn new(objects: Objects, opening: OpeningId, activation: Activation) -> Self {
        Self {
            objects,
            opening,
            activation,
            stagings: Mutex::default(),
            owed: Mutex::default(),
            made: AtomicU64::new(0),
        }
    }

    /// How many bytes were charged and are still to be written.
    #[cfg(all(test, feature = "testkit"))]
    pub(crate) fn unwritten(&self) -> u64 {
        lock(&self.owed).unwritten
    }

    /// The stagings somebody has.
    pub(crate) fn stagings(&self) -> Vec<String> {
        lock(&self.stagings).iter().cloned().collect()
    }

    pub(crate) fn promised(&self, payer: AthanorId) -> u64 {
        lock(&self.owed).by_payer.get(&payer).copied().unwrap_or(0)
    }

    /// Charges `payer` for `bytes` if they are no more than `room`, beside
    /// all they were charged for before, and the disk has `free` for them,
    /// beside all it was promised for. Whoever has the charge has both, and
    /// both are given back with it: wherever it goes, and if it goes nowhere.
    pub(crate) fn charge(
        self: &Arc<Self>,
        payer: AthanorId,
        bytes: u64,
        room: u64,
        free: u64,
    ) -> Result<Charge, Unmet> {
        let mut owed = lock(&self.owed);
        let theirs = owed.by_payer.get(&payer).copied().unwrap_or(0);
        let theirs = theirs.checked_add(bytes).filter(|all| *all <= room);
        let theirs = theirs.ok_or(Unmet::Quota)?;
        let all = owed.unwritten.checked_add(bytes);
        owed.unwritten = all.filter(|all| *all <= free).ok_or(Unmet::Disk)?;
        owed.by_payer.insert(payer, theirs);
        drop(owed);
        Ok(Charge::of(self.clone(), payer, bytes))
    }

    /// A row of `payer`'s says it now, or none ever will.
    fn settled(&self, payer: AthanorId, bytes: u64) {
        let owed = &mut *lock(&self.owed);
        if let Some(left) = owed.by_payer.get_mut(&payer) {
            *left = left.saturating_sub(bytes);
            if *left == 0 {
                owed.by_payer.remove(&payer);
            }
        }
    }

    /// The disk has them now, or never will.
    fn written(&self, bytes: u64) {
        let owed = &mut *lock(&self.owed);
        owed.unwritten = owed.unwritten.saturating_sub(bytes);
    }
}

/// What there is too little of for a charge.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Unmet {
    Quota,
    Disk,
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
        self.depot.settled(self.payer, left);
        self.depot.written(left);
    }
}

/// Room its payer was charged before the first byte came, in what they may
/// store and on the disk. One covers every copy a move holds at once, so the
/// second cannot fail half way: each copy that is staged draws on it, and
/// `part` gives each its own to be published with. What nobody drew is given
/// back once it is gone. It is good in the opening that made it and in no
/// other, which has counted none of it.
#[must_use]
pub struct Charge {
    tab: Arc<Tab>,
    bytes: u64,
}

impl std::fmt::Debug for Charge {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "a charge of {} bytes", self.bytes)
    }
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

    pub(crate) fn opening(&self) -> OpeningId {
        self.tab.depot.opening
    }

    /// Takes `bytes` of what was not drawn yet into a charge of their own.
    /// Nobody is asked: they were charged with the rest.
    pub fn part(&mut self, bytes: u64) -> Result<Self, Refusal> {
        self.take(bytes)?;
        self.bytes -= bytes;
        Ok(Self::of(self.tab.depot.clone(), self.tab.payer, bytes))
    }

    fn take(&self, bytes: u64) -> Result<(), Refusal> {
        let mut left = lock(&self.tab.left);
        *left = left.checked_sub(bytes).ok_or(UNCHARGED)?;
        Ok(())
    }

    fn draw(&self, bytes: u64) -> Result<Arc<Drawn>, Refusal> {
        self.take(bytes)?;
        Ok(Arc::new(Drawn {
            tab: self.tab.clone(),
            bytes,
            stored: AtomicBool::new(false),
        }))
    }
}

/// What one copy drew. It goes back unless a row says it. The disk's part of
/// it is held for as long as anyone has this.
struct Drawn {
    tab: Arc<Tab>,
    bytes: u64,
    stored: AtomicBool,
}

impl Drawn {
    /// The row says it now, and the charge does not any more.
    fn stored(&self) {
        self.stored.store(true, Ordering::SeqCst);
        self.tab.depot.settled(self.tab.payer, self.bytes);
    }
}

impl Drop for Drawn {
    fn drop(&mut self) {
        if self.stored.load(Ordering::SeqCst) {
            self.tab.depot.written(self.bytes);
        } else {
            *lock(&self.tab.left) += self.bytes;
        }
    }
}

/// What keeps some bytes: a message, a file, an entry's version. It is told
/// from every other of its scope by its text, which the row that refers to
/// the bytes has in the column its domain declared for it.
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
    fn begin(depot: Arc<Depot>) -> Self {
        let number = depot.made.fetch_add(1, Ordering::Relaxed);
        let name = format!("{STAGING}{}.{number}", depot.activation);
        lock(&depot.stagings).insert(name.clone());
        Self { depot, name }
    }

    /// What its bytes are called while they are written.
    fn file(&self) -> &str {
        &self.name[STAGING.len()..]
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

/// What was staged was not charged for: not as much, not by this opening, or
/// not to whoever pays in that scope. Whoever moves bytes charges for all of
/// them first.
const UNCHARGED: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("storage_not_charged"),
    prima::FAULT,
);

pub(crate) const OVER_QUOTA: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("storage_quota_reached"),
    "Your storage here is full. Delete files you don't need, or ask an administrator for more \
     room. Then try again.",
);

const NOT_THERE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("blob_not_found"),
    "This is no longer stored.",
);

const NO_PIECE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("blob_piece_unknown"),
    "That is past the end of what is stored.",
);

/// Its bytes are there, and no row says what their pieces hash to: they were
/// stored before any did, and nobody has held the same ones since.
const NOT_IN_PIECES: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("blob_not_in_pieces"),
    "This can only be read whole, not in pieces.",
);

const UNREADABLE: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("store_unavailable"),
    "This CYFR couldn't read that right now. Try again in a moment.",
);

fn read_refusal(why: StoreError) -> Refusal {
    match why {
        StoreError::Unavailable => UNREADABLE,
        other => other.into(),
    }
}

/// How many bytes one piece of a blob is. The last is what is left.
pub const PIECE_BYTES: usize = 131_072;

/// What each piece of `bytes` hashes to, one after another.
fn pieces(bytes: &[u8]) -> Vec<u8> {
    let pieces = bytes.chunks(PIECE_BYTES);
    pieces
        .flat_map(|piece| *Digest::of(piece).as_bytes())
        .collect()
}

/// Staging and reading bytes, outside any transaction.
#[derive(Clone)]
pub struct Blobs {
    pub(crate) store: Store,
    pub(crate) quota: Arc<dyn Quota>,
}

impl Blobs {
    /// Prepares the payer's quota policy. The writer reads their ceiling and
    /// checks their usage when it applies the change.
    pub async fn allowance(&self, payer: AthanorId) -> Result<StorageAllowance, Refusal> {
        let ceiling = self.quota.ceiling(payer).await?;
        Ok(StorageAllowance::new(self.store.opening(), payer, ceiling))
    }

    /// Charges `payer` for `bytes`, or refuses before any arrives. What they
    /// store and what they were charged for besides both count, and so does
    /// what the disk has free and was promised for.
    pub async fn charge(&self, payer: AthanorId, bytes: u64) -> Result<Charge, Refusal> {
        let allowance = self.allowance(payer).await?;
        // The writer adds it up, so that two that come at once are one after
        // the other, and each sees the other's. What it answers with is the
        // charge itself: whoever stopped waiting has it given back.
        let charge = move |engine: &Engine| engine.charge(payer, bytes, &allowance);
        let charged = self.store.ask::<_, StoreError>(Lane::Normal, false, charge);
        Ok(charged.await?)
    }

    /// Writes `bytes` in `scope`, to be published by a transaction of this
    /// opening. They are on the disk once it answers. In an athanor, its own
    /// person pays.
    ///
    /// It goes on though nobody waits for it any more. What it staged then
    /// is nobody's, and is collected.
    pub async fn stage(
        &self,
        scope: ScopeId,
        charge: &Charge,
        bytes: Vec<u8>,
    ) -> Result<StagedBlob, Refusal> {
        let pays = match scope {
            ScopeId::Athanor(own) => own == charge.payer(),
            ScopeId::Shared(_) => true,
        };
        if charge.opening() != self.store.opening() || !pays {
            return Err(UNCHARGED);
        }
        let drawn = charge.draw(bytes.len() as u64)?;
        let stage = move |store: &Store| stage(store, scope, drawn, &bytes);
        Ok(self.store.send(stage).await?)
    }

    /// The bytes of a blob that was published and that somebody still holds.
    /// They are held to its digest: ones the disk changed are not given out.
    pub async fn read(&self, blob: &BlobRef) -> Result<Vec<u8>, Refusal> {
        let blob = *blob;
        let found = self.store.handle(move |store: &Store| read(store, &blob));
        found.await.map_err(read_refusal)?.ok_or(NOT_THERE)
    }

    /// The piece `index` of a blob that was published and that somebody still
    /// holds, `PIECE_BYTES` long or what is left. It is held to its own hash,
    /// and nothing else of the blob is read. One that was stored before pieces
    /// were listed is refused as `blob_not_in_pieces`, and never read whole
    /// in their place.
    pub async fn piece(&self, blob: &BlobRef, index: u32) -> Result<Vec<u8>, Refusal> {
        let object = (blob.scope, blob.digest);
        let found = self
            .store
            .handle(move |store: &Store| piece(store, &object, index));
        match found.await.map_err(read_refusal)? {
            Piece::Read(bytes) => Ok(bytes),
            Piece::PastTheEnd => Err(NO_PIECE),
            Piece::Unlisted => Err(NOT_IN_PIECES),
            Piece::NotThere => Err(NOT_THERE),
        }
    }
}

/// What asking for one piece comes to.
enum Piece {
    Read(Vec<u8>),
    PastTheEnd,
    Unlisted,
    NotThere,
}

fn stage(
    store: &Store,
    scope: ScopeId,
    drawn: Arc<Drawn>,
    bytes: &[u8],
) -> Result<StagedBlob, StoreError> {
    let (size, payer) = (drawn.bytes, drawn.tab.payer);
    let blob = BlobRef {
        scope,
        digest: Digest::of(bytes),
        size,
    };
    let pieces = pieces(bytes);
    let depot = store.depot();
    let staging = Staging::begin(depot.clone());
    let (name, stores) = (staging.name.clone(), drawn.clone());
    // Its row is there before its bytes are, so that nobody takes them for
    // bytes that nobody holds.
    store.ask_now(false, move |engine| {
        engine.staged(&blob, &pieces, &name, payer, move || stores.stored())
    })?;
    let object = (scope, blob.digest);
    let put = depot.objects.put(&object, staging.file(), bytes);
    drop(drawn);
    put.map_err(|_| StoreError::Unavailable)?;
    // Where the home is kept in object storage as well they are there too,
    // before any transaction can publish them.
    if let Some(replica) = &store.0.replica {
        replica.keeps(&object, bytes)?;
    }
    Ok(StagedBlob {
        blob,
        payer,
        opening: store.opening(),
        staging,
    })
}

/// Whether somebody holds `object` still.
fn is_held(store: &Store, object: Object) -> Result<bool, StoreError> {
    store.ask_now(true, move |engine| engine.is_live(&object))
}

fn piece(store: &Store, object: &Object, index: u32) -> Result<Piece, StoreError> {
    let of = *object;
    let listed = store.ask_now(true, move |engine| engine.listed(&of, index))?;
    let Some(listed) = listed else {
        return Ok(Piece::NotThere);
    };
    let from = u64::from(index) * PIECE_BYTES as u64;
    let left = listed.size.saturating_sub(from);
    if left == 0 {
        return Ok(Piece::PastTheEnd);
    }
    if !listed.in_pieces {
        return Ok(Piece::Unlisted);
    }
    let length = usize::try_from(left).map_or(PIECE_BYTES, |left| left.min(PIECE_BYTES));
    let corrupt = StoreError::Corrupt { statement: "blobs" };
    match store.depot().objects.part(object, from, length) {
        Ok(bytes) if Some(*Digest::of(&bytes).as_bytes()) == listed.hash => Ok(Piece::Read(bytes)),
        Ok(_) => Err(corrupt),
        Err(why) => match why.kind() {
            // It may have been let go of meanwhile, and then it is not
            // missing.
            ErrorKind::NotFound if !is_held(store, of)? => Ok(Piece::NotThere),
            ErrorKind::NotFound | ErrorKind::UnexpectedEof => Err(corrupt),
            _ => Err(StoreError::Unavailable),
        },
    }
}

fn read(store: &Store, blob: &BlobRef) -> Result<Option<Vec<u8>>, StoreError> {
    let object = (blob.scope, blob.digest);
    let held = || is_held(store, object);
    if !held()? {
        return Ok(None);
    }
    let corrupt = StoreError::Corrupt { statement: "blobs" };
    match store.depot().objects.get(&object) {
        Ok(bytes) if Digest::of(&bytes) == blob.digest => Ok(Some(bytes)),
        Ok(_) => Err(corrupt),
        // It may have been let go of meanwhile, and then it is not missing.
        Err(why) if why.kind() == ErrorKind::NotFound => {
            if held()? {
                Err(corrupt)
            } else {
                Ok(None)
            }
        }
        Err(_) => Err(StoreError::Unavailable),
    }
}
