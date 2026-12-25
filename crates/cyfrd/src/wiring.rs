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
use prima::chat::ChatBridge;
use prima::task::Tasks;
use sanctum::{Custody, Foundation, Ports, Sanctum};

use crate::capture::CaptureBridge;
use crate::description::Description;
use crate::directory::PinnedDirectory;
use crate::opening::Stop;
use crate::roster::{Roster, mailbox};

/// An open home.
pub(crate) struct Home {
    pub(crate) sanctum: Arc<Sanctum>,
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

    let sanctum = Arc::new(base.open(Ports {
        entries: Arc::new(compendium::ports::Facts),
        tools: Arc::new(ToolTable),
        handlers: Arc::new(sending),
        directory: Arc::new(PinnedDirectory::new(&d.directory)),
        custody,
        tasks: tasks.clone(),
    }));
    let builds = Arc::new(BuildClient::new(locus.clone()));
    let compendium = Arc::new(Compendium::new(sanctum.clone(), builds, quota.clone()));
    let packs = Arc::new(aqua::ports::Packs);
    let opus = Arc::new(Opus::new(
        sanctum.clone(),
        compendium.clone(),
        locus,
        packs,
        quota.clone(),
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
    let emissary = Emissary::new(sanctum.clone(), compendium, opus, bridges(), tasks.clone());
    Home {
        sanctum,
        roster,
        emissary,
        lease,
        tasks,
    }
}

impl Home {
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

    #[test]
    fn a_home_answers_every_name_of_the_catalog() {
        let opening = arca::testkit::opening(&arca::testkit::clock());
        let description = Description {
            home_id: opening.store.home(),
            folder: "/nowhere/home".into(),
            teller: "/nowhere/run/teller.sock".into(),
            directory: "https://directory.example".to_owned(),
            locus: None,
        };
        let base = Foundation::new(opening.store, opening.cap);
        let home = home(
            base,
            opening.lease,
            description,
            Arc::new(Inline::default()),
        );

        // The examples every surface is held to are the catalog, name for
        // name.
        let mut operations = BTreeSet::new();
        let mut streams = BTreeSet::new();
        for family in [
            "channel", "frame", "message", "run", "system", "thread", "vault",
        ] {
            let examples =
                prima::testkit::contracts_json(&format!("generated/conformance/{family}.json"));
            let names = |kind: &str| -> Vec<String> {
                examples[kind]
                    .as_object()
                    .unwrap()
                    .keys()
                    .cloned()
                    .collect()
            };
            operations.extend(names("operations"));
            streams.extend(names("streams"));
        }
        assert_eq!(operations.len(), 8);
        assert_eq!(streams.len(), 2);
        let (answered, opened) = home.roster.names();
        assert_eq!(BTreeSet::from_iter(answered), operations);
        assert_eq!(BTreeSet::from_iter(opened), streams);
    }
}
