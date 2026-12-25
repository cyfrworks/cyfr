// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Compendium for another crate's tests: entries a test lists, and builds
//! that answer at once.

use std::collections::{BTreeMap, HashMap};
use std::sync::Arc;

use arca::AthanorRead;
use prima::digest::Digest;
use prima::task::BoxFuture;
use prima::{EntryRef, Refusal};
use sanctum::testing::NoQuota;
use sanctum::{EntryFacts, FrameFacts, Sanctum};

use crate::entries::{Listed, Shelf as Kept};
use crate::{
    BuildOrder, BuildOutput, BuildRefusal, BuildRunner, Compendium, FramePolicy, Runnable,
    Toolchain,
};

/// The entries every athanor holds in a test. Each is found at its version
/// and, as the active one, without it.
#[derive(Clone, Default)]
pub struct Shelf(BTreeMap<EntryRef, Listed>);

impl Shelf {
    pub fn reagent(mut self, runnable: Runnable) -> Self {
        for entry in [runnable.entry.unversioned(), runnable.entry.clone()] {
            self.0.entry(entry).or_default().runnable = Some(runnable.clone());
        }
        self
    }

    /// A tincture whose frame opens with `index.html` and may invoke
    /// `invokes`.
    pub fn tincture(mut self, entry: EntryRef, invokes: Vec<EntryRef>) -> Self {
        let manifest = Digest::of(entry.to_string().as_bytes());
        let title = entry.name().to_owned();
        let page = "index.html".to_owned();
        let policy = FramePolicy::derived(entry.clone(), manifest, page, title, invokes);
        for entry in [entry.unversioned(), entry] {
            self.0.entry(entry).or_default().frame = Some(policy.clone());
        }
        self
    }

    /// A Compendium that holds these.
    pub fn compendium(self, sanctum: Arc<Sanctum>) -> Compendium {
        let builds = Arc::new(FakeBuilds::default());
        let built = Compendium::new(sanctum, builds, Arc::new(NoQuota), crate::Rows::default());
        Compendium {
            shelf: Kept::Listed(Arc::new(self.0)),
            ..built
        }
    }

    /// What the Gate is told of these.
    pub fn facts(self) -> Facts {
        Facts(self.0)
    }
}

pub struct Facts(BTreeMap<EntryRef, Listed>);

impl EntryFacts for Facts {
    fn manifest(
        &self,
        _rows: &AthanorRead<'_, '_>,
        entry: &EntryRef,
    ) -> Result<Option<Digest>, Refusal> {
        let listed = self.0.get(entry);
        Ok(listed.and_then(|it| {
            let runnable = it.runnable.as_ref().map(|runnable| runnable.manifest);
            runnable.or_else(|| it.frame.as_ref().map(FramePolicy::manifest))
        }))
    }

    fn frame(
        &self,
        _rows: &AthanorRead<'_, '_>,
        entry: &EntryRef,
    ) -> Result<Option<FrameFacts>, Refusal> {
        let policy = self.0.get(entry).and_then(|it| it.frame.as_ref());
        Ok(policy.map(|policy| FrameFacts {
            manifest: policy.manifest(),
            invokes: policy.invokes().to_vec(),
            requests: Vec::new(),
        }))
    }
}

/// Builds that end at once: each source tree has the artifact or the
/// refusal a test gave it.
#[derive(Default)]
pub struct FakeBuilds(HashMap<Digest, Result<Vec<u8>, BuildRefusal>>);

impl FakeBuilds {
    pub fn builds(mut self, sources: Digest, made: Result<Vec<u8>, BuildRefusal>) -> Self {
        self.0.insert(sources, made);
        self
    }
}

impl BuildRunner for FakeBuilds {
    fn run(&self, order: BuildOrder) -> BoxFuture<'_, Result<BuildOutput, BuildRefusal>> {
        let made = self
            .0
            .get(&order.sources)
            .cloned()
            .unwrap_or(Err(BuildRefusal::Unavailable));
        let output = made.map(|artifact| BuildOutput {
            digest: Digest::of(&artifact),
            artifact,
            log: String::new(),
        });
        Box::pin(async { output })
    }

    fn toolchains(&self) -> BoxFuture<'_, Result<Vec<Toolchain>, BuildRefusal>> {
        Box::pin(async { Ok(Vec::new()) })
    }
}
