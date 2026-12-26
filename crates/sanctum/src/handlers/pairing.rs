// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A person's devices: which of them wait, and which are let in.

use arca::Lane;
use prima::Refusal;
use prima::task::BoxFuture;

use super::session::MAX_LISTED;
use crate::devices::{is, lets_go, lets_in};
use crate::ops::pairing::{PairingSettleArgsVerdict as Verdict, Waiting};
use crate::ops::{
    PairingHandlers, PairingReadmit, PairingReadmitAnswer, PairingRemove, PairingRemoveAnswer,
    PairingSettle, PairingSettleAnswer, PairingWaiting, PairingWaitingAnswer,
};
use crate::rows::DeviceState;
use crate::{Admitted, Repeat, Sanctum};

fn settled(verdict: Verdict, device: String) -> PairingSettleAnswer {
    match verdict {
        Verdict::Admit => PairingSettleAnswer::Admitted { device },
        Verdict::Refuse => PairingSettleAnswer::Refused { device },
    }
}

impl PairingHandlers for Sanctum {
    fn readmit(
        &self,
        call: Admitted<PairingReadmit>,
    ) -> BoxFuture<'_, Result<PairingReadmitAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(Lane::Normal, move |tx| {
            drop(call.enter(tx)?);
            let device = call.args().device.clone();
            // Everything that could refuse the change has, once it is made.
            // The signature is used up in the commit that makes it.
            lets_in(&core, tx, &call, &device, DeviceState::Removed)?;
            drop(call.consume_confirmation(tx)?);
            Ok(PairingReadmitAnswer::Readmitted { device })
        }))
    }

    fn readmit_repeat(
        &self,
        call: Repeat<PairingReadmit>,
    ) -> BoxFuture<'_, Result<PairingReadmitAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            call.read(tx)?;
            let device = call.args().device.clone();
            let is_in = is(
                &core.rows(tx),
                call.person(),
                &device,
                DeviceState::Admitted,
            )?;
            let answer = PairingReadmitAnswer::Readmitted { device };
            is_in
                .then_some(answer)
                .ok_or(Repeat::<PairingReadmit>::unanswerable())
        }))
    }

    fn remove(
        &self,
        call: Admitted<PairingRemove>,
    ) -> BoxFuture<'_, Result<PairingRemoveAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(Lane::Control, move |tx| {
            // The signature is used up before the device ends: the session
            // it was given in may be one the device unlocked.
            drop(call.consume_confirmation(tx)?);
            let device = call.args().device.clone();
            lets_go(&core, tx, call.person(), &device, DeviceState::Admitted)?;
            Ok(PairingRemoveAnswer::Removed { device })
        }))
    }

    fn remove_repeat(
        &self,
        call: Repeat<PairingRemove>,
    ) -> BoxFuture<'_, Result<PairingRemoveAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            call.read(tx)?;
            let device = call.args().device.clone();
            let is_out = is(&core.rows(tx), call.person(), &device, DeviceState::Removed)?;
            let answer = PairingRemoveAnswer::Removed { device };
            is_out
                .then_some(answer)
                .ok_or(Repeat::<PairingRemove>::unanswerable())
        }))
    }

    fn settle(
        &self,
        call: Admitted<PairingSettle>,
    ) -> BoxFuture<'_, Result<PairingSettleAnswer, Refusal>> {
        let core = self.core.clone();
        // A refusal only takes away, and a depleted home takes it.
        let only_takes_away = call.args().verdict == Verdict::Refuse;
        Box::pin(async move {
            let lane = crate::room::lane(&core, only_takes_away)?;
            let settled = self.core.store.write(lane, move |tx| {
                drop(call.enter(tx)?);
                let (device, verdict) = (call.args().device.clone(), call.args().verdict);
                let waiting = DeviceState::Waiting;
                match verdict {
                    Verdict::Admit => lets_in(&core, tx, &call, &device, waiting)?,
                    Verdict::Refuse => lets_go(&core, tx, call.person(), &device, waiting)?,
                }
                Ok(settled(verdict, device))
            });
            settled.await
        })
    }

    fn settle_repeat(
        &self,
        call: Repeat<PairingSettle>,
    ) -> BoxFuture<'_, Result<PairingSettleAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            call.read(tx)?;
            let (device, verdict) = (call.args().device.clone(), call.args().verdict);
            let state = match verdict {
                Verdict::Admit => DeviceState::Admitted,
                Verdict::Refuse => DeviceState::Removed,
            };
            let stands = is(&core.rows(tx), call.person(), &device, state)?;
            let answer = settled(verdict, device);
            stands
                .then_some(answer)
                .ok_or(Repeat::<PairingSettle>::unanswerable())
        }))
    }

    fn waiting(
        &self,
        call: Admitted<PairingWaiting>,
    ) -> BoxFuture<'_, Result<PairingWaitingAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            drop(call.enter(tx)?);
            let mut devices = core.rows(tx).devices_of(call.person())?;
            devices.retain(|row| row.state == DeviceState::Waiting);
            devices.sort_by_key(|row| std::cmp::Reverse(row.at));
            let devices = devices.into_iter().take(MAX_LISTED).map(|row| Waiting {
                at: row.at,
                device: row.kid.to_string(),
                name: row.name,
            });
            Ok(PairingWaitingAnswer::Waiting {
                devices: devices.collect(),
            })
        }))
    }
}
