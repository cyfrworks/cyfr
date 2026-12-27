// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `aqua.fill`: gives each athanor what the release ships of Aqua, as it is
//! made and, where any of it is new, at each opening of the home. The rows and
//! this consumer's place are one commit.
//!
//! A reaction writes rows and waits for nothing, and bytes are staged before
//! a row can take them. So one that finds none staged asks for them and
//! refuses its record, which comes again: `run` stops handing records out,
//! stages them, and goes on. A record that is refused so often for want of
//! bytes that cannot be staged is given up on as any other is.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use arca::{Consumer, ConsumerSpec, Delivered, Delivery, Reaction, Store, StoreError, WriteTx};
use prima::task::{BoxFuture, Canceller, Exit, Token};
use prima::{AthanorId, Class, Reason, Refusal};
use sanctum::{ATHANOR_FOLLOW, ATHANOR_MADE, Entered, Following, Sanctum, Unfollowed, has_no_room};

use super::seed_hook::AthanorSeeder;
use crate::Aqua;
use crate::crew::{Crew, Seeding};
use crate::tables::{AquaTables, CURSORS, GIVEN_UP};

/// Rows were to take bytes that nobody had staged for them.
const NOT_STAGED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("aqua_seed_not_staged"),
    "What is to be stored is not there yet.",
);

fn lock<T>(of: &Mutex<T>) -> MutexGuard<'_, T> {
    of.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Aqua {
    /// Has every athanor that is owed one of `owed` follow what the release
    /// ships of Aqua, each in a commit of its own, and answers once
    /// `aqua.fill` has passed them all: how many of them had no room for what
    /// is new. It runs before the consumer itself is started, which goes on
    /// from there. With nobody to bring anything there is nothing to follow.
    pub async fn brings(&self, owed: &Following) -> Result<usize, Unfollowed> {
        let Some(seeder) = &self.seeder else {
            return Ok(0);
        };
        let fill = Fill::new(&self.engine.sanctum, seeder.clone());
        while owed.goes_on(Fill::SPEC.name, fill.next().await).await? {}
        Ok(fill.full.load(Ordering::Relaxed))
    }
}

/// What came of staging for an athanor.
type Staged = (AthanorId, Result<Option<Seeding>, Refusal>);

pub(crate) struct Fill {
    sanctum: Arc<Sanctum>,
    /// Who brings what is shipped.
    seeder: Arc<dyn AthanorSeeder>,
    /// The athanor whose bytes are asked for.
    wanted: Mutex<Option<AthanorId>>,
    /// What is there for the next reaction, and for no later one.
    ready: Mutex<Option<Staged>>,
    /// Stops the handing out of records.
    stop: Mutex<Option<Canceller>>,
    /// How many athanors were left as they are, with no room for what is new.
    full: Arc<AtomicUsize>,
}

impl Fill {
    fn new(sanctum: &Arc<Sanctum>, seeder: Arc<dyn AthanorSeeder>) -> Arc<Self> {
        Arc::new(Self {
            sanctum: sanctum.clone(),
            seeder,
            wanted: Mutex::default(),
            ready: Mutex::default(),
            stop: Mutex::default(),
            full: Arc::default(),
        })
    }

    pub(crate) fn start(sanctum: &Arc<Sanctum>, seeder: Arc<dyn AthanorSeeder>) {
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
            // It ended by itself where nothing is asked for: the home is
            // closing.
            if token.is_cancelled() || !self.stages().await {
                return;
            }
        }
    }

    /// Hands it the next record it is owed, with whatever that asks to have
    /// staged.
    async fn next(self: &Arc<Self>) -> Result<Delivery, StoreError> {
        loop {
            match self.store().deliver(self).await? {
                Delivery::Failed(..) if self.stages().await => {}
                delivery => return Ok(delivery),
            }
        }
    }

    /// Has what a reaction asked for staged, and says whether one did.
    async fn stages(&self) -> bool {
        let Some(athanor) = lock(&self.wanted).take() else {
            return false;
        };
        let staged = self.seeder.stage(athanor).await;
        *lock(&self.ready) = Some((athanor, staged));
        true
    }

    /// Hands it the next record it is owed, for a test.
    #[cfg(feature = "testkit")]
    pub(crate) async fn deliver(
        sanctum: &Arc<Sanctum>,
        seeder: Arc<dyn AthanorSeeder>,
    ) -> Result<Delivery, StoreError> {
        Self::new(sanctum, seeder).next().await
    }
}

impl Consumer for Fill {
    type Domain = AquaTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "aqua.fill",
        subscribes: &[ATHANOR_MADE, ATHANOR_FOLLOW],
        cursors: CURSORS,
        parked: GIVEN_UP,
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let entered = self.sanctum.reactions().enter(tx, record)?;
        let Entered::Athanor(grant) = entered else {
            return Ok(Reaction::Done);
        };
        let rows = tx.athanor(&grant);
        let follows = record.is(ATHANOR_FOLLOW);
        let ready = lock(&self.ready).take();
        let ready = ready.filter(|(athanor, _)| *athanor == grant.athanor());
        match ready.map(|(_, staged)| staged) {
            // Whoever is full keeps what they have, and nobody waits for them.
            Some(Err(why)) if follows && has_no_room(&why) => {
                let full = self.full.clone();
                tx.after_commit(move || {
                    full.fetch_add(1, Ordering::Relaxed);
                });
            }
            Some(staged) => {
                if let Some(seeding) = staged? {
                    Crew::seed(&rows, seeding)?;
                }
            }
            None if follows && self.seeder.is_held(&rows)? => {}
            None => {
                *lock(&self.wanted) = Some(grant.athanor());
                if let Some(stop) = lock(&self.stop).take() {
                    stop.cancel();
                }
                return Err(NOT_STAGED);
            }
        }
        Ok(Reaction::Done)
    }
}
