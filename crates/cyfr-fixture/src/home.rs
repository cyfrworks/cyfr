// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home that is open for nobody but this program: its file, its Gate and
//! the two domains a fixture writes in, wired to each other as `cyfrd` wires
//! them and to nothing outside.

use std::collections::VecDeque;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};

use arca::{AthanorRead, DomainSpec, LeaseKeeper, Store};
use compendium::{BuildOrder, BuildOutput, BuildRefusal, BuildRunner, Compendium, Toolchain};
use prima::secret::Secret;
use prima::task::{BoxFuture, Computing, Tasks, Work};
use prima::{Catalog, Class, Operation, Reason, Refusal};
use sanctum::{
    Admitted, Caller, Chats, Custody, DirectoryTransport, Dispatch, Foundation, Freshness,
    Handlers, Logged, Outcome, Ports, RawCall, Sanctum, Subscribe, Subscription, ToolFacts,
    ToolProxy, unrepeatable,
};
use serde_json::Value;

use crate::accounts::Accounts;
use crate::cell::Described;
use crate::{Failed, failed};

/// Every part that keeps rows, in the order `cyfrd` opens a home with them
/// (`crates/cyfrd/src/opening.rs`). A home that was written with others is one
/// it refuses, and tests/release-boot/boot.sh has it open this program's.
pub(crate) const DOMAINS: &[DomainSpec] = &[
    sanctum::DOMAIN,
    compendium::DOMAIN,
    opus::DOMAIN,
    canvas::DOMAIN,
    aqua::DOMAIN,
    aqua_memory::DOMAIN,
    emissary::DOMAIN,
];

const ABSENT: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("not_in_a_fixture"),
    "Nothing here does this.",
);

/// Whatever of a home a fixture has none of.
struct Nobody;

impl Handlers for Nobody {
    fn call(&self, _call: Dispatch) -> BoxFuture<'_, Outcome> {
        Box::pin(async { Err(ABSENT.into()) })
    }

    fn subscribe(&self, _asked: Subscribe) -> BoxFuture<'_, Result<Subscription, Refusal>> {
        Box::pin(async { Err(ABSENT) })
    }
}

impl ToolProxy for Nobody {
    fn tool(
        &self,
        _rows: &AthanorRead<'_, '_>,
        _server: &str,
        _tool: &str,
    ) -> Result<Option<ToolFacts>, Refusal> {
        Ok(None)
    }
}

/// A tincture whose pages are served as they were written needs no builder,
/// and nothing else is built here.
impl BuildRunner for Nobody {
    fn run(&self, _order: BuildOrder) -> BoxFuture<'_, Result<BuildOutput, BuildRefusal>> {
        Box::pin(async { Err(BuildRefusal::Unavailable) })
    }

    fn toolchains(&self) -> BoxFuture<'_, Result<Vec<Toolchain>, BuildRefusal>> {
        Box::pin(async { Err(BuildRefusal::Unavailable) })
    }
}

/// The directory of the proof's accounts, read from the file that has them.
/// Sanctum verifies what it is answered, as it does anywhere.
struct Logs(Arc<Accounts>);

impl DirectoryTransport for Logs {
    fn log(&self, account: &str, from: u64) -> BoxFuture<'_, Result<Logged, Refusal>> {
        let page = self.0.log_of(account).and_then(|log| {
            let from = usize::try_from(from).ok()?;
            // Entries are JSON as they are, and go in as they came.
            let entries: Vec<Value> = log
                .iter()
                .skip(from)
                .map(|entry| serde_json::from_str(entry))
                .collect::<Result<_, _>>()
                .ok()?;
            let page = serde_json::json!({
                "identifier": account,
                "from": from,
                "next": null,
                "length": log.len(),
                "entries": entries,
            });
            Some(Logged::Page(page.to_string().into_bytes()))
        });
        Box::pin(async { page.ok_or(ABSENT) })
    }
}

/// What the domains began and wait for nobody to do. It is done where the
/// fixture says so (`Open::settles`), one after another. What a home does by
/// itself for as long as it is open is never begun: `cyfrd` finds what it is
/// owed when it opens the home.
#[derive(Default)]
struct Later(Mutex<VecDeque<BoxFuture<'static, ()>>>);

impl Later {
    fn next(&self) -> Option<BoxFuture<'static, ()>> {
        let mut held = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        held.pop_front()
    }
}

impl Tasks for Later {
    fn effect(&self, _name: &'static str, work: BoxFuture<'static, ()>) {
        let mut held = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        held.push_back(work);
    }

    fn computes(&self, _name: &'static str, work: Computing) {
        work();
    }

    fn run(&self, _name: &'static str, _work: Work) {}
}

pub(crate) struct Open {
    pub(crate) sanctum: Arc<Sanctum>,
    pub(crate) compendium: Arc<Compendium>,
    later: Arc<Later>,
    lease: LeaseKeeper,
    /// The calls made so far: each has a key of its own.
    calls: AtomicU64,
}

impl Open {
    /// Opens the home `described`, for whoever changes it while nobody serves
    /// it: its first opening is still the first that serves it. Its first
    /// person comes in by the setup token that comes with it.
    pub(crate) async fn new(
        described: &Described,
        accounts: Arc<Accounts>,
    ) -> Result<(Self, Secret<String>), Failed> {
        let opening = Store::open_aside(&described.folder, described.home, DOMAINS).await;
        let opening = opening.map_err(|why| Failed(format!("the home does not open: {why:?}")))?;
        let base = Foundation::new(opening.store, opening.cap);
        let token = base.mint_setup_token().await;
        let token = token.map_err(failed("no setup token"))?;
        let (quota, later) = (base.quota(), Arc::new(Later::default()));
        let catalog = sanctum::ops::declare(Catalog::default());
        let sanctum = Arc::new(base.open(Ports {
            catalog: compendium::ops::declare(catalog),
            fences: Arc::new(compendium::ports::Fences),
            entries: Arc::new(compendium::ports::Facts),
            tools: Arc::new(Nobody),
            handlers: Arc::new(Nobody),
            directory: Arc::new(Logs(accounts)),
            freshness: Freshness::default(),
            custody: Custody::new(&described.teller),
            // It carries no chat, and pairs none.
            chats: Chats::default(),
            tasks: later.clone(),
        }));
        let shipped = Vec::new();
        let compendium = Compendium::new(sanctum.clone(), Arc::new(Nobody), quota, shipped);
        let open = Self {
            sanctum,
            compendium: Arc::new(compendium),
            later,
            lease: opening.lease,
            calls: AtomicU64::new(0),
        };
        Ok((open, token))
    }

    /// Makes one call as `caller`, through the Gate, and answers what it did.
    pub(crate) async fn call<O: Operation>(
        &self,
        caller: &Caller,
        args: &O::Args,
        handler: impl FnOnce(Admitted<O>) -> BoxFuture<'static, Result<O::Answer, Refusal>>,
    ) -> Result<Value, Failed>
    where
        O::Args: serde::Serialize,
    {
        let nth = self.calls.fetch_add(1, Ordering::Relaxed);
        let raw = RawCall::of(args).map_err(failed(O::NAME))?;
        let raw = RawCall {
            idem: Some(format!("fixture-{nth}")),
            ..raw
        };
        let gate = self.sanctum.gate();
        let answered = gate.answer::<O>(caller, raw, handler, unrepeatable);
        let answered = answered.await.map_err(failed(O::NAME))?;
        serde_json::from_str(answered.get()).map_err(failed(O::NAME))
    }

    /// Does what the domains began, and all that begins.
    pub(crate) async fn settles(&self) {
        while let Some(work) = self.later.next() {
            work.await;
        }
    }

    /// Keeps the home, which nobody has for long who does not say so.
    pub(crate) async fn keeps(&mut self) -> Result<(), Failed> {
        let kept = self.lease.renew().await;
        kept.map_err(|_| Failed("the home is another's by now".to_owned()))
    }

    /// Lets go of the home, whose file is closed whole.
    pub(crate) async fn closes(self) -> Result<(), Failed> {
        let Self {
            sanctum,
            compendium,
            later,
            lease,
            ..
        } = self;
        drop((compendium, later, sanctum));
        let released = lease.release().await;
        released.map_err(|_| Failed("the home is another's by now".to_owned()))
    }
}
