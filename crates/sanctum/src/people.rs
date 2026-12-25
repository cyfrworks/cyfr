// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Signing in, and what is known of whoever did.

use std::sync::Arc;

use arca::{Quota, Store, WallTime};
use prima::limits::CapacityCeiling;
use prima::secret::Secret;
use prima::task::BoxFuture;
use prima::{AthanorId, Ingress, Refusal};

use crate::Core;
use crate::gate::PersonCaller;
use crate::ports::DirectoryTransport;

/// What an account's key signs to say who it is, here and now.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Challenge {
    /// The document to sign, as the account's pages read it.
    pub request: String,
    pub expires_at: WallTime,
}

/// What the account's pages sent back.
pub struct SignInAnswer {
    /// The signed document, as it came.
    pub signed: String,
    /// Where the browser was: a session is good at one address.
    pub origin: String,
    pub ingress: Ingress,
}

/// What a browser keeps. Only its hash is stored.
pub type SessionToken = Secret<String>;

pub struct NewSession {
    pub token: SessionToken,
    pub expires_at: WallTime,
}

pub struct People {
    core: Arc<Core>,
    directory: Arc<dyn DirectoryTransport>,
}

impl People {
    pub(crate) fn new(core: Arc<Core>, directory: Arc<dyn DirectoryTransport>) -> Self {
        Self { core, directory }
    }

    pub async fn challenge(&self, origin: &str) -> Result<Challenge, Refusal> {
        todo!()
    }

    /// Opens a session for the account that signed, if this home admits it.
    /// A person's first makes their athanor.
    pub async fn sign_in(&self, answer: SignInAnswer) -> Result<NewSession, Refusal> {
        let _ = &self.directory;
        todo!()
    }

    /// The person a session is of, at the address it was opened at, with the
    /// session itself: its id, when it ends and what is cancelled when it
    /// ends before that.
    pub async fn session(
        &self,
        token: &SessionToken,
        origin: &str,
        ingress: Ingress,
    ) -> Result<PersonCaller, Refusal> {
        todo!()
    }
}

/// How much each person may store, from the home's settings.
pub(crate) struct StorageQuota {
    pub(crate) store: Store,
}

impl Quota for StorageQuota {
    fn ceiling(&self, payer: AthanorId) -> BoxFuture<'_, Result<CapacityCeiling, Refusal>> {
        let _ = &self.store;
        todo!()
    }
}
