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
    UserConsentVerificationResult, UserConsentVerifier, UserConsentVerifierAvailability,
};
use windows::Win32::Foundation::HWND;
use windows::Win32::System::WinRT::IUserConsentVerifierInterop;
use windows::Win32::UI::WindowsAndMessaging::{GetForegroundWindow, GetWindowThreadProcessId};
use windows::core::{HSTRING, Interface, Result, factory};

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
            asked(&face.called()).await?;
            Ok(Attended::granted(face, self.0.now().steady))
        })
    }
}

/// Has the program's person show that they are there, for what is
/// `called` so.
async fn asked(called: &str) -> std::result::Result<(), PresenceError> {
    let said = format!("Sign {called} in CYFR");
    // Of somebody who is in another program by now nothing is asked.
    let prompt = over(
        in_front().ok_or(PresenceError::Cancelled)?,
        &said,
        UserConsentVerifier::RequestVerificationAsync,
    )
    // A Windows that cannot be asked has no way to tell who is there.
    .map_err(|_| PresenceError::Unavailable)?;
    // One that was answered has nothing to take away.
    let came = or_taken_away(prompt.clone(), || drop(prompt.Cancel())).await;
    came.map_or(Err(PresenceError::Failed), told)
}

/// What came of a prompt.
fn told(came: UserConsentVerificationResult) -> std::result::Result<(), PresenceError> {
    type Came = UserConsentVerificationResult;
    match came {
        Came::Verified => Ok(()),
        Came::Canceled => Err(PresenceError::Cancelled),
        Came::RetriesExhausted => Err(PresenceError::LockedOut),
        Came::DeviceBusy => Err(PresenceError::Failed),
        // It is not set up, or whoever runs the machine does not allow it.
        _ => Err(PresenceError::Unavailable),
    }
}

/// What `prompt` comes to. Dropped before that, it has it taken away.
async fn or_taken_away<P: IntoFuture>(prompt: P, take_away: impl Fn()) -> P::Output {
    struct Up<F: Fn()>(F);
    impl<F: Fn()> Drop for Up<F> {
        fn drop(&mut self) {
            (self.0)();
        }
    }
    let _up = Up(take_away);
    prompt.await
}

/// Puts the prompt up over `window`, and hands back what `_over_none` would.
#[expect(unsafe_code, reason = "a prompt over a window has no safe way in")]
fn over<T: Interface>(
    window: HWND,
    said: &str,
    _over_none: fn(&HSTRING) -> Result<T>,
) -> Result<T> {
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
