// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The entries an athanor holds, and what Opus needs to run one.

#[cfg(feature = "testkit")]
use std::collections::BTreeMap;

use arca::{BlobRef, ScopedRead};
use prima::digest::Digest;
use prima::locus::authority::{Egress, Limits};
use prima::teller::Placement;
#[cfg(feature = "testkit")]
use prima::{Class, Reason};
use prima::{EntryRef, Refusal};

use crate::frames::FramePolicy;

/// Where entries are read from: the athanor's own rows.
pub(crate) enum Shelf {
    Stored,
    /// A test's list.
    #[cfg(feature = "testkit")]
    Listed(BTreeMap<EntryRef, Listed>),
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

#[cfg(feature = "testkit")]
const NOT_FOUND: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("entry_not_found"),
    "There is no such entry here.",
);

/// Reads entries through a transaction the caller holds.
pub struct Entries<'c> {
    pub(crate) shelf: &'c Shelf,
}

impl Entries<'_> {
    pub fn inspect(&self, rows: &impl ScopedRead, entry: &EntryRef) -> Result<EntryView, Refusal> {
        todo!()
    }

    /// The reagent at the version named, or at the active one.
    pub fn runnable(&self, rows: &impl ScopedRead, entry: &EntryRef) -> Result<Runnable, Refusal> {
        match self.shelf {
            Shelf::Stored => todo!(),
            #[cfg(feature = "testkit")]
            Shelf::Listed(listed) => listed
                .get(entry)
                .and_then(|it| it.runnable.clone())
                .ok_or(NOT_FOUND),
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
            Shelf::Stored => todo!(),
            #[cfg(feature = "testkit")]
            Shelf::Listed(listed) => listed
                .get(entry)
                .and_then(|it| it.frame.clone())
                .ok_or(NOT_FOUND),
        }
    }
}
