// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What stands for a system that brings nothing: a device that holds no key
//! and cannot be watched. It fails closed.

use std::sync::Arc;

use prism_host::keys::{
    Attended, CardFace, ConfirmRecord, Holder, HolderError, HolderKind, Presence, PresenceError,
    PresenceKind, PublicKey, Signature, Unattended,
};
use prism_host::lock::{DeviceState, LockWatch, WatchError};
use prism_host::prima::task::BoxFuture;
use prism_host::signin::Attempt;

use crate::Platform;

struct Absent;

pub fn open() -> Platform {
    let absent = Arc::new(Absent);
    Platform {
        holder: absent.clone(),
        watch: absent.clone(),
        presence: absent,
        sessions: None,
    }
}

impl Holder for Absent {
    fn kind(&self) -> HolderKind {
        HolderKind::Software
    }

    fn key(&self) -> Option<PublicKey> {
        None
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
        Err(WatchError("this build has no watch for it".to_owned()))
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
