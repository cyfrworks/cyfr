// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a version takes of its person's storage: its artifact, and what its row
//! keeps beside it.

use arca::{Blobs, Charge, StorageAllowance, StoreError};
use prima::{AthanorId, Refusal};

use crate::rows::CORRUPT;
use crate::scroll;
use crate::version::{Provenance, Version, wit_text};

/// What the row of a version is to say beside its manifest, and the room there
/// is for it.
pub(crate) struct Keep {
    pub(crate) provenance: Provenance,
    pub(crate) texts: Texts,
    /// Of the manifest and all of `texts`.
    pub(crate) bytes: u64,
    /// The room for them, until the row says them itself.
    pub(crate) room: Charge,
    pub(crate) allowance: StorageAllowance,
}

/// The texts of a version's row.
pub(crate) struct Texts {
    pub(crate) provenance: String,
    pub(crate) functions: Option<String>,
    pub(crate) wit: Option<String>,
    pub(crate) scroll: Option<String>,
}

impl Texts {
    fn of(version: &Version, provenance: &Provenance) -> Result<Self, StoreError> {
        Ok(Self {
            provenance: serde_json::to_string(provenance).map_err(|_| CORRUPT)?,
            functions: version.functions.as_ref().map(prima::json::write),
            wit: version.wit.as_ref().map(wit_text),
            scroll: version.scroll.as_deref().map(scroll::text).transpose()?,
        })
    }

    fn bytes(&self) -> usize {
        let beside = [&self.functions, &self.wit, &self.scroll];
        let beside = beside.into_iter().flatten().map(String::len);
        self.provenance.len() + beside.sum::<usize>()
    }
}

impl Keep {
    /// Charges `payer` for `version`, which is from where `provenance` says, or
    /// refuses what there is no room for. Beside it is the charge for its
    /// artifact alone.
    pub(crate) async fn of(
        blobs: &Blobs,
        payer: AthanorId,
        version: &Version,
        provenance: Provenance,
    ) -> Result<(Charge, Self), Refusal> {
        let texts = Texts::of(version, &provenance)?;
        let bytes = (version.manifest.canonical.len() + texts.bytes()) as u64;
        let allowance = blobs.allowance(payer).await?;
        let artifact = version.artifact.len() as u64;
        let mut charge = blobs.charge(payer, artifact + bytes).await?;
        let room = charge.part(bytes)?;
        let keep = Self {
            provenance,
            texts,
            bytes,
            room,
            allowance,
        };
        Ok((charge, keep))
    }
}
