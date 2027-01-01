// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Aqua does about what happened elsewhere: each consumer reads the
//! records it is owed, and its reaction and its place are one commit. A
//! record gives no right: what a reaction enters, it enters by what Sanctum
//! says of the record's scope now, or by the turn's own carrying.

pub(crate) mod card;
mod fill;
mod next;
mod pressed;
mod purge;
mod seat;
pub(crate) mod standing;
mod wake;
mod work;

use std::sync::Arc;

use arca::{Consumer, ConsumerSpec};

use crate::engine::Engine;
use crate::seed::Shipped;

/// Every consumer of this crate, as the home's outbox is held to them.
pub(crate) const SPECS: [ConsumerSpec; 8] = [
    <fill::Fill as Consumer>::SPEC,
    <wake::Wake as Consumer>::SPEC,
    <work::Work as Consumer>::SPEC,
    <card::Settled as Consumer>::SPEC,
    <standing::Changes as Consumer>::SPEC,
    <seat::Seats as Consumer>::SPEC,
    <next::Next as Consumer>::SPEC,
    <purge::Purge as Consumer>::SPEC,
];

/// Starts every consumer, each as a task of its own name.
pub(crate) fn start(engine: &Engine, shipped: Option<Arc<Shipped>>) {
    let sanctum = &engine.sanctum;
    // A home that is given no release leaves every athanor that is made owed
    // one: `aqua.fill` begins with the first it is given.
    if let Some(shipped) = shipped {
        sanctum.consumes(fill::Fill::new(sanctum, shipped));
    }
    sanctum.consumes(wake::Wake(engine.clone()));
    sanctum.consumes(work::Work(engine.clone()));
    sanctum.consumes(card::Settled(engine.clone()));
    sanctum.consumes(standing::Changes(engine.clone()));
    sanctum.consumes(seat::Seats(engine.clone()));
    sanctum.consumes(next::Next(engine.clone()));
    sanctum.consumes(purge::Purge(sanctum.clone()));
}

/// Hands the consumer `name` the next record it is owed, for a test.
#[cfg(feature = "testkit")]
pub(crate) async fn deliver(
    engine: &Engine,
    shipped: Option<Arc<Shipped>>,
    name: &str,
) -> Result<arca::Delivery, arca::StoreError> {
    let (store, engine) = (engine.store().clone(), engine.clone());
    match name {
        "aqua.fill" => match shipped {
            Some(shipped) => {
                let fill = fill::Fill::new(&engine.sanctum, shipped);
                store.deliver(&Arc::new(fill)).await
            }
            None => Ok(arca::Delivery::Idle),
        },
        "aqua.wake" => store.deliver(&Arc::new(wake::Wake(engine))).await,
        "aqua.work" => store.deliver(&Arc::new(work::Work(engine))).await,
        "aqua.card" => store.deliver(&Arc::new(card::Settled(engine))).await,
        "aqua.standing" => store.deliver(&Arc::new(standing::Changes(engine))).await,
        "aqua.seat" => store.deliver(&Arc::new(seat::Seats(engine))).await,
        "aqua.next" => store.deliver(&Arc::new(next::Next(engine))).await,
        "aqua.purge" => store.deliver(&Arc::new(purge::Purge(engine.sanctum))).await,
        _ => Err(arca::StoreError::Internal),
    }
}

/// Has the consumer `name` give up on the next record it is owed, for a test.
#[cfg(feature = "testkit")]
pub(crate) async fn gives_up(engine: &Engine, name: &str) -> prima::Seq {
    use arca::testkit::gives_up;

    let store = engine.store();
    match name {
        "aqua.standing" => gives_up::<standing::Changes>(store).await,
        "aqua.seat" => gives_up::<seat::Seats>(store).await,
        _ => panic!("no test has {name} give up"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_consumer_keeps_its_place_in_these_tables() {
        arca::testkit::check_consumer::<fill::Fill>();
        arca::testkit::check_consumer::<wake::Wake>();
        arca::testkit::check_consumer::<work::Work>();
        arca::testkit::check_consumer::<card::Settled>();
        arca::testkit::check_consumer::<standing::Changes>();
        arca::testkit::check_consumer::<seat::Seats>();
        arca::testkit::check_consumer::<next::Next>();
        arca::testkit::check_consumer::<purge::Purge>();
    }
}
