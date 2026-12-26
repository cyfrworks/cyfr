// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Room: whether the home takes on what a call asks for, once its caller may
//! ask for it.

use arca::{ReadTx, ReserveState, StoreError};
use prima::op::{Effect, Reduces};
use prima::{AthanorId, OpDecl, Refusal, Stage};
use serde_json::value::RawValue;

use crate::Core;
use crate::gate::Met;
use crate::ops::channel::ChannelUpdateArgs;
use crate::ops::pairing::{PairingSettleArgs, PairingSettleArgsVerdict as Verdict};
use crate::ops::vault::VaultUpdateArgs;
use crate::rows::EntryRow;
use crate::tables::Rows;

/// Whether a call of `decl` with the arguments `said`, by whoever enters
/// `athanor`, only takes authority away. Most operations do or do not by
/// their declaration. Of those whose arguments decide, a call that says
/// anything that gives, or says nothing to take, does not. Pausing a chat
/// does, and taking back that it may allow once; so does refusing a device,
/// and so does naming nothing but where a credential of theirs may be sent,
/// narrower than it is. It is asked once for each call, before the call is
/// written down or counted, and whoever answers the call writes in the lane
/// that answer gives it (`Admitted::lane`).
pub(crate) fn only_takes_away(
    rows: &Rows<'_, '_>,
    decl: &OpDecl,
    athanor: AthanorId,
    said: &RawValue,
) -> Result<bool, Refusal> {
    let by_arguments = match decl.reduces_authority {
        Reduces::Yes => return Ok(true),
        Reduces::No | Reduces::ByCard => return Ok(false),
        Reduces::ByArguments => decl.name.as_str(),
    };
    let said = said.get();
    Ok(match by_arguments {
        "channel.update" => serde_json::from_str::<ChannelUpdateArgs>(said).is_ok_and(|args| {
            let gives = args.paused == Some(false) || args.allow_once == Some(true);
            let takes = args.paused == Some(true) || args.allow_once == Some(false);
            takes && !gives
        }),
        "pairing.settle" => serde_json::from_str::<PairingSettleArgs>(said)
            .is_ok_and(|args| args.verdict == Verdict::Refuse),
        "vault.update" => match serde_json::from_str::<VaultUpdateArgs>(said) {
            Ok(VaultUpdateArgs {
                entry,
                name: None,
                default: None,
                destination: Some(to),
            }) => {
                let theirs = |row: &EntryRow| row.live() && row.athanor == athanor;
                let narrower = |row: EntryRow| {
                    to.is_within(&row.destination) && !row.destination.is_within(&to)
                };
                rows.entry(entry)?.filter(theirs).is_some_and(narrower)
            }
            Ok(_) | Err(_) => false,
        },
        _ => false,
    })
}

/// Whether a home whose storage is as `reserve` says takes a call of `decl`,
/// which `reduces` authority or does not (`only_takes_away`). A depleted
/// one is read, and takes what only takes authority away. A card is
/// answered there too: whether the answer gives or takes is its card's to
/// say, where it is settled (`Tables::settles`).
fn stores(decl: &OpDecl, reduces: bool, reserve: ReserveState) -> Result<(), Refusal> {
    let takes_nothing_on =
        decl.effect == Effect::Read || reduces || decl.reduces_authority == Reduces::ByCard;
    match reserve {
        ReserveState::Depleted if !takes_nothing_on => {
            Err(Refusal::from(StoreError::Depleted).at(Stage::Room))
        }
        ReserveState::Ok | ReserveState::Depleted => Ok(()),
    }
}

/// Whether the home has room for the call `met`, of `decl`: in its storage,
/// and in how often its caller asks. One that only takes authority away is
/// asked for as often as anyone likes.
pub(crate) fn room(
    core: &Core,
    tx: &ReadTx<'_>,
    decl: &OpDecl,
    met: &Met,
    reduces: bool,
) -> Result<(), Refusal> {
    stores(decl, reduces, core.store.reserve())?;
    match &met.tried {
        Some(tried) if !reduces => core.judge.may(&core.rows(tx), tried, tx.now()),
        Some(_) | None => Ok(()),
    }
}
