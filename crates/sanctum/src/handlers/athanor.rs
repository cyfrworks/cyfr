// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who a person is here, how their athanor stands, and erasing what
//! someone who was removed left behind.

use arca::Lane;
use prima::identity::directory::Name;
use prima::task::BoxFuture;
use prima::{Class, Reason, Refusal};

use crate::door::erase;
use crate::ops::athanor::AthanorGetAthanorState;
use crate::ops::{AthanorErase, AthanorEraseAnswer, AthanorGet, AthanorGetAnswer, AthanorHandlers};
use crate::rows::AthanorState;
use crate::{Admitted, Repeat, Sanctum};

const NO_ATHANOR: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("person_without_athanor"),
    "Something went wrong.",
);

impl AthanorHandlers for Sanctum {
    fn get(&self, call: Admitted<AthanorGet>) -> BoxFuture<'_, Result<AthanorGetAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            let grant = call.enter(tx)?;
            let rows = core.rows(tx);
            let person = rows.person(call.person())?.ok_or(NO_ATHANOR)?;
            let athanor = rows.athanor(grant.athanor())?.ok_or(NO_ATHANOR)?;
            let state = match athanor.state {
                AthanorState::Live => AthanorGetAthanorState::Live,
                AthanorState::Archived => AthanorGetAthanorState::Archived,
                AthanorState::Purging => AthanorGetAthanorState::Purging,
            };
            Ok(AthanorGetAnswer::Athanor {
                account: person.account.clone(),
                administrator: person.administrator,
                athanor: athanor.id,
                bytes: rows.stored(athanor.id)?,
                invited_by: rows.invited_by(person.id)?.map(Name::into_text),
                name: rows.name(person.id)?.map(Name::into_text),
                name_read: rows.name_answered(person.id)?,
                person: person.id,
                state,
            })
        }))
    }

    fn erase(
        &self,
        call: Admitted<AthanorErase>,
    ) -> BoxFuture<'_, Result<AthanorEraseAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(Lane::Control, move |tx| {
            drop(call.enter(tx)?);
            let account = erase(&core, tx, &call.args().account)?;
            // The signature is used up in the commit that begins it.
            drop(call.consume_confirmation(tx)?);
            Ok(AthanorEraseAnswer::Erasing { account })
        }))
    }

    fn erase_repeat(
        &self,
        call: Repeat<AthanorErase>,
    ) -> BoxFuture<'_, Result<AthanorEraseAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            call.stands(tx)?;
            let rows = core.rows(tx);
            // It is being erased, or it is gone: either way it was begun.
            let person = rows.person_of(&call.args().account)?;
            let person = person.ok_or(Repeat::<AthanorErase>::unanswerable())?;
            let left = rows.athanor_of(person.id)?;
            if left.is_none_or(|athanor| athanor.state == AthanorState::Purging) {
                Ok(AthanorEraseAnswer::Erasing {
                    account: person.account,
                })
            } else {
                Err(Repeat::<AthanorErase>::unanswerable())
            }
        }))
    }
}
