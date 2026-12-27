// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One person's assistant: their threads, the messages and cards in every
//! thread, their crew and notes, and the turns that answer them.
//!
//! `aqua-core` decides what a turn does next. This crate commits each
//! decision, does it, and tells the core what came of it.
#![forbid(unsafe_code)]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("aqua's `testkit` feature is for tests: a release build must not enable it");

mod aloud;
mod brain;
mod canvas;
mod cards;
pub mod consumers;
mod crew;
mod engine;
mod events;
mod hand;
mod handlers;
mod messages;
mod notes;
#[path = "gen.rs"]
pub mod ops;
pub mod ports;
pub mod seed;
mod tables;
#[cfg(feature = "testkit")]
pub mod testkit;
mod threads;
mod turns;

use std::sync::Arc;

use ::canvas::Canvas;
use arca::{Lane, Quota, Value};
use compendium::Compendium;
use opus::Opus;
use prima::task::BoxFuture;
use prima::{Class, Refusal};
use sanctum::{Execution, Sanctum};

use consumers::AthanorSeeder;
use engine::Engine;
use hand::{Doing, Hand};
use tables::{AquaTables, LIVE_AFTER, LiveRow};

pub use aloud::{Aloud, OpenStep};
pub use crew::{Crew, Crewed, RULES, SOUL, SeedFile, Seeding};
pub use messages::{Attaching, Messages, POSTED};
pub use notes::{NoteBy, Notes};
pub use threads::{NewThread, ThreadChange, Threads};
pub use turns::ENDED;

/// Aqua's tables, what it says in the home's outbox and what it hears of
/// there, for `Store::open`.
pub const DOMAIN: arca::DomainSpec = arca::DomainSpec::of::<tables::AquaTables>()
    .emitting(&[POSTED, ENDED])
    .consuming(&consumers::SPECS);

/// How many turns that go on are read at once as a home opens.
const RECOVERED_AT_ONCE: u64 = 100;

pub struct Aqua {
    engine: Engine,
    seeder: Option<Arc<dyn AthanorSeeder>>,
}

impl Aqua {
    pub fn new(
        sanctum: Arc<Sanctum>,
        compendium: Arc<Compendium>,
        opus: Arc<Opus>,
        canvas: Arc<Canvas>,
        quota: Arc<dyn Quota>,
    ) -> Self {
        Self {
            engine: Engine {
                blobs: sanctum.store().blobs(quota),
                sanctum,
                compendium,
                opus,
                canvas,
                hand: Hand::default(),
            },
            seeder: None,
        }
    }

    /// The same, with `seeder` bringing each new athanor what a release
    /// ships of Aqua. Without one nothing is brought, and every athanor that
    /// is made stays owed it until a home opens with one.
    #[must_use]
    pub fn seeded_by(mut self, seeder: Arc<dyn AthanorSeeder>) -> Self {
        self.seeder = Some(seeder);
        self
    }

    /// The same, bringing each athanor what is `shipped` of Aqua, where a home
    /// is given a release at all.
    #[must_use]
    pub fn shipping(self, shipped: Option<seed::Shipped>) -> Self {
        let Some(shipped) = shipped else {
            return self;
        };
        let blobs = self.engine.blobs.clone();
        self.seeded_by(Arc::new(seed::Seeder::new(blobs, shipped)))
    }

    /// Settles what the last opening left undone. It runs before the Gate
    /// opens, and nothing of Aqua's is owed then: a turn the home was closed
    /// on is its person's row, which is entered by the turn's own carrying
    /// once the home is open (`start`).
    pub fn settle(&self) -> BoxFuture<'_, Result<(), Refusal>> {
        Box::pin(async { Ok(()) })
    }

    /// Starts what Aqua does by itself: its consumers, and the carrying on
    /// of every turn the home was closed on.
    pub fn start(&self) {
        consumers::start(&self.engine, self.seeder.clone());
        let engine = self.engine.clone();
        let tasks = self.engine.sanctum.tasks();
        tasks.effect(
            "aqua.recover",
            Box::pin(async move { engine.recovers().await }),
        );
    }
}

impl Engine {
    /// Takes over every turn that goes on and that nobody carries: each is
    /// entered by the fence it was left at, and goes on at the next. One
    /// that cannot be entered is its person's to end, or the next message's.
    /// A home that cannot write just now is tried again for a while, and
    /// what is left then is the next opening's.
    pub(crate) async fn recovers(&self) {
        let mut after = String::new();
        loop {
            let read = || {
                let from = after.clone();
                self.store().read(move |tx| {
                    let of = [
                        ("after", Value::Text(&from)),
                        ("limit", tables::integer(RECOVERED_AT_ONCE)),
                    ];
                    let going: Vec<LiveRow> = tx.home::<AquaTables>().many(LIVE_AFTER, of)?;
                    Ok::<_, Refusal>(going)
                })
            };
            let Ok(going) = engine::tries(read).await else {
                return;
            };
            let Some(last) = going.last() else {
                return;
            };
            after = last.turn.to_string();
            for live in going {
                if self.hand.has(Doing::Carrying(live.turn)) {
                    continue;
                }
                let (turn, person, standing) = (live.turn, live.person, live.standing);
                let claim = Execution::Turn {
                    turn,
                    fence: live.fence,
                };
                let takes = || {
                    let engine = self.clone();
                    self.store().write(Lane::Normal, move |tx| {
                        let sanctum = &engine.sanctum;
                        let grant = sanctum.enter_execution(tx, person, claim, standing)?;
                        engine.turns(tx, &tx.athanor(&grant)).recover(turn)
                    })
                };
                match engine::tries(takes).await {
                    Ok(Some(turn)) => self.start(turn),
                    Ok(None) => {}
                    // The home is closing, or cannot write for so long.
                    Err(why) if matches!(why.class, Class::NotOwner | Class::Unavailable) => {
                        return;
                    }
                    Err(_) => {}
                }
            }
        }
    }
}
