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

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use arca::{Consumer, ConsumerSpec, Delivered, Delivery, Reaction, Store, StoreError, WriteTx};
use prima::task::{BoxFuture, Canceller, Exit, Token};
use prima::{AthanorId, Refusal};
use sanctum::{
    ATHANOR_FOLLOW, ATHANOR_MADE, Bringing, Entered, Followed, Following, Sanctum, Unfollowed,
};

use super::seed_hook::AthanorSeeder;
use crate::Aqua;
use crate::crew::{Crew, NOT_STAGED, Seeding};
use crate::tables::{AquaTables, CURSORS, GIVEN_UP};

fn lock<T>(of: &Mutex<T>) -> MutexGuard<'_, T> {
    of.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Aqua {
    /// Has every athanor that is owed one of `owed` follow what the release
    /// ships of Aqua, each in a commit of its own, and answers what came of it
    /// once `aqua.fill` has passed them all. It runs before the consumer itself
    /// is started, which goes on from there. With nobody to bring anything
    /// there is nothing to follow.
    pub async fn brings(&self, owed: &Following) -> Result<Followed, Unfollowed> {
        let Some(seeder) = &self.seeder else {
            return Ok(Followed::default());
        };
        let fill = Fill::new(&self.engine.sanctum, seeder.clone());
        owed.passed_by(Fill::SPEC.name, &fill.came, || fill.next())
            .await
    }
}

/// What came of staging for an athanor.
type Staged = (AthanorId, Result<Seeding, Refusal>);

pub(crate) struct Fill {
    sanctum: Arc<Sanctum>,
    /// Who brings what is shipped.
    seeder: Arc<dyn AthanorSeeder>,
    /// The athanor whose bytes are asked for, and of which files.
    wanted: Mutex<Option<(AthanorId, Vec<String>)>>,
    /// What is there for the next reaction, and for no later one.
    ready: Mutex<Option<Staged>>,
    /// Stops the handing out of records.
    stop: Mutex<Option<Canceller>>,
    /// What came of the release in each athanor that follows it.
    came: Arc<Bringing>,
}

impl Fill {
    fn new(sanctum: &Arc<Sanctum>, seeder: Arc<dyn AthanorSeeder>) -> Arc<Self> {
        Arc::new(Self {
            sanctum: sanctum.clone(),
            seeder,
            wanted: Mutex::default(),
            ready: Mutex::default(),
            stop: Mutex::default(),
            came: Arc::default(),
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
        let wanted = lock(&self.wanted).take();
        let Some((athanor, lacks)) = wanted else {
            return false;
        };
        let staged = self.seeder.stage(athanor, lacks).await;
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
        match self.fills(tx, record) {
            Ok(Some(reaction)) => Ok(reaction),
            // It has not failed: it comes again with what it asked for.
            Ok(None) => Err(NOT_STAGED),
            Err(why) => {
                if record.is(ATHANOR_FOLLOW) {
                    self.came.fails(record.seq(), &why);
                }
                Err(why)
            }
        }
    }
}

impl Fill {
    /// Gives the athanor `record` is of what it lacks. None where nothing of
    /// that is staged, and it asked for the bytes.
    fn fills<'x>(
        &self,
        tx: &WriteTx<'x>,
        record: &Delivered<'x>,
    ) -> Result<Option<Reaction>, Refusal> {
        let entered = self.sanctum.reactions().enter(tx, record)?;
        let Entered::Athanor(grant) = entered else {
            return Ok(Some(Reaction::Done));
        };
        let rows = tx.athanor(&grant);
        let follows = record.is(ATHANOR_FOLLOW);
        let athanor = grant.athanor();
        let ready = lock(&self.ready).take();
        let ready = ready.filter(|(of, _)| *of == athanor);
        match ready.map(|(_, staged)| staged) {
            // Whoever there is no room for keeps what they have, and nobody
            // waits for them.
            Some(Err(why)) if follows && self.came.passes(tx, athanor, &why) => {
                return Ok(Some(Reaction::Done));
            }
            Some(staged) => Crew::seed(&rows, staged?)?,
            None => {
                if let Some(lacks) = self.seeder.lacks(&rows)? {
                    *lock(&self.wanted) = Some((athanor, lacks));
                    if let Some(stop) = lock(&self.stop).take() {
                        stop.cancel();
                    }
                    return Ok(None);
                }
            }
        }
        if follows {
            self.came.brings(tx, athanor);
        }
        Ok(Some(Reaction::Done))
    }
}
