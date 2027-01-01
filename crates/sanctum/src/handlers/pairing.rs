// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A person's devices: which of them wait, and which are let in. None is let in
//! from here: its person does that on the device itself (`letting`).

use arca::Lane;
use prima::Refusal;
use prima::task::BoxFuture;

use super::session::MAX_LISTED;
use crate::devices::{NO_DEVICE, is_removed, refuses, removes};
use crate::door::expect;
use crate::link::{self, By};
use crate::ops::pairing::{Expected, ExpectedBy, Links, Waiting};
use crate::ops::{
    PairingExpect, PairingExpectAnswer, PairingHandlers, PairingRefuse, PairingRefuseAnswer,
    PairingRemove, PairingRemoveAnswer, PairingWaiting, PairingWaitingAnswer,
};
use crate::rows::DeviceState;
use crate::{Admitted, Repeat, Sanctum, ways};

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
            let by = (By::You, call.args().open);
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

    fn refuse(
        &self,
        call: Admitted<PairingRefuse>,
    ) -> BoxFuture<'_, Result<PairingRefuseAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(call.lane(), move |tx| {
            drop(call.enter(tx)?);
            let device = call.args().device.clone();
            refuses(&core, tx, &call.found(), &device)?;
            Ok(PairingRefuseAnswer::Refused { device })
        }))
    }

    fn refuse_repeat(
        &self,
        call: Repeat<PairingRefuse>,
    ) -> BoxFuture<'_, Result<PairingRefuseAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            call.read(tx)?;
            let device = call.args().device.clone();
            let is_out = is_removed(&core.rows(tx), call.person(), &device)?;
            let answer = PairingRefuseAnswer::Refused { device };
            is_out
                .then_some(answer)
                .ok_or(Repeat::<PairingRefuse>::unanswerable())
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
