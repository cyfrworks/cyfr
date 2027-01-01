// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Windows Hello: a face, a finger, or the PIN that stands behind both. Its
//! prompt is Windows' own, over the window its person has just pressed in, and
//! says the card's title.

use std::sync::Arc;

use prism_host::keys::{Attended, CardFace, Presence, PresenceError, PresenceKind};
use prism_host::outside::Clock;
use prism_host::prima::task::BoxFuture;
use windows::Security::Credentials::UI::{
    UserConsentVerificationResult as Came, UserConsentVerifier, UserConsentVerifierAvailability,
};
use windows::Win32::Foundation::HWND;
use windows::Win32::System::WinRT::IUserConsentVerifierInterop;
use windows::Win32::UI::WindowsAndMessaging::{GetForegroundWindow, GetWindowThreadProcessId};
use windows::core::{HSTRING, factory};
use windows_future::IAsyncOperation;

use self::question::{Line, asked};

mod prompts;
mod question;

/// The questions of this program, one after the other.
static LINE: Line = Line::new();

/// Takes back what is asked now, sees it to its end, and has nothing asked any
/// more: the program ends. It may take as long as a question that was taken
/// back does, and Windows has the thread of the windows meanwhile.
pub fn asks_no_more() {
    LINE.ends();
}

pub struct Hello(pub Arc<dyn Clock>);

impl Presence for Hello {
    /// Windows does not say which of the three it would be. The PIN always is
    /// one of them.
    fn available(&self) -> PresenceKind {
        type Is = UserConsentVerifierAvailability;
        let said = UserConsentVerifier::CheckAvailabilityAsync().and_then(|it| it.join());
        match said {
            Ok(Is::Available | Is::DeviceBusy) => PresenceKind::DeviceCredential,
            Ok(_) | Err(_) => PresenceKind::None,
        }
    }

    fn confirm<'a>(
        &'a self,
        face: &'a CardFace,
    ) -> BoxFuture<'a, std::result::Result<Attended, PresenceError>> {
        Box::pin(async move {
            let said = format!("Sign {} in CYFR", face.called());
            let at = asked(&LINE, Desktop, said, self.0.clone()).await?;
            Ok(Attended::granted(face, at))
        })
    }
}

/// The desktop that its person is at.
struct Desktop;

impl question::Desk for Desktop {
    fn asks(
        &self,
        said: &str,
    ) -> std::result::Result<(HWND, IAsyncOperation<Came>), PresenceError> {
        // Of somebody who is in another program by now nothing is asked.
        let window = in_front().ok_or(PresenceError::Cancelled)?;
        // A Windows that cannot be asked has no way to tell who is there.
        let prompt = over(window, said).map_err(|_| PresenceError::Unavailable)?;
        Ok((window, prompt))
    }

    fn closes(&self, said: &str) {
        prompts::closes(said);
    }
}

/// Puts the prompt up over `window`.
#[expect(unsafe_code, reason = "a prompt over a window has no safe way in")]
fn over(window: HWND, said: &str) -> windows::core::Result<IAsyncOperation<Came>> {
    let verifier = factory::<UserConsentVerifier, IUserConsentVerifierInterop>()?;
    // SAFETY: the window is this program's, and what is asked for is of the
    // type the answer is read as.
    unsafe { verifier.RequestVerificationForWindowAsync(window, &HSTRING::from(said)) }
}

/// The window in front, where it is this program's own.
#[expect(unsafe_code, reason = "the window in front has no safe way in")]
fn in_front() -> Option<HWND> {
    // SAFETY: it takes nothing.
    let window = unsafe { GetForegroundWindow() };
    let mut process = 0;
    // SAFETY: `process` is written to. Of a window that is none it stays 0.
    unsafe { GetWindowThreadProcessId(window, Some(&mut process)) };
    (process == std::process::id()).then_some(window)
}

#[cfg(test)]
mod tests;
