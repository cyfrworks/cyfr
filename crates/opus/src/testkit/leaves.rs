// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::sync::{Arc, Mutex, PoisonError};

use arca::{AthanorGrant, Store};
use prima::dest::{Destination, HostPattern, Method, Scheme};
use prima::teller::{Binding, CredentialKind, Envelope, Held};
use prima::{AthanorId, Class, EntryId, Reason, Refusal};
use sanctum::cards::{Allowed, To};
use sanctum::testing::custody;

use crate::Opus;
use crate::toolservers::{Leave, Links};

/// One leave a test gave.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Left {
    /// Whose credential it is.
    pub owner: AthanorId,
    pub entry: EntryId,
    pub to: To,
}

/// Gives leave to attach the credentials of tool servers, as Sanctum gives
/// it to whoever's person confirmed one. Each is of a credential no teller
/// sealed, for where the request goes. Clones are the same, and remember
/// what was asked.
#[derive(Clone, Default)]
pub struct Leaves {
    given: Arc<Mutex<Vec<Left>>>,
    refused: Arc<Mutex<Option<Refusal>>>,
}

impl Leaves {
    /// Every leave given so far, in order.
    pub fn given(&self) -> Vec<Left> {
        let given = self.given.lock();
        given.unwrap_or_else(PoisonError::into_inner).clone()
    }

    /// Refuses every one from now on, or gives them again.
    pub fn refuses(&self, why: Option<Refusal>) {
        let mut refused = self.refused.lock();
        *refused.as_deref_mut().unwrap_or_else(|held| held.get_mut()) = why;
    }

    /// `opus`, whose tool servers' credentials are let go by this.
    pub fn opus(&self, opus: Opus) -> Opus {
        let links = Links::leaving(Leave::Given(self.clone()));
        Opus {
            links: Arc::new(links),
            ..opus
        }
    }

    pub(crate) fn leave(
        &self,
        store: &Store,
        owner: &AthanorGrant<'_>,
        entry: EntryId,
        to: &To,
    ) -> Result<Allowed, Refusal> {
        const NOWHERE: Refusal = Refusal::new(
            Class::Forbidden,
            Reason::new("not_in_this_test"),
            "No credential goes there.",
        );
        let refused = self.refused.lock();
        if let Some(why) = refused.unwrap_or_else(PoisonError::into_inner).clone() {
            return Err(why);
        }
        let host = HostPattern::parse(&to.host).map_err(|_| NOWHERE)?;
        let held = Held {
            binding: Box::new(Binding {
                home: store.home(),
                athanor: owner.athanor(),
                entry,
                revision: 1,
                kind: CredentialKind::ApiKey,
                destination: Destination {
                    hosts: vec![host],
                    scheme: Scheme::Https,
                    port: 443,
                    methods: vec![Method::Post],
                    paths: Vec::new(),
                },
                disclosable: false,
                oauth: None,
            }),
            envelope: Envelope("test".to_owned()),
        };
        let left = Left {
            owner: owner.athanor(),
            entry,
            to: to.clone(),
        };
        let given = self.given.lock();
        given.unwrap_or_else(PoisonError::into_inner).push(left);
        Ok(custody::allowed(store.generation(), &held))
    }
}
