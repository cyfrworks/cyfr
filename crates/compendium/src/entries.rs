// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The entries an athanor holds, and what Opus needs to run one.

#[cfg(feature = "testkit")]
use std::collections::BTreeMap;
use std::sync::Arc;

use arca::{BlobRef, ScopedRead};
use prima::digest::Digest;
use prima::entry::EntryKind;
use prima::locus::authority::{Egress, Limits};
use prima::teller::Placement;
use prima::{EntryRef, Refusal};

use crate::frames::FramePolicy;
use crate::rows::{self, NOT_FOUND, Version};

/// Where entries are read from: the athanor's own rows.
#[derive(Clone)]
pub(crate) enum Shelf {
    Stored(Arc<rows::Table>),
    /// A test's list.
    #[cfg(feature = "testkit")]
    Listed(Arc<BTreeMap<EntryRef, Listed>>),
}

#[cfg(feature = "testkit")]
#[derive(Clone, Default)]
pub(crate) struct Listed {
    pub(crate) runnable: Option<Runnable>,
    pub(crate) frame: Option<FramePolicy>,
}

/// An entry's one version, as it was stored.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EntryView {
    /// At its version.
    pub entry: EntryRef,
    pub manifest: Digest,
    pub description: String,
}

/// A credential a reagent's manifest asks for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Need {
    pub name: String,
    pub required: bool,
    /// Where the credential may go.
    pub hosts: Vec<String>,
    /// How it is attached, for a need the reagent never sees the value of.
    pub attach: Option<Placement>,
}

/// A reagent's version with everything a run of it is held to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Runnable {
    /// At its version.
    pub entry: EntryRef,
    pub manifest: Digest,
    pub artifact: BlobRef,
    pub limits: Limits,
    pub egress: Egress,
    pub needs: Vec<Need>,
}

impl Version {
    fn view(&self) -> EntryView {
        EntryView {
            entry: self.manifest.entry.clone(),
            manifest: self.manifest.digest,
            description: self.manifest.description.clone(),
        }
    }

    /// The rules of a frame of it, for a tincture.
    pub(crate) fn frame_policy(&self) -> Option<FramePolicy> {
        let page = self.manifest.page.as_ref()?;
        Some(FramePolicy::derived(
            self.manifest.entry.clone(),
            self.manifest.digest,
            page.entry.clone(),
            page.title.clone(),
            self.manifest.invokes.clone(),
        ))
    }
}

/// Reads entries through a transaction the caller holds.
pub struct Entries<'c> {
    pub(crate) shelf: &'c Shelf,
}

impl Entries<'_> {
    /// The version `rows` hold of `entry`. A scope that holds none and an
    /// entry that never was are refused alike.
    fn stored(
        table: &rows::Table,
        rows: &impl ScopedRead,
        entry: &EntryRef,
    ) -> Result<Arc<Version>, Refusal> {
        table.find(rows.scope(), entry).ok_or(NOT_FOUND)
    }

    pub fn inspect(&self, rows: &impl ScopedRead, entry: &EntryRef) -> Result<EntryView, Refusal> {
        match self.shelf {
            Shelf::Stored(table) => Ok(Self::stored(table, rows, entry)?.view()),
            #[cfg(feature = "testkit")]
            Shelf::Listed(listed) => {
                let listed = listed.get(entry).ok_or(NOT_FOUND)?;
                let reagent = listed.runnable.as_ref();
                let reagent = reagent.map(|it| (it.entry.clone(), it.manifest));
                let tincture = listed.frame.as_ref();
                let tincture = tincture.map(|it| (it.entry().clone(), it.manifest()));
                let (entry, manifest) = reagent.or(tincture).ok_or(NOT_FOUND)?;
                Ok(EntryView {
                    entry,
                    manifest,
                    description: String::new(),
                })
            }
        }
    }

    /// The reagent at the version named, or at the active one.
    pub fn runnable(&self, rows: &impl ScopedRead, entry: &EntryRef) -> Result<Runnable, Refusal> {
        match self.shelf {
            Shelf::Stored(table) => {
                let version = Self::stored(table, rows, entry)?;
                let bytes = version.reagent.as_ref().ok_or(NOT_FOUND)?;
                let manifest = &version.manifest;
                Ok(Runnable {
                    entry: manifest.entry.clone(),
                    manifest: manifest.digest,
                    artifact: BlobRef {
                        scope: rows.scope(),
                        digest: version.artifact,
                        size: bytes.len() as u64,
                    },
                    limits: manifest.limits.clone(),
                    egress: manifest.egress.clone(),
                    needs: manifest.needs.clone(),
                })
            }
            #[cfg(feature = "testkit")]
            Shelf::Listed(listed) => listed
                .get(entry)
                .and_then(|it| it.runnable.clone())
                .ok_or(NOT_FOUND),
        }
    }

    /// The bytes of a reagent `rows` hold, by what they hash to.
    pub fn artifact(&self, rows: &impl ScopedRead, digest: Digest) -> Result<Arc<[u8]>, Refusal> {
        match self.shelf {
            Shelf::Stored(table) => table.reagent(rows.scope(), digest).ok_or(NOT_FOUND),
            // A test's list names its reagents' bytes and holds none.
            #[cfg(feature = "testkit")]
            Shelf::Listed(_) => Err(NOT_FOUND),
        }
    }

    /// What a frame of the tincture may do, at the version named or the
    /// active one.
    pub fn frame_policy(
        &self,
        rows: &impl ScopedRead,
        entry: &EntryRef,
    ) -> Result<FramePolicy, Refusal> {
        match self.shelf {
            Shelf::Stored(table) => {
                let tincture = entry.kind == EntryKind::Tincture;
                let version = tincture.then(|| Self::stored(table, rows, entry));
                let version = version.transpose()?;
                version.and_then(|it| it.frame_policy()).ok_or(NOT_FOUND)
            }
            #[cfg(feature = "testkit")]
            Shelf::Listed(listed) => listed
                .get(entry)
                .and_then(|it| it.frame.clone())
                .ok_or(NOT_FOUND),
        }
    }
}
