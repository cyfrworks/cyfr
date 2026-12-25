// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home's parts, each made from those before it. Nothing is made later,
//! and a part that lacks one it needs does not compile.

use std::sync::Arc;
use std::time::Duration;

use aqua::Aqua;
use aqua_memory::AquaMemory;
use bridge_telegram::Telegram;
use compendium::{Compendium, Shipped};
use emissary::{Emissary, ShellBundle, Site};
use opus::ports::{BuildClient, ToolTable};
use opus::{LocusClient, LocusEndpoint, Opus};
use prima::chat::ChatBridge;
use prima::task::{BoxFuture, Exit, Tasks, Token};
use prima::{Ingress, Refusal};
use sanctum::{Custody, Foundation, Ports, Sanctum};
use tokio::time::Instant;

use crate::capture::CaptureBridge;
use crate::description::Description;
use crate::directory::PinnedDirectory;
use crate::fences::OwnersFences;
use crate::generated::roster::catalog;
use crate::listen::Listeners;
use crate::opening::Stop;
use crate::roster::{Roster, mailbox};
use crate::scope::{Policy, Scope};

/// What a home is made with beside its rows, read before its file is
/// touched: a description that names what is not there opens nothing.
pub(crate) struct Prepared {
    directory: PinnedDirectory,
    shipped: Vec<Shipped>,
    locus: Option<LocusEndpoint>,
    /// One for each chat platform.
    bridges: Vec<Box<dyn ChatBridge>>,
    site: Site,
}

impl Prepared {
    /// Reads what `d` names. Its Locus is taken out of it, with the secret
    /// that is no one else's to hold.
    pub(crate) fn of(d: &mut Description) -> Result<Self, Stop> {
        let wrong = |name: &str, why: &dyn std::fmt::Display| {
            Stop::Refused(format!("the description: {name}: {why}"))
        };
        let shell = d.prism.as_deref().map(ShellBundle::read).transpose();
        let shipped = d.seed.as_deref().map(Shipped::all).transpose();
        let telegram = d.telegram_api.as_deref().unwrap_or(bridge_telegram::API);
        let telegram =
            Telegram::new(telegram.to_owned()).map_err(|why| wrong("telegram_api", &why))?;
        let loopback = d.loopback.iter().map(|it| (Ingress::Loopback, &it.hosts));
        let hosted = d.home.iter().map(|it| (Ingress::HomeSocket, &it.hosts));
        let hosts = loopback.chain(hosted);
        Ok(Self {
            directory: PinnedDirectory::new(d.directory.clone(), &d.directory_roots)?,
            shipped: shipped
                .map_err(|why| wrong("seed", &why))?
                .unwrap_or_default(),
            bridges: vec![Box::new(telegram)],
            site: Site {
                hosts: hosts.map(|(by, names)| (by, names.clone())).collect(),
                directory: d.directory.as_str().to_owned(),
                shell: shell.map_err(|why| wrong("prism", &why))?,
                egress: d.egress(),
            },
            locus: d.locus.take(),
        })
    }
}

/// An open home, and a handle to each part of it. A part has work of its
/// own whether or not an operation of its is ever called, so the roster's
/// handles are no stand-in for these.
pub(crate) struct Home {
    sanctum: Arc<Sanctum>,
    compendium: Arc<Compendium>,
    opus: Arc<Opus>,
    aqua: Arc<Aqua>,
    aqua_memory: Arc<AquaMemory>,
    emissary: Arc<Emissary>,
    scopes: Scopes,
}

/// Where each kind of work goes on, in the order they are begun. They end in
/// the reverse of it, and so a call is answered for as long as anything may
/// make one.
struct Scopes {
    /// The roster, without which no call by name is answered. It is begun
    /// once.
    roster: Scope,
    /// What the domains do by themselves, and whatever a call began.
    domains: Scope,
    /// The gateway: a chat that cannot be carried ends nothing else.
    chat: Scope,
    /// Whoever accepts connections.
    listeners: Scope,
}

impl Scopes {
    fn new(root: &Scope) -> Self {
        // What faults so often in so short a time does not come right by
        // being begun again.
        let policy = Policy::OnFault {
            max: 10,
            within: Duration::from_secs(60),
        };
        Self {
            roster: root.child("roster", Policy::Never),
            domains: root.child("domains", policy),
            chat: root.child("chat", Policy::Always),
            listeners: root.child("listeners", policy),
        }
    }
}

pub(crate) fn home(base: Foundation, custody: Custody, prepared: Prepared, root: &Scope) -> Home {
    let Prepared {
        directory,
        shipped,
        locus,
        bridges,
        site,
    } = prepared;
    let scopes = Scopes::new(root);
    let tasks: Arc<dyn Tasks> = Arc::new(scopes.domains.clone());
    let quota = base.quota();
    let locus = Arc::new(LocusClient::new(locus));
    let (sending, receiving) = mailbox();

    let sanctum = Arc::new(base.open(Ports {
        catalog: catalog(),
        fences: Arc::new(OwnersFences),
        entries: Arc::new(compendium::ports::Facts),
        tools: Arc::new(ToolTable),
        handlers: Arc::new(sending),
        directory: Arc::new(directory),
        custody,
        tasks: tasks.clone(),
    }));
    let builds = Arc::new(BuildClient::new(locus.clone()));
    let compendium = Compendium::new(sanctum.clone(), builds, quota.clone(), shipped);
    let compendium = Arc::new(compendium);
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
    let calls = tasks.clone();
    // It is there before the first part asks another by name.
    scopes.roster.once("calls", |token| {
        Box::pin(async move {
            roster.run(calls, token).await;
            Exit::Done
        })
    });
    let emissary = Arc::new(Emissary::new(
        sanctum.clone(),
        compendium.clone(),
        opus.clone(),
        bridges,
        tasks,
        site,
    ));
    Home {
        sanctum,
        compendium,
        opus,
        aqua,
        aqua_memory,
        emissary,
        scopes,
    }
}

impl Home {
    /// Settles what the last opening left undone, each part after those it
    /// asks. Nobody is let in before it ends.
    pub(crate) async fn settle(&self) -> Result<(), Refusal> {
        self.sanctum.settle().await?;
        self.compendium.settle().await?;
        self.opus.settle().await?;
        self.aqua.settle().await?;
        self.aqua_memory.settle().await
    }

    /// Starts what each part does by itself, in the same order.
    pub(crate) fn start(&self) {
        self.sanctum.start();
        self.compendium.start();
        self.opus.start();
        self.aqua.start();
        self.aqua_memory.start();
        let emissary = self.emissary.clone();
        let carries = move |token: Token| -> BoxFuture<'static, Exit> {
            let emissary = emissary.clone();
            Box::pin(async move {
                tokio::select! {
                    () = emissary.run_chat() => {}
                    // The home closes without having drained it: what it
                    // carries ends here.
                    () = token.cancelled() => emissary.drain(std::time::Instant::now()).await,
                }
                Exit::Done
            })
        };
        self.scopes.chat.run("gateway", Box::new(carries));
    }

    /// Lets people in by `listeners`.
    pub(crate) fn lets_in(&self, listeners: Listeners) {
        let Scopes {
            listeners: accepts,
            domains,
            ..
        } = &self.scopes;
        listeners.serve(accepts, domains, &self.emissary, &self.opus);
    }

    /// Takes nothing new, and lets what was asked be answered by `deadline`.
    pub(crate) async fn drains(&self, deadline: Instant) {
        self.scopes.listeners.close(deadline).await;
        self.emissary.drain(deadline.into_std()).await;
    }
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;

    use tokio::runtime::Handle;

    use super::*;
    use crate::conformance;
    use crate::description::tests::{described, least};

    /// A home of the least description there is, over rows in memory.
    fn opened() -> (Home, Scope) {
        let opening = arca::testkit::opening(&arca::testkit::clock());
        let mut description = described(&least()).ok().unwrap();
        let custody = Custody::new(&description.teller);
        let prepared = Prepared::of(&mut description).ok().unwrap();
        let base = Foundation::new(opening.store, opening.cap);
        let root = Scope::root(Handle::current());
        (home(base, custody, prepared, &root), root)
    }

    #[tokio::test]
    async fn a_part_nothing_calls_is_kept_by_the_home() {
        let (home, root) = opened();
        // Memory answers no operation, so nobody else would.
        root.close(Instant::now() + Duration::from_secs(10)).await;
        assert_eq!(Arc::strong_count(&home.aqua_memory), 1);
    }

    #[tokio::test]
    async fn what_a_home_began_ends_with_its_scopes_though_nobody_drained_it() {
        let (home, root) = opened();
        home.start();
        // Each part is at work before it is told to stop.
        tokio::time::sleep(Duration::from_millis(50)).await;
        let began = Instant::now();
        let dropped = root.close(began + Duration::from_secs(10)).await;
        assert_eq!(dropped, Vec::<String>::new());
        assert!(began.elapsed() < Duration::from_secs(5));
    }

    #[tokio::test]
    async fn a_home_answers_every_name_of_the_catalog() {
        let (home, _root) = opened();
        // The examples every surface is held to are the catalog, name for
        // name.
        let (operations, streams) = conformance::names();
        assert_eq!((operations.len(), streams.len()), (8, 2));
        let catalog = home.sanctum.gate().catalog();
        let known = catalog.operations().map(|decl| decl.name.to_string());
        assert_eq!(BTreeSet::from_iter(known), operations);
        let known = catalog.streams().map(|decl| decl.name.to_string());
        assert_eq!(BTreeSet::from_iter(known), streams);
        let (_, receiving) = mailbox();
        let Home {
            sanctum,
            compendium,
            opus,
            aqua,
            aqua_memory,
            ..
        } = &home;
        let roster = Roster::new(receiving, sanctum, compendium, opus, aqua, aqua_memory);
        let (answered, opened) = roster.names();
        assert_eq!(BTreeSet::from_iter(answered), operations);
        assert_eq!(BTreeSet::from_iter(opened), streams);
    }

    #[tokio::test]
    async fn what_a_description_names_and_is_not_there_opens_nothing() {
        for (member, value) in [
            ("prism", "/nowhere/prism"),
            ("seed", "/nowhere/seed"),
            ("telegram_api", "http://api.telegram.org/"),
        ] {
            let mut whole = least();
            whole[member] = value.into();
            let mut description = described(&whole).ok().unwrap();
            let refused = Prepared::of(&mut description).map(drop);
            let Err(Stop::Refused(why)) = refused else {
                panic!("{member} is there")
            };
            assert!(
                why.starts_with(&format!("the description: {member}: ")),
                "{why}"
            );
        }
        let seed = concat!(env!("CARGO_MANIFEST_DIR"), "/../../seed");
        let seed = std::fs::canonicalize(seed).unwrap();
        let mut whole = least();
        whole["seed"] = seed.to_str().into();
        let mut description = described(&whole).ok().unwrap();
        assert_eq!(
            Prepared::of(&mut description).ok().unwrap().shipped.len(),
            3
        );
    }
}
