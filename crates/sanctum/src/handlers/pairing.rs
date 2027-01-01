// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A person's devices: which of them wait, and which are let in.

use arca::Lane;
use prima::Refusal;
use prima::task::BoxFuture;

use super::session::MAX_LISTED;
use crate::devices::{NO_DEVICE, is, is_removed, lets_in, refuses, removes};
use crate::door::expect;
use crate::link::{self, By};
use crate::ops::pairing::{
    Expected, ExpectedBy, Links, PairingSettleArgsVerdict as Verdict, Waiting,
};
use crate::ops::{
    PairingExpect, PairingExpectAnswer, PairingHandlers, PairingReadmit, PairingReadmitAnswer,
    PairingRemove, PairingRemoveAnswer, PairingSettle, PairingSettleAnswer, PairingWaiting,
    PairingWaitingAnswer,
};
use crate::rows::DeviceState;
use crate::{Admitted, Repeat, Sanctum, ways};

fn settled(verdict: Verdict, device: String) -> PairingSettleAnswer {
    match verdict {
        Verdict::Admit => PairingSettleAnswer::Admitted { device },
        Verdict::Refuse => PairingSettleAnswer::Refused { device },
    }
}

impl PairingHandlers for Sanctum {
    fn expect(
        &self,
        call: Admitted<PairingExpect>,
    ) -> BoxFuture<'_, Result<PairingExpectAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(Lane::Normal, move |tx| {
            drop(call.enter(tx)?);
            let rows = core.rows(tx);
            let person = rows.person(call.person())?.ok_or(NO_DEVICE)?;
            let by = call.args().open.then_some(By::You);
            let (_, expected) = expect(&core, tx, &person.account, by)?;
            let Some(link::Expected { until, .. }) = expected else {
                return Ok(PairingExpectAnswer::CalledOff {});
            };
            let ways::Links {
                app,
                browser,
                network,
            } = core.links(&rows, None)?;
            Ok(PairingExpectAnswer::Expected {
                expires_at: until,
                links: Links {
                    app,
                    browser,
                    network,
                },
            })
        }))
    }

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
            removes(&core, tx, &call.found(), &device)?;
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
            let is_out = is_removed(&core.rows(tx), call.person(), &device)?;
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
        Box::pin(self.core.store.write(call.lane(), move |tx| {
            drop(call.enter(tx)?);
            let (device, verdict) = (call.args().device.clone(), call.args().verdict);
            match verdict {
                Verdict::Admit => lets_in(&core, tx, &call, &device, DeviceState::Waiting)?,
                Verdict::Refuse => refuses(&core, tx, &call.found(), &device)?,
            }
            Ok(settled(verdict, device))
        }))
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
            let rows = core.rows(tx);
            let person = rows.person(call.person())?.ok_or(NO_DEVICE)?;
            let expected = core.link.expected(&person.account, tx.now().0);
            let mut devices = rows.devices_of(person.id)?;
            devices.retain(|row| row.state == DeviceState::Waiting);
            devices.sort_by_key(|row| std::cmp::Reverse(row.at));
            let devices = devices.into_iter().take(MAX_LISTED).map(|row| Waiting {
                at: row.at,
                device: row.kid.to_string(),
                name: row.name,
            });
            Ok(PairingWaitingAnswer::Waiting {
                devices: devices.collect(),
                expected: expected.map(|it| Expected {
                    at: it.at,
                    until: it.until,
                    by: match it.by {
                        By::You => ExpectedBy::You,
                        By::Administrator => ExpectedBy::Administrator,
                        By::Server => ExpectedBy::Server,
                    },
                }),
            })
        }))
    }
}
