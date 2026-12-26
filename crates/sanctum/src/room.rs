// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Room: whether the home takes on what a call asks for, once its caller may
//! ask for it.

use arca::{ReadTx, ReserveState, StoreError};
use prima::op::{Effect, Reduces};
use prima::{OpDecl, Refusal, Stage};

use crate::Core;
use crate::gate::Met;

/// Whether a home whose storage is as `reserve` says takes a call of `decl`.
/// A depleted one is read, and takes what only takes authority away. A card
/// is answered there too: whether the answer gives or takes is its card's to
/// say, where it is settled (`Tables::settles`).
fn stores(decl: &OpDecl, reserve: ReserveState) -> Result<(), Refusal> {
    let takes_nothing_on = decl.effect == Effect::Read
        || match decl.reduces_authority {
            Reduces::Yes | Reduces::ByCard => true,
            Reduces::No => false,
        };
    match reserve {
        ReserveState::Depleted if !takes_nothing_on => {
            Err(Refusal::from(StoreError::Depleted).at(Stage::Room))
        }
        ReserveState::Ok | ReserveState::Depleted => Ok(()),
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
