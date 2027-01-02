// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home that is open for nobody but this program: its file, its Gate and
//! Sanctum, which a fixture writes in, wired as `cyfrd` wires them and to
//! nothing outside.

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use arca::{AthanorRead, DomainSpec, LeaseKeeper, Store};
use prima::digest::Digest;
use prima::secret::Secret;
use prima::task::{BoxFuture, Computing, Tasks, Work};
use prima::{Catalog, Class, Mark, OpName, Operation, Reason, Refusal};
use sanctum::cards::Defining;
use sanctum::{
    Admitted, Caller, Chats, Credentials, Custody, Definitions, DirectoryTransport, Dispatch,
    Foundation, Freshness, Handlers, Logged, Naming, Opened, Outcome, Ports, RawCall, Sanctum,
    Subscribe, Subscription, ToolFacts, ToolProxy, Witness, unrepeatable,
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

impl Definitions for Nobody {
    fn shows(
        &self,
        _rows: &AthanorRead<'_, '_>,
        _operation: &OpName,
        _args: &str,
        _credentials: &Credentials<'_>,
    ) -> Result<Defining, Refusal> {
        Ok(Defining::default())
    }
}

/// Whoever has a home aside counts nothing that is taken away in it, and has
/// nothing to tell.
impl Witness for Nobody {
    fn kept(&self) -> Option<Mark> {
        None
    }

    fn keeps(&self, _mark: Mark) -> BoxFuture<'_, Result<Mark, Refusal>> {
        Box::pin(async { Err(ABSENT) })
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
                "head": log.last().map(|entry| Digest::of(entry.as_bytes()).to_string()),
                "length": log.len(),
                "entries": entries,
            });
            Some(Logged::Page(page.to_string().into_bytes()))
        });
        Box::pin(async { page.ok_or(ABSENT) })
    }

    /// None of them holds a name here: `cyfrd` asks the registry of each
    /// when it opens the home.
    fn name(&self, _account: &str) -> BoxFuture<'_, Result<Naming, Refusal>> {
        Box::pin(async { Ok(Naming::Nameless) })
    }
}

/// What a home does by itself, or for whoever waits for nobody, is never begun
/// here: `cyfrd` finds what it is owed when it opens the home.
struct Later;

impl Tasks for Later {
    fn effect(&self, _name: &'static str, _work: BoxFuture<'static, ()>) {}

    fn computes(&self, _name: &'static str, work: Computing) {
        work();
    }

    fn run(&self, _name: &'static str, _work: Work) {}
}

pub(crate) struct Open {
    pub(crate) sanctum: Arc<Sanctum>,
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
        let opening =
            Store::open_aside(&described.folder, described.home, None, DOMAINS, None).await;
        let opening = opening.map_err(|why| Failed(format!("the home does not open: {why:?}")))?;
        let base = Foundation::new(opening.store, opening.cap);
        let token = base.mint_setup_token().await;
        let token = token.map_err(failed("no setup token"))?;
        let sanctum = Arc::new(base.open(Ports {
            catalog: sanctum::ops::declare(Catalog::default()),
            fences: Arc::new(compendium::ports::Fences),
            entries: Arc::new(compendium::ports::Facts),
            tools: Arc::new(Nobody),
            definitions: Arc::new(Nobody),
            handlers: Arc::new(Nobody),
            directory: Arc::new(Logs(accounts)),
            freshness: Freshness::default(),
            custody: Custody::new(&described.teller),
            // It carries no chat, and pairs none.
            chats: Chats::default(),
            // And nobody is told a way to it.
            ways: Opened::default(),
            witness: Arc::new(Nobody),
            tasks: Arc::new(Later),
        }));
        let open = Self {
            sanctum,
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

    /// Keeps the home, which nobody has for long who does not say so.
    pub(crate) async fn keeps(&mut self) -> Result<(), Failed> {
        let kept = self.lease.renew().await;
        kept.map_err(|_| Failed("the home is another's by now".to_owned()))
    }

    /// Lets go of the home, whose file is closed whole.
    pub(crate) async fn closes(self) -> Result<(), Failed> {
        let Self { sanctum, lease, .. } = self;
        drop(sanctum);
        let released = lease.release().await;
        released.map_err(|_| Failed("the home is another's by now".to_owned()))
    }
}
