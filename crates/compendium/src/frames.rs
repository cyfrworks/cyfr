// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a tincture's frame is served, and under which rules.

use std::sync::Arc;

use prima::digest::Digest;
use prima::{EntryRef, FrameId, Refusal};
use sanctum::Sanctum;

use crate::entries::Shelf;

/// The rules of one tincture's frame. They are derived from its manifest,
/// never declared by it, and nothing outside this crate makes one:
///
/// ```compile_fail,E0451
/// fn wider(policy: compendium::FramePolicy) -> compendium::FramePolicy {
///     compendium::FramePolicy { sandbox: "allow-same-origin", ..policy }
/// }
/// ```
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FramePolicy {
    /// At its version.
    entry: EntryRef,
    manifest: Digest,
    /// The page a frame opens with.
    page: String,
    title: String,
    sandbox: &'static str,
    invokes: Vec<EntryRef>,
}

/// What every tincture's frame is held to by the browser.
const SANDBOX: &str = "allow-scripts";

impl FramePolicy {
    pub(crate) fn derived(
        entry: EntryRef,
        manifest: Digest,
        page: String,
        title: String,
        invokes: Vec<EntryRef>,
    ) -> Self {
        Self {
            entry,
            manifest,
            page,
            title,
            sandbox: SANDBOX,
            invokes,
        }
    }

    pub fn entry(&self) -> &EntryRef {
        &self.entry
    }

    pub fn manifest(&self) -> Digest {
        self.manifest
    }

    pub fn page(&self) -> &str {
        &self.page
    }

    pub fn title(&self) -> &str {
        &self.title
    }

    /// The iframe's `sandbox`.
    pub fn sandbox(&self) -> &'static str {
        self.sandbox
    }

    /// The reagents it may invoke, each at a version.
    pub fn invokes(&self) -> &[EntryRef] {
        &self.invokes
    }

    /// The `Content-Security-Policy` its files are served under, for the
    /// frame at `origin`.
    pub fn content_security_policy(&self, origin: &str, frame: FrameId) -> String {
        todo!()
    }
}

/// One file of a frame.
#[derive(Clone, PartialEq, Eq)]
pub struct FrameFile {
    pub content_type: &'static str,
    pub bytes: Vec<u8>,
    pub policy: FramePolicy,
}

pub struct Frames<'c> {
    pub(crate) shelf: &'c Shelf,
    pub(crate) sanctum: &'c Arc<Sanctum>,
}

impl Frames<'_> {
    /// The file at `path` of an open frame's version. An ended frame, one
    /// that never was and a file it does not have are refused alike.
    pub async fn file(&self, frame: FrameId, path: &str) -> Result<FrameFile, Refusal> {
        todo!()
    }
}
