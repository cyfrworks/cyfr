// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `aqua.fill`: gives each athanor what the release ships of Aqua, as it is
//! made. The rows and this consumer's place are one commit.
//!
//! A reaction writes rows and waits for nothing, and bytes are staged before
//! a row can take them. So one that finds none staged asks for them and has
//! its record come again: `run` stops handing records out, stages them, and
//! goes on.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use arca::{Consumer, ConsumerSpec, Delivered, Reaction, Store, WriteTx};
use prima::task::{BoxFuture, Canceller, Exit, Token};
use prima::{AthanorId, Refusal};
use sanctum::{ATHANOR_MADE, Entered, Sanctum};

use super::seed_hook::AthanorSeeder;
use crate::crew::{Crew, Seeding};
use crate::tables::{AquaTables, CURSORS, GIVEN_UP};

fn lock<T>(of: &Mutex<T>) -> MutexGuard<'_, T> {
    of.lock().unwrap_or_else(PoisonError::into_inner)
}

pub(crate) struct Fill {
    sanctum: Arc<Sanctum>,
    /// Who brings what is shipped. None brings nothing.
    seeder: Option<Arc<dyn AthanorSeeder>>,
    /// The athanor whose bytes are asked for.
    wanted: Mutex<Option<AthanorId>>,
    ready: Mutex<BTreeMap<AthanorId, Result<Option<Seeding>, Refusal>>>,
    /// Stops the handing out of records.
    stop: Mutex<Option<Canceller>>,
}

impl Fill {
    fn new(sanctum: &Arc<Sanctum>, seeder: Option<Arc<dyn AthanorSeeder>>) -> Arc<Self> {
        Arc::new(Self {
            sanctum: sanctum.clone(),
            seeder,
            wanted: Mutex::default(),
            ready: Mutex::default(),
            stop: Mutex::default(),
        })
    }

    pub(crate) fn start(sanctum: &Arc<Sanctum>, seeder: Option<Arc<dyn AthanorSeeder>>) {
        let fill = Self::new(sanctum, seeder);
        let work = move |token: Token| -> BoxFuture<'static, Exit> {
            let fill = fill.clone();
            Box::pin(async move {
                fill.run(&token).await;
                Exit::Done
            })
        };
        sanctum.tasks().run(Self::SPEC.name, Box::new(work));
    }

    fn store(&self) -> &Store {
        self.sanctum.store()
    }

    async fn run(self: Arc<Self>, token: &Token) {
        loop {
            let (stop, stopped) = Token::new();
            *lock(&self.stop) = Some(stop);
            let either = token.or(&stopped);
            self.store().consume(self.clone(), either).await;
            let wanted = lock(&self.wanted).take();
            // It ended by itself: the home is closing.
            let Some(athanor) = wanted.filter(|_| !token.is_cancelled()) else {
                return;
            };
            self.stages(athanor).await;
        }
    }

    /// Has what `athanor` is to be given staged, for the reaction that
    /// asked for it.
    async fn stages(&self, athanor: AthanorId) {
        let staged = match &self.seeder {
            Some(seeder) => seeder.stage(athanor).await,
            None => Ok(None),
        };
        lock(&self.ready).insert(athanor, staged);
    }

    /// Hands it the next record it is owed, with whatever that asks to have
    /// staged, for a test.
    #[cfg(feature = "testkit")]
    pub(crate) async fn deliver(
        sanctum: &Arc<Sanctum>,
        seeder: Option<Arc<dyn AthanorSeeder>>,
    ) -> Result<arca::Delivery, arca::StoreError> {
        let fill = Self::new(sanctum, seeder);
        loop {
            let delivery = fill.store().deliver(&fill).await?;
            let Some(athanor) = lock(&fill.wanted).take() else {
                return Ok(delivery);
            };
            fill.stages(athanor).await;
        }
    }
}

impl Consumer for Fill {
    type Domain = AquaTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "aqua.fill",
        subscribes: &[ATHANOR_MADE],
        cursors: CURSORS,
        parked: GIVEN_UP,
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let entered = self.sanctum.reactions().enter(tx, record)?;
        let Entered::Athanor(grant) = entered else {
            return Ok(Reaction::Done);
        };
        if self.seeder.is_none() {
            return Ok(Reaction::Done);
        }
        let ready = lock(&self.ready).remove(&grant.athanor());
        let Some(staged) = ready else {
            *lock(&self.wanted) = Some(grant.athanor());
            if let Some(stop) = lock(&self.stop).take() {
                stop.cancel();
            }
            return Ok(Reaction::More);
        };
        // What could not be staged fails the record, which is owed again.
        if let Some(seeding) = staged? {
            Crew::seed(&tx.athanor(&grant), seeding)?;
        }
        Ok(Reaction::Done)
    }
}
