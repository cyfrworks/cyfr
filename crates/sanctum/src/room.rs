// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Room: whether the home takes on what a call asks for, once its caller may
//! ask for it.

use arca::{ReadTx, ReserveState, StoreError};
use prima::op::{Effect, Reduces};
use prima::{OpDecl, Refusal, Stage};
use serde_json::value::RawValue;

use crate::gate::{Found, Met};
use crate::ops::channel::ChannelUpdateArgs;
use crate::ops::pairing::{PairingSettleArgs, PairingSettleArgsVerdict as Verdict};
use crate::ops::system::{SystemSettleArgs, Verdict as Said};
use crate::ops::vault::VaultUpdateArgs;
use crate::rows::DeviceState;
use crate::tables::Rows;
use crate::{Core, channels, devices, handlers};

/// Whether a call of `decl` with the arguments `said`, by the caller that
/// was `found`, only takes authority away. Most operations do or do not by
/// their declaration. Of those whose arguments decide, a call does where it
/// says nothing that gives and takes something from what is the caller's
/// own as it stands: it pauses a chat of theirs that acts or takes back
/// that one may allow once, refuses a device of theirs that waits, or names
/// nothing but where a credential of theirs may be sent, narrower than it
/// is. A call that names what is anyone else's, what never was or what it
/// would leave as it is takes nothing away, whatever it says: it is counted
/// and held to the home's room as any other. It is asked once for each
/// call, before the call is written down or counted, and whoever answers
/// the call writes in the lane that answer gives it (`Admitted::lane`).
pub(crate) fn only_takes_away(
    rows: &Rows<'_, '_>,
    decl: &OpDecl,
    found: &Found,
    said: &RawValue,
) -> Result<bool, Refusal> {
    let by_arguments = match decl.reduces_authority {
        Reduces::Yes => return Ok(true),
        Reduces::No | Reduces::ByCard => return Ok(false),
        Reduces::ByArguments => decl.name.as_str(),
    };
    let said = said.get();
    match by_arguments {
        "channel.update" => match serde_json::from_str::<ChannelUpdateArgs>(said) {
            Ok(args) => channels::only_takes_away(rows, found.athanor, &args),
            Err(_) => Ok(false),
        },
        "pairing.settle" => match serde_json::from_str::<PairingSettleArgs>(said) {
            Ok(args) if args.verdict == Verdict::Refuse => {
                devices::is(rows, found.person, &args.device, DeviceState::Waiting)
            }
            Ok(_) | Err(_) => Ok(false),
        },
        "vault.update" => match serde_json::from_str::<VaultUpdateArgs>(said) {
            Ok(VaultUpdateArgs {
                entry,
                name: None,
                default: None,
                destination: Some(to),
            }) => handlers::narrows(rows, found.athanor, entry, &to),
            Ok(_) | Err(_) => Ok(false),
        },
        _ => Ok(false),
    }
}

/// The same of a call that nothing else is held by: an answer to a card takes
/// away where it says no, whichever card it is.
pub(crate) fn only_says_no(
    rows: &Rows<'_, '_>,
    decl: &OpDecl,
    found: &Found,
    said: &RawValue,
) -> Result<bool, Refusal> {
    if decl.reduces_authority != Reduces::ByCard {
        return only_takes_away(rows, decl, found, said);
    }
    let answer = serde_json::from_str::<SystemSettleArgs>(said.get());
    let verdict = answer.ok().map(|answer| answer.verdict);
    Ok(matches!(verdict, Some(Said::Deny | Said::Cancel)))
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
