// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The lock, as Windows tells it: of the person's own session, of its being
//! the one that is shown somewhere, and of the machine's sleep.
//!
//! A message says when to look and not what is so: the session is asked how it
//! stands at each call. Of a sleep there is nothing to ask. So the state is
//! `Suspended` by the message that comes before one, until a moment after the
//! one that says that the machine runs again: that one says nothing of who is
//! there, nor whether Windows asks them to sign in by then.

use std::cell::{Cell, OnceCell};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, mpsc};
use std::thread;

use prism_host::lock::{DeviceState, LockWatch, WatchError};
use windows::Win32::Foundation::{HANDLE, HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::System::Power::RegisterSuspendResumeNotification;
use windows::Win32::System::RemoteDesktop::{
    NOTIFY_FOR_THIS_SESSION, WTS_CURRENT_SESSION, WTS_SESSIONSTATE_LOCK, WTS_SESSIONSTATE_UNLOCK,
    WTSActive, WTSFreeMemory, WTSINFOEXW, WTSQuerySessionInformationW,
    WTSRegisterSessionNotification, WTSSessionInfoEx,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DEVICE_NOTIFY_WINDOW_HANDLE, DefWindowProcW, DispatchMessageW, GWLP_WNDPROC,
    GetMessageW, HWND_MESSAGE, KillTimer, MSG, PBT_APMRESUMEAUTOMATIC, PBT_APMSUSPEND, SetTimer,
    SetWindowLongPtrW, WINDOW_EX_STYLE, WINDOW_STYLE, WM_POWERBROADCAST, WM_TIMER,
    WM_WTSSESSION_CHANGE, WTS_SESSION_LOCK,
};
use windows::core::{Error, PCWSTR, PWSTR, Result, w};

/// A window that nobody sees, of a class Windows has.
const CLASS: PCWSTR = w!("STATIC");
const NAME: PCWSTR = w!("CYFR device watch");

/// How long after a wake the session is asked how it stands, and how long
/// after it did not say.
const ASKS_AFTER_MS: u32 = 2_000;

type On = Box<dyn Fn(DeviceState) + Send + Sync>;

pub struct Watch {
    is_asleep: Arc<AtomicBool>,
    session: fn() -> DeviceState,
}

impl Default for Watch {
    fn default() -> Self {
        Self {
            is_asleep: Arc::default(),
            session,
        }
    }
}

impl LockWatch for Watch {
    fn state(&self) -> DeviceState {
        state(&self.is_asleep, self.session)
    }

    /// It lasts for as long as the program does.
    #[expect(
        clippy::disallowed_methods,
        reason = "the messages' own thread, which lasts for as long as the program does"
    )]
    fn watch(&self, on: On) -> std::result::Result<(), WatchError> {
        let (is_asleep, session) = (self.is_asleep.clone(), self.session);
        let last = self.state();
        let (tell, told) = mpsc::channel();
        thread::spawn(move || {
            let begun = window().and_then(|window| {
                HEARS.with(|hears| {
                    hears.get_or_init(|| Hears {
                        window,
                        is_asleep,
                        session,
                        last: Cell::new(last),
                        on,
                    });
                });
                notices(window)
            });
            let is_begun = begun.is_ok();
            let _ = tell.send(begun);
            if is_begun {
                // What changed until here was told to nobody.
                heard(Hears::looks);
                messages();
            }
        });
        let begun = told.recv().map_err(|why| WatchError(why.to_string()))?;
        begun.map_err(|why| WatchError(why.to_string()))
    }
}

fn state(is_asleep: &AtomicBool, session: fn() -> DeviceState) -> DeviceState {
    if is_asleep.load(Ordering::Acquire) {
        DeviceState::Suspended
    } else {
        session()
    }
}

/// How this process' session stands now. One that Windows says nothing of is
/// unknown, and one that is shown nowhere, since its person or another left
/// it for another session, is locked.
#[expect(
    unsafe_code,
    reason = "Windows is asked for what it keeps in memory of its own"
)]
fn session() -> DeviceState {
    let (mut said, mut size) = (PWSTR::null(), 0);
    // SAFETY: both are written to.
    let asked = unsafe {
        WTSQuerySessionInformationW(
            None,
            WTS_CURRENT_SESSION,
            WTSSessionInfoEx,
            &mut said,
            &mut size,
        )
    };
    if asked.is_err() {
        return DeviceState::Unknown;
    }
    let is_whole = size as usize >= size_of::<WTSINFOEXW>();
    // SAFETY: it is as long as it says, and what it is of was asked for.
    let info = is_whole.then(|| unsafe { said.0.cast::<WTSINFOEXW>().read_unaligned() });
    // SAFETY: Windows made it for this call, and it is freed once.
    unsafe { WTSFreeMemory(said.0.cast()) };
    let Some(info) = info.filter(|it| it.Level == 1) else {
        return DeviceState::Unknown;
    };
    // SAFETY: it is of the first level, the one there is.
    let info = unsafe { info.Data.WTSInfoExLevel1 };
    match info.SessionFlags.cast_unsigned() {
        WTS_SESSIONSTATE_UNLOCK if info.SessionState == WTSActive => DeviceState::Unlocked,
        WTS_SESSIONSTATE_UNLOCK | WTS_SESSIONSTATE_LOCK => DeviceState::Locked,
        _ => DeviceState::Unknown,
    }
}

thread_local! {
    /// What the thread that hears the messages has, and no other.
    static HEARS: OnceCell<Hears> = const { OnceCell::new() };
}

fn heard(then: impl FnOnce(&Hears)) {
    // Of a thread that ends there is nobody left to tell.
    let _ = HEARS.try_with(|hears| hears.get().map(then));
}

struct Hears {
    window: HWND,
    is_asleep: Arc<AtomicBool>,
    session: fn() -> DeviceState,
    /// What was told last.
    last: Cell<DeviceState>,
    on: On,
}

/// However its thread ends: nothing is heard of a sleep any more, so there may
/// be one.
impl Drop for Hears {
    fn drop(&mut self) {
        self.is_asleep.store(true, Ordering::Release);
    }
}

impl Hears {
    fn tells(&self, state: DeviceState) {
        if self.last.replace(state) != state {
            (self.on)(state);
        }
    }

    fn looks(&self) {
        let state = state(&self.is_asleep, self.session);
        self.tells(state);
        if state == DeviceState::Unknown {
            self.looks_later();
        }
    }

    #[expect(unsafe_code, reason = "a timer of Windows' own")]
    fn looks_later(&self) {
        // SAFETY: it is this thread's own window. One timer takes the place of
        // the one before.
        unsafe { SetTimer(Some(self.window), 1, ASKS_AFTER_MS, None) };
    }

    #[expect(unsafe_code, reason = "a timer of Windows' own")]
    fn looks_no_later(&self) {
        // SAFETY: it is this thread's own window. Where no timer runs there is
        // nothing to end.
        let _ = unsafe { KillTimer(Some(self.window), 1) };
    }

    fn hears(&self, message: u32, what: WPARAM) {
        let what = u32::try_from(what.0).unwrap_or_default();
        match (message, what) {
            // One that is over by now was a lock all the same.
            (WM_WTSSESSION_CHANGE, WTS_SESSION_LOCK)
                if self.last.get() == DeviceState::Unlocked =>
            {
                self.tells(DeviceState::Locked);
            }
            (WM_WTSSESSION_CHANGE, _) => {}
            (WM_POWERBROADCAST, PBT_APMSUSPEND) => {
                self.looks_no_later();
                self.is_asleep.store(true, Ordering::Release);
            }
            (WM_POWERBROADCAST, PBT_APMRESUMEAUTOMATIC) => return self.looks_later(),
            (WM_TIMER, _) => {
                self.looks_no_later();
                self.is_asleep.store(false, Ordering::Release);
            }
            _ => return,
        }
        self.looks();
    }
}

/// Makes the window that Windows sends the messages to.
#[expect(unsafe_code, reason = "a window has no safe way in")]
fn window() -> Result<HWND> {
    let (plain, style) = (WINDOW_EX_STYLE::default(), WINDOW_STYLE::default());
    // SAFETY: the class is Windows' own, and nothing is handed on to it.
    let window = unsafe {
        CreateWindowExW(
            plain,
            CLASS,
            NAME,
            style,
            0,
            0,
            0,
            0,
            Some(HWND_MESSAGE),
            None,
            None,
            None,
        )
    }?;
    let received = received as *const () as isize;
    // SAFETY: it is this thread's own window, and `received` is of the kind
    // Windows calls for one.
    let before = unsafe { SetWindowLongPtrW(window, GWLP_WNDPROC, received) };
    if before == 0 {
        return Err(Error::from_thread());
    }
    Ok(window)
}

/// Has Windows send `window` its notices, for as long as it is there.
#[expect(unsafe_code, reason = "Windows' notices have no safe way in")]
fn notices(window: HWND) -> Result<()> {
    // SAFETY: the window is there for as long as its thread is.
    unsafe { WTSRegisterSessionNotification(window, NOTIFY_FOR_THIS_SESSION) }?;
    // SAFETY: the same window. What this hands back would end the notices, and
    // nothing does.
    unsafe { RegisterSuspendResumeNotification(HANDLE(window.0), DEVICE_NOTIFY_WINDOW_HANDLE) }?;
    Ok(())
}

/// Hands on what this thread is sent, for as long as it is not told to end.
#[expect(unsafe_code, reason = "Windows' messages have no safe way in")]
pub(super) fn messages() {
    let mut message = MSG::default();
    // SAFETY: `message` is written to, and Windows waits for one of this
    // thread's.
    while unsafe { GetMessageW(&mut message, None, 0, 0) }.0 > 0 {
        // SAFETY: it is a message this thread was just handed.
        unsafe { DispatchMessageW(&message) };
    }
}

#[expect(
    unsafe_code,
    reason = "what a window does with a message has no safe way in"
)]
extern "system" fn received(window: HWND, message: u32, what: WPARAM, more: LPARAM) -> LRESULT {
    heard(|hears| hears.hears(message, what));
    // SAFETY: it is what Windows handed over.
    unsafe { DefWindowProcW(window, message, what, more) }
}

#[cfg(test)]
mod tests;
