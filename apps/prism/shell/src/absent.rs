// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What stands where a platform and a network have not been given: a device
//! that holds no key, cannot be watched and reaches no home. It fails
//! closed, and says so on the system surface.

use std::sync::Arc;

use prism_host::keys::{
    Attended, CardFace, ConfirmRecord, Holder, HolderError, HolderKind, HolderState, Presence,
    PresenceError, PresenceKind, PublicKey, Signature, Unattended,
};
use prism_host::lock::{DeviceState, LockWatch, WatchError};
use prism_host::prima::identity::grammar::Home;
use prism_host::prima::task::BoxFuture;
use prism_host::prima::{Class, GateRejection, Reason, Refusal, Secret, Stage};
use prism_host::realm::Act;
use prism_host::refusals::Fault;
use prism_host::signin::Attempt;
use prism_host::transport::{Errand, Post, Transport};

use crate::{Kept, Parts, Rest, Shell};

const WHY: &str = "This build has no key store for this device.";

struct Absent;

pub fn parts() -> Parts {
    let absent = Arc::new(Absent);
    Parts {
        holder: absent.clone(),
        watch: absent.clone(),
        presence: absent.clone(),
        transport: absent.clone(),
        kept: Kept {
            origin: "https://cyfr.run".to_owned(),
            device: "This computer".to_owned(),
            account: None,
            known: None,
            pending: None,
        },
        rest: absent,
    }
}

impl Holder for Absent {
    fn kind(&self) -> HolderKind {
        HolderKind::Software
    }

    fn state(&self) -> HolderState {
        HolderState::Absent
    }

    fn create_pending(&self, _: &Attempt) -> Result<PublicKey, HolderError> {
        Err(HolderError::Unavailable)
    }

    fn adopt(&self) -> Result<(), HolderError> {
        Err(HolderError::Unavailable)
    }

    fn destroy_pending(&self) -> Result<(), HolderError> {
        Err(HolderError::Absent)
    }

    fn destroy_device(&self) -> Result<(), HolderError> {
        Err(HolderError::Absent)
    }

    fn unlock(&self, _: Secret<String>) -> Result<(), HolderError> {
        Err(HolderError::Unavailable)
    }

    fn lock(&self) {}

    fn sign_unattended(&self, _: Unattended<'_>) -> Result<Signature, HolderError> {
        Err(HolderError::Absent)
    }

    fn sign_confirmation(&self, _: Attended, _: &ConfirmRecord) -> Result<Signature, HolderError> {
        Err(HolderError::Absent)
    }
}

impl LockWatch for Absent {
    fn state(&self) -> DeviceState {
        DeviceState::Unknown
    }

    fn watch(&self, _: Box<dyn Fn(DeviceState) + Send + Sync>) -> Result<(), WatchError> {
        Err(WatchError(WHY.to_owned()))
    }
}

impl Presence for Absent {
    fn available(&self) -> PresenceKind {
        PresenceKind::None
    }

    fn confirm<'a>(&'a self, _: &'a CardFace) -> BoxFuture<'a, Result<Attended, PresenceError>> {
        Box::pin(std::future::ready(Err(PresenceError::Unavailable)))
    }
}

/// A home that is dialed falls silent, and is lost.
impl Transport for Absent {
    fn dial(&self, _: &Home) {}
    fn send(&self, _: &Home, _: &str) {}
    fn close(&self, _: &Home) {}
    fn post(&self, _: &Home, _: &Post) {}
    fn abort(&self, _: &Home, _: Errand) {}
}

fn unavailable() -> GateRejection {
    let refusal = Refusal::new(Class::Unavailable, Reason::new("no_key_store"), WHY);
    refusal.at(Stage::Surface).into()
}

impl Rest for Absent {
    fn carry(&self, shell: &Shell, act: Act) {
        match act {
            Act::Submitted { number, .. } => {
                shell.with(|homes, now| homes.finish(number, Err(unavailable()), now));
            }
            Act::Compose { asker, .. }
            | Act::Do { asker, .. }
            | Act::Agreed { asker }
            | Act::Browse { asker, .. } => {
                shell.with(|homes, _| homes.replied(asker, Err(Fault::NotGranted)));
            }
            Act::Net { .. }
            | Act::CreateMain { .. }
            | Act::DestroyMain { .. }
            | Act::ToMain { .. }
            | Act::CreateSystem { .. }
            | Act::DestroySystem { .. }
            | Act::ToSystem { .. }
            | Act::Prompt(_)
            | Act::EndPrompt(_)
            | Act::GiveUp { .. }
            | Act::Unmade { .. }
            | Act::Unread(_)
            | Act::SignIn(_)
            | Act::Provider(_)
            | Act::Redeem(_)
            | Act::Quit { .. }
            | Act::NotFinished
            | Act::Mismatch { .. }
            | Act::Revoked { .. }
            | Act::Renew(_) => {}
        }
    }
}
