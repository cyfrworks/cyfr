// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Bytes stored by what they hash to, within one scope.

use prima::digest::Digest;
use prima::limits::CapacityCeiling;
use prima::task::BoxFuture;
use prima::{AthanorId, Refusal, ScopeId};

/// How much one person may store. Sanctum answers it, and Arca adds up what
/// they already do.
pub trait Quota: Send + Sync {
    fn ceiling(&self, payer: AthanorId) -> BoxFuture<'_, Result<CapacityCeiling, Refusal>>;
}

/// Room its payer was charged before the first byte came. One covers every
/// copy a move holds at once, so the second cannot fail half way.
#[must_use]
pub struct Charge {
    payer: AthanorId,
    bytes: u64,
}

impl Charge {
    pub fn payer(&self) -> AthanorId {
        self.payer
    }

    pub fn bytes(&self) -> u64 {
        self.bytes
    }
}

/// What keeps some bytes: a message, a file, an entry's version.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct HolderId(pub String);

/// Bytes on disk that no row holds yet. A transaction publishes them.
#[must_use]
pub struct StagedBlob {
    scope: ScopeId,
    digest: Digest,
    size: u64,
}

impl StagedBlob {
    pub fn blob(&self) -> BlobRef {
        BlobRef {
            scope: self.scope,
            digest: self.digest,
            size: self.size,
        }
    }
}

/// Bytes a row holds.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct BlobRef {
    pub scope: ScopeId,
    pub digest: Digest,
    pub size: u64,
}

/// Staging and reading bytes, outside any transaction.
#[derive(Clone)]
pub struct Blobs {
    pub(crate) quota: std::sync::Arc<dyn Quota>,
}

impl Blobs {
    /// Charges `payer` for `bytes`, or refuses before any arrives.
    pub async fn charge(&self, payer: AthanorId, bytes: u64) -> Result<Charge, Refusal> {
        match self.quota.ceiling(payer).await? {
            CapacityCeiling::Unlimited => Ok(Charge { payer, bytes }),
            CapacityCeiling::At(_) => todo!("adds up what the payer stores"),
        }
    }

    /// Writes `bytes` in `scope`, to be published by a transaction of this
    /// opening.
    pub async fn stage(
        &self,
        _scope: ScopeId,
        _charge: &Charge,
        _bytes: Vec<u8>,
    ) -> Result<StagedBlob, Refusal> {
        todo!()
    }

    pub async fn read(&self, _blob: &BlobRef) -> Result<Vec<u8>, Refusal> {
        todo!()
    }
}
