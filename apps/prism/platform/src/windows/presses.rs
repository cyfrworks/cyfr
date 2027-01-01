// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is pressed in a window of the program's. Its page is the engine's, in a
//! window of another process, which has the pointer and the keyboard both: none
//! of it comes to this program's own messages as it does to others. Windows
//! tells the window around it of a press of the pointer or of a finger, and of
//! a key where it is asked for what the keyboard itself says.

use std::cell::Cell;
use std::io;

use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::UI::Input::KeyboardAndMouse::{GetActiveWindow, GetAsyncKeyState};
use windows::Win32::UI::Input::{
    GetRawInputData, HRAWINPUT, RAWINPUT, RAWINPUTDEVICE, RAWINPUTHEADER, RID_INPUT,
    RIDEV_INPUTSINK, RIDEV_REMOVE, RIM_TYPEKEYBOARD, RegisterRawInputDevices,
};
use windows::Win32::UI::Shell::{DefSubclassProc, RemoveWindowSubclass, SetWindowSubclass};
use windows::Win32::UI::WindowsAndMessaging::{
    GUITHREADINFO, GetClassNameW, GetForegroundWindow, GetGUIThreadInfo, WM_KILLFOCUS, WM_SETFOCUS,
};
use windows::Win32::UI::WindowsAndMessaging::{
    RIM_INPUT, WA_INACTIVE, WM_ACTIVATE, WM_INPUT, WM_LBUTTONDOWN, WM_NCDESTROY, WM_PARENTNOTIFY,
    WM_POINTERDOWN,
};

/// A trial's.
pub fn trace(what: &str) {
    use std::io::Write as _;
    let at = std::env::temp_dir().join("cyfr-trace.txt");
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |it| it.as_millis());
    if let Ok(mut file) = std::fs::File::options().create(true).append(true).open(at) {
        let _ = writeln!(file, "{now} {what}");
    }
}

/// A trial's.
#[expect(unsafe_code, reason = "a trial")]
pub fn who() -> String {
    let class = |window: HWND| {
        let mut name = [0; 99];
        // SAFETY: a trial.
        let long = unsafe { GetClassNameW(window, &mut name) };
        format!(
            "{:?} {}",
            window.0,
            String::from_utf16_lossy(&name[..long as usize])
        )
    };
    let mut info = GUITHREADINFO {
        cbSize: size_of::<GUITHREADINFO>() as u32,
        ..Default::default()
    };
    // SAFETY: a trial.
    let _ = unsafe { GetGUIThreadInfo(0, &raw mut info) };
    // SAFETY: a trial.
    let front = unsafe { GetForegroundWindow() };
    format!("front {}, focus {}", class(front), class(info.hwndFocus))
}

/// What tells this from whatever else hears the window's messages.
const THIS: usize = 0x7072_6573;

/// The space key and both that are called enter, by their number.
const PRESSING: [u16; 2] = [0x0D, 0x20];

thread_local! {
    static TELLS: Cell<Option<extern "C" fn()>> = const { Cell::new(None) };
    /// The key that went down last, until it comes up. One that is held says
    /// again and again that it goes down, and is one press.
    static DOWN: Cell<Option<u16>> = const { Cell::new(None) };
}

/// Has `tells` called each time that a person presses in the program's own
/// `window`: with the first button, with a finger, or with a key that presses
/// what has the keyboard. It is called on the thread that has the window, and
/// so is `tells`.
#[expect(unsafe_code, reason = "Win32 is C")]
pub fn presses(window: HWND, tells: extern "C" fn()) -> io::Result<()> {
    TELLS.set(Some(tells));
    // SAFETY: the window is this thread's, and `hears` is there for as long as
    // the program is.
    let is_heard = unsafe { SetWindowSubclass(window, Some(hears), THIS, 0) };
    if !is_heard.as_bool() {
        return Err(io::Error::last_os_error());
    }
    // It may have been made so, and come to the front only after this.
    // SAFETY: it only looks.
    if unsafe { GetActiveWindow() } == window {
        asks_for_keys(Some(window));
    }
    Ok(())
}

#[expect(unsafe_code, reason = "Win32 is C, and calls it by its own rules")]
unsafe extern "system" fn hears(
    window: HWND,
    message: u32,
    with: WPARAM,
    of: LPARAM,
    this: usize,
    _: usize,
) -> LRESULT {
    // What a message says first is in the lower half of its word.
    let what = u32::from(with.0 as u16);
    match message {
        WM_ACTIVATE => trace(&format!(
            "WM_ACTIVATE {what}, itself {:?}, {}",
            window.0,
            who()
        )),
        WM_SETFOCUS => trace("WM_SETFOCUS"),
        WM_KILLFOCUS => trace("WM_KILLFOCUS"),
        _ => {}
    }
    let is_press = match message {
        WM_ACTIVATE => {
            asks_for_keys((what != WA_INACTIVE).then_some(window));
            false
        }
        WM_PARENTNOTIFY => [WM_LBUTTONDOWN, WM_POINTERDOWN].contains(&what),
        // It says too whether the key was this program's. One that was typed in
        // another is passed over, and it is not looked at which it is.
        WM_INPUT => what == RIM_INPUT && is_pressing(HRAWINPUT(of.0 as _)),
        WM_NCDESTROY => {
            // SAFETY: it is this thread's window, and is there until it returns.
            let _ = unsafe { RemoveWindowSubclass(window, Some(hears), this) };
            false
        }
        _ => false,
    };
    if is_press && let Some(tells) = TELLS.get() {
        tells();
    }
    // SAFETY: it is what Windows called this with.
    unsafe { DefSubclassProc(window, message, with, of) }
}

/// Has the keyboard tell `window` of each key, or no window any more. It is
/// asked for while that window is the program's active one. Such a one may stand
/// behind another program, and is told of what is typed there as well (`hears`).
#[expect(unsafe_code, reason = "Win32 is C")]
fn asks_for_keys(window: Option<HWND>) {
    // What is held as the window comes was pressed elsewhere. The highest bit
    // says that a key is down.
    // SAFETY: it only looks.
    let is_down = |key: &u16| unsafe { GetAsyncKeyState((*key).into()) } < 0;
    DOWN.set(PRESSING.into_iter().find(is_down));
    let keyboard = RAWINPUTDEVICE {
        usUsagePage: 1,
        usUsage: 6,
        // The engine's process has the keyboard, which is another than this.
        dwFlags: match window {
            Some(_) => RIDEV_INPUTSINK,
            None => RIDEV_REMOVE,
        },
        hwndTarget: window.unwrap_or_default(),
    };
    // SAFETY: what is asked for is there for the length of this call. Where it
    // is refused, no key presses anything, and the pointer does still.
    let _ = unsafe { RegisterRawInputDevices(&[keyboard], size_of::<RAWINPUTDEVICE>() as u32) };
}

/// Whether what the keyboard says at `said` is one of `PRESSING` going down, and
/// was not down before.
#[expect(unsafe_code, reason = "Win32 is C")]
fn is_pressing(said: HRAWINPUT) -> bool {
    let mut one = RAWINPUT::default();
    let mut size = size_of::<RAWINPUT>() as u32;
    let to = Some((&raw mut one).cast());
    let head = size_of::<RAWINPUTHEADER>() as u32;
    // SAFETY: there is room for `size` at `one`, and what a keyboard says has
    // a size of its own, no larger than that.
    let read = unsafe { GetRawInputData(said, RID_INPUT, to, &raw mut size, head) };
    if read == u32::MAX || one.header.dwType != RIM_TYPEKEYBOARD.0 {
        return false;
    }
    // SAFETY: it is a keyboard's, by its head.
    let key = unsafe { one.data.keyboard };
    // The lowest bit says that it came up.
    if key.Flags & 1 == 1 {
        if DOWN.get() == Some(key.VKey) {
            DOWN.take();
        }
        return false;
    }
    let is_held = DOWN.replace(Some(key.VKey)) == Some(key.VKey);
    !is_held && PRESSING.contains(&key.VKey)
}
