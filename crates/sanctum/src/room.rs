// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Room: whether the home takes on what a call asks for, once its caller may
//! ask for it.

use arca::{Lane, ReadTx, ReserveState, StoreError};
use prima::op::{Effect, Reduces};
use prima::{OpDecl, Refusal, Stage};

use crate::Core;
use crate::gate::Met;

/// Whether a home whose storage is as `reserve` says takes a call of `decl`.
/// A depleted one is read, and takes what only takes authority away. A card
/// is answered there too: whether the answer gives or takes is its card's to
/// say, where it is settled (`Tables::settles`). So is a call whose
/// arguments say which it does, which its owner holds to them (`lane`).
fn stores(decl: &OpDecl, reserve: ReserveState) -> Result<(), Refusal> {
    let takes_nothing_on = decl.effect == Effect::Read
        || match decl.reduces_authority {
            Reduces::Yes | Reduces::ByCard | Reduces::ByArguments => true,
            Reduces::No => false,
        };
    match reserve {
        ReserveState::Depleted if !takes_nothing_on => {
            Err(Refusal::from(StoreError::Depleted).at(Stage::Room))
        }
        ReserveState::Ok | ReserveState::Depleted => Ok(()),
    }
}

/// The lane a call is written in whose arguments say whether it only takes
/// authority away. One that does goes in the lane of such changes, which a
/// home whose storage is depleted still takes. Any other is refused there
/// as the Room step refuses a call that gives authority, before anything is
/// asked of anyone for it.
pub(crate) fn lane(core: &Core, only_takes_away: bool) -> Result<Lane, Refusal> {
    match (only_takes_away, core.store.reserve()) {
        (true, _) => Ok(Lane::Control),
        (false, ReserveState::Ok) => Ok(Lane::Normal),
        (false, ReserveState::Depleted) => Err(Refusal::from(StoreError::Depleted).at(Stage::Room)),
    }
}

/// Whether the home has room for the call `met`, of `decl`: in its storage,
/// and in how often its caller asks.
pub(crate) fn room(core: &Core, tx: &ReadTx<'_>, decl: &OpDecl, met: &Met) -> Result<(), Refusal> {
    stores(decl, core.store.reserve())?;
    match &met.tried {
        Some(tried) => core.judge.may(&core.rows(tx), tried, tx.now()),
        None => Ok(()),
    }
}
