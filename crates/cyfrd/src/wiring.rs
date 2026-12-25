// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home's parts, each made from those before it. Nothing is made later,
//! and a part that lacks one it needs does not compile.

use std::sync::Arc;

use aqua::Aqua;
use aqua_memory::AquaMemory;
use arca::LeaseKeeper;
use compendium::Compendium;
use emissary::Emissary;
use opus::ports::{BuildClient, ToolTable};
use opus::{LocusClient, Opus};
use prima::Refusal;
use prima::chat::ChatBridge;
use prima::task::Tasks;
use sanctum::{Custody, Foundation, Ports, Sanctum};

use crate::capture::CaptureBridge;
use crate::description::Description;
use crate::directory::PinnedDirectory;
use crate::fences::OwnersFences;
use crate::generated::roster::catalog;
use crate::opening::Stop;
use crate::roster::{Roster, mailbox};

/// An open home, and a handle to each part of it. A part has work of its
/// own whether or not an operation of its is ever called, so the roster's
/// handles are no stand-in for these.
pub(crate) struct Home {
    pub(crate) sanctum: Arc<Sanctum>,
    pub(crate) compendium: Arc<Compendium>,
    /// Its host calls come in by a listener of their own
    /// (`Opus::serve_host`), and not by Emissary.
    pub(crate) opus: Arc<Opus>,
    pub(crate) aqua: Arc<Aqua>,
    pub(crate) aqua_memory: Arc<AquaMemory>,
    pub(crate) roster: Roster,
    pub(crate) emissary: Emissary,
    pub(crate) lease: LeaseKeeper,
    pub(crate) tasks: Arc<dyn Tasks>,
}

/// One for each chat platform.
fn bridges() -> Vec<Box<dyn ChatBridge>> {
    vec![Box::new(bridge_telegram::Telegram)]
}

pub(crate) fn home(
    base: Foundation,
    lease: LeaseKeeper,
    d: Description,
    tasks: Arc<dyn Tasks>,
) -> Home {
    let quota = base.quota();
    let custody = Custody::new(&d.teller);
    let locus = Arc::new(LocusClient::new(d.locus));
    let (sending, receiving) = mailbox();
    // The rows of this opening, which each owner shares with what answers
    // the Gate for it.
    let (entries, runs) = (compendium::Rows::default(), opus::Rows::default());

    let sanctum = Arc::new(base.open(Ports {
        catalog: catalog(),
        fences: Arc::new(OwnersFences {
            runs: opus::ports::Fences::new(&runs),
        }),
        entries: Arc::new(compendium::ports::Facts::new(&entries)),
        tools: Arc::new(ToolTable),
        handlers: Arc::new(sending),
        directory: Arc::new(PinnedDirectory::new(&d.directory)),
        custody,
        tasks: tasks.clone(),
    }));
    let builds = Arc::new(BuildClient::new(locus.clone()));
    let compendium = Arc::new(Compendium::new(
        sanctum.clone(),
        builds,
        quota.clone(),
        entries,
    ));
    let packs = Arc::new(aqua::ports::Packs);
    let opus = Arc::new(Opus::new(
        sanctum.clone(),
        compendium.clone(),
        locus,
        packs,
        quota.clone(),
        runs,
    ));
    let aqua = Arc::new(Aqua::new(
        sanctum.clone(),
        compendium.clone(),
        opus.clone(),
        quota.clone(),
    ));
    let capture = Arc::new(CaptureBridge);
    let aqua_memory = Arc::new(AquaMemory::new(
        sanctum.clone(),
        opus.clone(),
        capture,
        quota,
    ));
    let roster = Roster::new(receiving, &sanctum, &compendium, &opus, &aqua, &aqua_memory);
    let emissary = Emissary::new(
        sanctum.clone(),
        compendium.clone(),
        opus.clone(),
        bridges(),
        tasks.clone(),
    );
    Home {
        sanctum,
        compendium,
        opus,
        aqua,
        aqua_memory,
        roster,
        emissary,
        lease,
        tasks,
    }
}

impl Home {
    /// Settles what the last opening left undone, each part after those it
    /// asks. Nobody is let in before it ends.
    async fn settle(&self) -> Result<(), Refusal> {
        self.sanctum.settle().await?;
        self.compendium.settle().await?;
        self.opus.settle().await?;
        self.aqua.settle().await?;
        self.aqua_memory.settle().await
    }

    /// Starts what each part does by itself, in the same order.
    fn start(&self) {
        self.sanctum.start();
        self.compendium.start();
        self.opus.start();
        self.aqua.start();
        self.aqua_memory.start();
    }

    /// Lets people in, and serves them until it is told to stop.
    pub(crate) async fn serve(self) -> Result<(), Stop> {
        todo!()
    }
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;

    use sanctum::testing::Inline;

    use super::*;
    use crate::conformance;

    fn opened() -> Home {
        let opening = arca::testkit::opening(&arca::testkit::clock());
        let description = Description {
            home_id: opening.store.home(),
            folder: "/nowhere/home".into(),
            teller: "/nowhere/run/teller.sock".into(),
            directory: "https://directory.example".to_owned(),
            locus: None,
        };
        let base = Foundation::new(opening.store, opening.cap);
        home(
            base,
            opening.lease,
            description,
            Arc::new(Inline::default()),
        )
    }

    #[test]
    fn a_part_nothing_calls_is_kept_by_the_home() {
        let Home {
            roster,
            aqua_memory,
            ..
        } = opened();
        // Memory answers no operation, so nobody else would.
        drop(roster);
        assert_eq!(Arc::strong_count(&aqua_memory), 1);
    }

    #[test]
    fn a_home_answers_every_name_of_the_catalog() {
        let home = opened();
        // The examples every surface is held to are the catalog, name for
        // name.
        let (operations, streams) = conformance::names();
        assert_eq!((operations.len(), streams.len()), (8, 2));
        let catalog = home.sanctum.gate().catalog();
        let known = catalog.operations().map(|decl| decl.name.to_string());
        assert_eq!(BTreeSet::from_iter(known), operations);
        let known = catalog.streams().map(|decl| decl.name.to_string());
        assert_eq!(BTreeSet::from_iter(known), streams);
        let (answered, opened) = home.roster.names();
        assert_eq!(BTreeSet::from_iter(answered), operations);
        assert_eq!(BTreeSet::from_iter(opened), streams);
    }
}
