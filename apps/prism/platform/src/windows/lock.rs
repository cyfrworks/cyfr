// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The lock, as Windows tells it: of the person's own session, of its being
//! the one that is shown somewhere, and of the machine's sleep.
//!
//! A message says when to look and not what is so: the session is asked how it
//! stands at each call. Of a sleep there is nothing to ask. So the state is
//! `Suspended` by the message that comes before one, until the one that says
//! that the machine is awake.

#![expect(unsafe_code, reason = "Windows' messages have no safe way in")]

use std::cell::Cell;
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, mpsc};
use std::thread;

use prism_host::lock::{DeviceState, LockWatch, WatchError};
use windows::Win32::Foundation::{HANDLE, HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::Power::RegisterSuspendResumeNotification;
use windows::Win32::System::RemoteDesktop::{
    NOTIFY_FOR_THIS_SESSION, WTS_CURRENT_SESSION, WTS_SESSIONSTATE_LOCK, WTS_SESSIONSTATE_UNLOCK,
    WTSActive, WTSFreeMemory, WTSINFOEXW, WTSQuerySessionInformationW,
    WTSRegisterSessionNotification, WTSSessionInfoEx,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DEVICE_NOTIFY_WINDOW_HANDLE, DefWindowProcW, DispatchMessageW, GWLP_USERDATA,
    GetMessageW, GetWindowLongPtrW, HWND_MESSAGE, MSG, PBT_APMRESUMEAUTOMATIC, PBT_APMSUSPEND,
    RegisterClassW, SetWindowLongPtrW, WINDOW_EX_STYLE, WINDOW_STYLE, WM_POWERBROADCAST,
    WM_WTSSESSION_CHANGE, WNDCLASSW,
};
use windows::core::{PCWSTR, PWSTR, Result, w};

const CLASS: PCWSTR = w!("CYFR device watch");

type On = Box<dyn Fn(DeviceState) + Send + Sync>;

#[derive(Default)]
pub struct Watch {
    is_asleep: Arc<AtomicBool>,
}

impl LockWatch for Watch {
    fn state(&self) -> DeviceState {
        state(&self.is_asleep)
    }

    #[expect(
        clippy::disallowed_methods,
        reason = "the messages' own thread, which lasts for as long as the program does"
    )]
    fn watch(&self, on: On) -> std::result::Result<(), WatchError> {
        let hears = Hears {
            is_asleep: self.is_asleep.clone(),
            last: Cell::new(self.state()),
            on,
        };
        let (tell, told) = mpsc::channel();
        thread::spawn(move || {
            let hears = Box::leak(Box::new(hears));
            let begun = listens(hears);
            let is_begun = begun.is_ok();
            let _ = tell.send(begun);
            if !is_begun {
                return;
            }
            // What changed until here was told to nobody.
            hears.looks();
            let mut message = MSG::default();
            // SAFETY: `message` is written to, and Windows waits for one of this
            // thread's.
            while unsafe { GetMessageW(&mut message, None, 0, 0) }.0 > 0 {
                // SAFETY: it is a message this thread was just handed.
                unsafe { DispatchMessageW(&message) };
            }
            // Nothing is heard of a sleep any more, so there may be one.
            hears.is_asleep.store(true, Ordering::Release);
            hears.looks();
        });
        let begun = told.recv().map_err(|why| WatchError(why.to_string()))?;
        begun.map_err(|why| WatchError(why.to_string()))
    }
}

fn state(is_asleep: &AtomicBool) -> DeviceState {
    if is_asleep.load(Ordering::Acquire) {
        DeviceState::Suspended
    } else {
        session()
    }
}

/// How this process' session stands now. One that Windows says nothing of is
/// unknown, and one that is shown nowhere, since its person or another left
/// it for another session, is locked.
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

/// What the thread that hears the messages has.
struct Hears {
    is_asleep: Arc<AtomicBool>,
    /// What was told last.
    last: Cell<DeviceState>,
    on: On,
}

impl Hears {
    fn looks(&self) {
        let state = state(&self.is_asleep);
        if self.last.replace(state) != state {
            (self.on)(state);
        }
    }

    fn hears(&self, message: u32, what: WPARAM) {
        match (message, u32::try_from(what.0)) {
            (WM_WTSSESSION_CHANGE, _) => {}
            (WM_POWERBROADCAST, Ok(PBT_APMSUSPEND)) => {
                self.is_asleep.store(true, Ordering::Release);
            }
            (WM_POWERBROADCAST, Ok(PBT_APMRESUMEAUTOMATIC)) => {
                self.is_asleep.store(false, Ordering::Release);
            }
            _ => return,
        }
        self.looks();
    }
}

/// Makes the window that Windows sends the messages to, which nobody sees.
fn listens(hears: &'static Hears) -> Result<()> {
    // SAFETY: without a name it is the program's own.
    let program = unsafe { GetModuleHandleW(None) }?.into();
    let class = WNDCLASSW {
        lpfnWndProc: Some(heard),
        hInstance: program,
        lpszClassName: CLASS,
        ..WNDCLASSW::default()
    };
    // SAFETY: Windows copies the class. Where it is not taken, no window of it
    // is made, which is said there.
    unsafe { RegisterClassW(&class) };
    let (plain, style) = (WINDOW_EX_STYLE::default(), WINDOW_STYLE::default());
    // SAFETY: the class is this program's own, and nothing is handed on to it.
    let window = unsafe {
        CreateWindowExW(
            plain,
            CLASS,
            None,
            style,
            0,
            0,
            0,
            0,
            Some(HWND_MESSAGE),
            None,
            Some(program),
            None,
        )
    }?;
    // SAFETY: it is this thread's own window. `heard` alone reads this, and
    // what it names is there for good.
    unsafe { SetWindowLongPtrW(window, GWLP_USERDATA, ptr::from_ref(hears) as isize) };
    // SAFETY: the window is there, for as long as this thread is.
    unsafe { WTSRegisterSessionNotification(window, NOTIFY_FOR_THIS_SESSION) }?;
    // SAFETY: the same window. What this hands back would end the notices, and
    // nothing does.
    unsafe { RegisterSuspendResumeNotification(HANDLE(window.0), DEVICE_NOTIFY_WINDOW_HANDLE) }?;
    Ok(())
}

extern "system" fn heard(window: HWND, message: u32, what: WPARAM, more: LPARAM) -> LRESULT {
    // SAFETY: Windows calls this for a window of the class.
    let hears = unsafe { GetWindowLongPtrW(window, GWLP_USERDATA) } as *const Hears;
    // SAFETY: it is null until `listens` has said it, and from then on what is
    // there for good. This is the thread that has it.
    if let Some(hears) = unsafe { hears.as_ref() } {
        hears.hears(message, what);
    }
    // SAFETY: it is what Windows handed over.
    unsafe { DefWindowProcW(window, message, what, more) }
}

#[cfg(test)]
mod tests;
