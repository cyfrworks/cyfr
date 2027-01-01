// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Invitations into the home.

use arca::Lane;
use prima::Refusal;
use prima::device::wire::Admission;
use prima::secret::Secret;
use prima::task::BoxFuture;

use crate::door::{Invited, invite, uninvite};
use crate::ops::invitation::Links;
use crate::ops::{
    InvitationCreate, InvitationCreateAnswer, InvitationHandlers, InvitationRevoke,
    InvitationRevokeAnswer,
};
use crate::{Admitted, Sanctum, ways};

impl InvitationHandlers for Sanctum {
    fn create(
        &self,
        call: Admitted<InvitationCreate>,
    ) -> BoxFuture<'_, Result<InvitationCreateAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(Lane::Normal, move |tx| {
            drop(call.enter(tx)?);
            let Invited {
                id,
                code,
                expires_at,
            } = invite(&core, tx, call.person(), &call.args().label)?;
            let brings = Admission::Invitation(Secret::new(code.clone()));
            let ways::Links {
                app,
                browser,
                network,
            } = core.links(&core.rows(tx), Some(&brings))?;
            Ok(InvitationCreateAnswer::Invited {
                code,
                expires_at,
                invitation: id,
                links: Links {
                    app,
                    browser,
                    network,
                },
            })
        }))
    }

    fn revoke(
        &self,
        call: Admitted<InvitationRevoke>,
    ) -> BoxFuture<'_, Result<InvitationRevokeAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(Lane::Control, move |tx| {
            drop(call.enter(tx)?);
            let invitation = call.args().invitation.clone();
            uninvite(&core, tx, &invitation)?;
            Ok(InvitationRevokeAnswer::Revoked { invitation })
        }))
    }
}
