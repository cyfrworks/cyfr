// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Windows Hello: a face, a finger, or the PIN that stands behind both. Its
//! prompt is Windows' own, over the window its person has just pressed in, and
//! says the card's title.

use std::iter::successors;
use std::sync::{Arc, mpsc};
use std::thread::sleep;
use std::time::Duration;

use prism_host::keys::{Attended, CardFace, Presence, PresenceError, PresenceKind};
use prism_host::outside::Clock;
use prism_host::prima::task::BoxFuture;
use windows::Security::Credentials::UI::{
    UserConsentVerificationResult as Came, UserConsentVerifier, UserConsentVerifierAvailability,
};
use windows::Win32::Foundation::{HWND, LPARAM, WPARAM};
use windows::Win32::System::Threading::GetCurrentThreadId;
use windows::Win32::System::WinRT::IUserConsentVerifierInterop;
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DestroyWindow, FindWindowExW, GetForegroundWindow, GetWindowThreadProcessId,
    PostMessageW, PostThreadMessageW, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE, SWP_SHOWWINDOW,
    SetWindowPos, WINDOW_EX_STYLE, WM_CLOSE, WM_QUIT, WS_POPUP,
};
use windows::core::{Error, HSTRING, Interface, PCWSTR, Result, factory, w};
use windows_future::{AsyncStatus, IAsyncAction, IAsyncOperation};

use super::front::front;
use super::lock::messages;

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
    let window = in_front().ok_or(PresenceError::Cancelled)?;
    let others = prompts().collect::<Vec<_>>();
    let prompt = over(window, &said, UserConsentVerifier::RequestVerificationAsync)
        // A Windows that cannot be asked has no way to tell who is there.
        .map_err(|_| PresenceError::Unavailable)?;
    let came = back_at(window, prompt.clone());
    let came = or_taken_away(came, || takes_away(prompt.clone(), others.clone())).await;
    came.map_or(Err(PresenceError::Failed), told)
}

/// How long until it is looked at again whether a prompt has gone.
const AGAIN: Duration = Duration::from_millis(50);

/// Has `prompt` go, whose window is there by now or comes yet: of those that
/// are none of the `others` it is the one that came first. Called off by
/// Windows' own way, it is forgotten, and its window stays there with nobody
/// behind it. Told to close, it ends as its person would have it end. One that
/// was answered is over.
#[expect(unsafe_code, reason = "a message to a window has no safe way in")]
fn takes_away(prompt: IAsyncOperation<Came>, others: Vec<isize>) {
    IAsyncAction::spawn(move || {
        let mut its = None;
        while prompt.Status()? == AsyncStatus::Started {
            its = its.or_else(|| prompts().filter(|it| !others.contains(it)).last());
            let window = its.map(|it| HWND(it as *mut _));
            // SAFETY: the message says no more than that, and one to a window
            // that is gone is refused.
            let close = |it| unsafe { PostMessageW(Some(it), WM_CLOSE, WPARAM(0), LPARAM(0)) };
            if window.is_some_and(|it| close(it).is_err()) {
                break;
            }
            sleep(AGAIN);
        }
        Ok(())
    });
}

/// What the windows are of in which Windows Hello asks.
const PROMPT: PCWSTR = w!("Credential Dialog Xaml Host");

/// Those that are there now, for whichever program, the last one that came to
/// the front first.
#[expect(unsafe_code, reason = "others' windows have no safe way in")]
fn prompts() -> impl Iterator<Item = isize> {
    let next = |after: Option<HWND>| {
        // SAFETY: it only looks.
        unsafe { FindWindowExW(None, after, PROMPT, None) }.ok()
    };
    successors(next(None), move |it| next(Some(*it))).map(|it| it.0 as isize)
}

/// What came of a prompt.
fn told(came: Came) -> std::result::Result<(), PresenceError> {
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

/// What `prompt` comes to that is over `window`, which is in front again by
/// then, where its person went to no other program.
///
/// Windows Hello has the window that it asks over take no press, and takes its
/// own away before that one takes any again. Windows gives the front to
/// another program's then, and CYFR could not have it back. So while the
/// prompt is up an empty window stands by behind `window`, and hands on the
/// front that it is given. It takes none.
fn back_at(window: HWND, prompt: IAsyncOperation<Came>) -> IAsyncOperation<Came> {
    let window = window.0 as isize;
    IAsyncOperation::spawn(move || {
        let window = HWND(window as *mut _);
        let stands_by = StandsBy::behind(window);
        let came = answered(&prompt);
        if let Ok(it) = &stands_by
            && in_front() == Some(it.0)
        {
            front(window);
        }
        came
    })
}

/// What `prompt` comes to, while this thread's windows are sent what is theirs.
#[expect(unsafe_code, reason = "a message to a thread has no safe way in")]
fn answered(prompt: &IAsyncOperation<Came>) -> Result<Came> {
    // SAFETY: it takes nothing.
    let thread = unsafe { GetCurrentThreadId() };
    let (tells, told) = mpsc::channel();
    prompt.when(move |came| {
        let _ = tells.send(came);
        // SAFETY: the message says only that the loop ends. One to a thread
        // that is gone goes nowhere.
        let _ = unsafe { PostThreadMessageW(thread, WM_QUIT, WPARAM(0), LPARAM(0)) };
    })?;
    messages();
    told.recv().unwrap_or_else(|_| Err(Error::empty()))
}

/// A window of no size, which takes the front where no other of CYFR's can, and
/// the one that it belongs to.
struct StandsBy(HWND, HWND);

impl StandsBy {
    /// It belongs to one that is never shown. With none it would be in the
    /// taskbar, and as `window`'s own it would bring that before the prompt as
    /// its person presses beside it.
    #[expect(unsafe_code, reason = "a window has no safe way in")]
    fn behind(window: HWND) -> Result<Self> {
        let make = |of| {
            let (plain, class) = (WINDOW_EX_STYLE::default(), w!("STATIC"));
            let (name, none) = (PCWSTR::null(), None);
            // SAFETY: the class is Windows' own, and nothing is handed on to it.
            unsafe {
                CreateWindowExW(
                    plain, class, name, WS_POPUP, 0, 0, 0, 0, of, none, None, None,
                )
            }
        };
        let never_shown = make(None)?;
        let it = Self(make(Some(never_shown))?, never_shown);
        let stays = SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE;
        // SAFETY: it is this thread's own window. Where `window` is gone it
        // is refused.
        unsafe { SetWindowPos(it.0, Some(window), 0, 0, 0, 0, stays | SWP_SHOWWINDOW) }?;
        Ok(it)
    }
}

impl Drop for StandsBy {
    #[expect(unsafe_code, reason = "a window has no safe way in")]
    fn drop(&mut self) {
        // SAFETY: it is this thread's own window, and what belongs to it goes
        // with it.
        let _ = unsafe { DestroyWindow(self.1) };
    }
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
