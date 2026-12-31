// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whether the Mac's person is there, by Touch ID or the Mac's password
//! (`swift/Presence.swift`).

use std::sync::Arc;

use prism_host::keys::{Attended, CardFace, Presence, PresenceError, PresenceKind};
use prism_host::outside::Clock;
use prism_host::prima::task::BoxFuture;

use super::prompt::{Answered, Prompt};

#[expect(unsafe_code, reason = "LocalAuthentication is Swift's to call here")]
unsafe extern "C" {
    safe fn prism_presence_kind() -> i32;
    fn prism_presence_ask(number: u64, reason: *const u8, length: usize, answered: Answered);
}

pub struct Owner(pub Arc<dyn Clock>);

/// Asks for the presence of the Mac's person, who is told by the system that
/// this program "is trying to" do what `reason` says.
#[expect(unsafe_code, reason = "LocalAuthentication is Swift's to call here")]
fn ask(reason: &str) -> Prompt {
    // SAFETY: it reads the bytes of `reason` before it returns.
    Prompt::up(|number, answered| unsafe {
        prism_presence_ask(number, reason.as_ptr(), reason.len(), answered);
    })
}

impl Presence for Owner {
    fn available(&self) -> PresenceKind {
        match prism_presence_kind() {
            1 => PresenceKind::DeviceCredential,
            2 => PresenceKind::Biometric,
            _ => PresenceKind::None,
        }
    }

    fn confirm<'a>(&'a self, face: &'a CardFace) -> BoxFuture<'a, Result<Attended, PresenceError>> {
        Box::pin(async move {
            match ask(&format!("sign {}", face.called())).await.word {
                0 => Ok(Attended::granted(face, self.0.now().steady)),
                1 => Err(PresenceError::Cancelled),
                2 => Err(PresenceError::Failed),
                3 => Err(PresenceError::LockedOut),
                _ => Err(PresenceError::Unavailable),
            }
        })
    }
}
