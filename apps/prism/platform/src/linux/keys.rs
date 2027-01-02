// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whether a key goes down or is held, as an X server says it of each press.
//! GDK has no word for that, but shows each event as the server sent it just
//! before it hands on its own.

use std::cell::Cell;
use std::ffi::{c_int, c_uint, c_ulong, c_void};
use std::ptr;

/// A key that went down, by when and by its place.
type Down = (u32, u16);

/// How many are known that were not asked for yet: an input method may have a key
/// wait for its word, while others go down.
const MAY_WAIT: usize = 16;

thread_local! {
    /// The ones that went down last, each until it is asked for.
    static WENT_DOWN: Cell<[Option<Down>; MAY_WAIT]> = const { Cell::new([None; MAY_WAIT]) };
}

/// The beginning of a `GdkEventAny` (`gdkevents.h`).
#[repr(C)]
struct Its {
    kind: c_int,
    window: *const c_void,
}

/// An `XGenericEventCookie` (`Xlib.h`).
#[repr(C)]
struct Cookie {
    kind: c_int,
    serial: c_ulong,
    is_sent: c_int,
    display: *const c_void,
    extension: c_int,
    event: c_int,
    number: c_uint,
    data: *const DeviceEvent,
}

/// The beginning of an `XIDeviceEvent` (`XInput2.h`).
#[repr(C)]
struct DeviceEvent {
    kind: c_int,
    serial: c_ulong,
    is_sent: c_int,
    display: *const c_void,
    extension: c_int,
    event: c_int,
    time: c_ulong,
    device: c_int,
    source: c_int,
    key: c_int,
    windows: [c_ulong; 3],
    at: [f64; 4],
    flags: c_int,
}

/// `GenericEvent`, `XI_KeyPress` and `XIKeyRepeat`, and `GDK_FILTER_CONTINUE`.
const OF_AN_EXTENSION: c_int = 35;
const KEY_PRESS: c_int = 2;
const IS_HELD: c_int = 1 << 16;
const GOES_ON: c_int = 0;

type Filter = unsafe extern "C" fn(*const Cookie, *const Its, *mut c_void) -> c_int;

// The library is the shell's to link, which has the windows of it.
#[expect(unsafe_code, reason = "GDK is C")]
unsafe extern "C" {
    fn gdk_window_add_filter(window: *mut c_void, filter: Filter, with: *mut c_void);
}

/// Has the keys seen that go down from now. It is asked on GTK's thread, as is
/// `went_down`, and once more changes nothing.
#[expect(unsafe_code, reason = "GDK is C")]
pub fn sees_keys() {
    // SAFETY: no window is every window, and `sees` is there for as long as the
    // program is.
    unsafe { gdk_window_add_filter(ptr::null_mut(), sees, ptr::null_mut()) };
}

/// Whether the key at `place` went down at `time`, and is asked for the first
/// time since.
pub fn went_down(time: u32, place: u16) -> bool {
    let mut all = WENT_DOWN.get();
    let it = all.iter_mut().find(|it| **it == Some((time, place)));
    let is_known = it.is_some_and(|it| it.take().is_some());
    WENT_DOWN.set(all);
    is_known
}

#[expect(unsafe_code, reason = "GDK is C, and calls it by its own rules")]
unsafe extern "C" fn sees(event: *const Cookie, its: *const Its, _: *mut c_void) -> c_int {
    // SAFETY: GDK hands on what it reads itself. Each event begins with its kind.
    let kind = unsafe { (*event).kind };
    // SAFETY: and so for its own, which has no more yet than its window.
    let window = unsafe { (*its).window };
    // Of all extensions' events GDK knows the window of its input's alone.
    if kind != OF_AN_EXTENSION || window.is_null() {
        return GOES_ON;
    }
    // SAFETY: that kind has all of these.
    let Cookie { event, data, .. } = unsafe { ptr::read(event) };
    if event == KEY_PRESS {
        // SAFETY: GDK fetched it before it asked, and this is what a key has.
        let key = unsafe { ptr::read(data) };
        if key.flags & IS_HELD == 0
            && let Ok(place) = u16::try_from(key.key)
        {
            let mut all = WENT_DOWN.get();
            all.rotate_right(1);
            // A server counts its milliseconds in 32 bits.
            all[0] = Some((key.time as u32, place));
            WENT_DOWN.set(all);
        }
    }
    GOES_ON
}
