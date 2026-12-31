// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::io;
use std::time::Duration;

use windows::Win32::Foundation::{E_OUTOFMEMORY, GlobalFree, HANDLE, HGLOBAL};
use windows::Win32::System::DataExchange::{
    CloseClipboard, EmptyClipboard, OpenClipboard, SetClipboardData,
};
use windows::Win32::System::Memory::{GMEM_MOVEABLE, GlobalAlloc, GlobalLock, GlobalUnlock};
use windows::core::{Error, Result};

/// The system's number for text of 16-bit units that a zero ends.
const CF_UNICODETEXT: u32 = 13;

/// Another program may have it open for a moment.
const TRIES: u32 = 10;
const AGAIN_AFTER: Duration = Duration::from_millis(10);

pub fn copy(text: &str) -> io::Result<()> {
    // A line ends here with both characters.
    let text = text.replace("\r\n", "\n").replace('\n', "\r\n");
    let units: Vec<u16> = text.encode_utf16().chain([0]).collect();
    put(&units).map_err(|why| io::Error::other(why.message()))
}

#[expect(
    unsafe_code,
    reason = "the clipboard is had by the system's calls alone"
)]
fn put(units: &[u16]) -> Result<()> {
    // What cannot be held leaves what is there as it is.
    let held = Held::of(units)?;
    let _open = Opened::new()?;
    // SAFETY: it takes no argument, and this thread has the clipboard open.
    unsafe { EmptyClipboard() }?;
    // SAFETY: the memory is movable, unlocked and a text of this format, and
    // from here on the system's.
    unsafe { SetClipboardData(CF_UNICODETEXT, Some(HANDLE(held.0.0))) }?;
    std::mem::forget(held);
    Ok(())
}

/// The clipboard, open on this thread until it is dropped.
struct Opened;

#[expect(
    unsafe_code,
    reason = "the clipboard is had by the system's calls alone"
)]
impl Opened {
    fn new() -> Result<Self> {
        let mut tried = 1;
        loop {
            // SAFETY: no window is named.
            match unsafe { OpenClipboard(None) } {
                Ok(()) => return Ok(Self),
                Err(why) if tried == TRIES => return Err(why),
                Err(_) => std::thread::sleep(AGAIN_AFTER),
            }
            tried += 1;
        }
    }
}

#[expect(
    unsafe_code,
    reason = "the clipboard is had by the system's calls alone"
)]
impl Drop for Opened {
    fn drop(&mut self) {
        // SAFETY: this thread opened it.
        let _ = unsafe { CloseClipboard() };
    }
}

/// Memory of the system's, freed unless it is given away.
struct Held(HGLOBAL);

#[expect(
    unsafe_code,
    reason = "the clipboard is had by the system's calls alone"
)]
impl Held {
    fn of(units: &[u16]) -> Result<Self> {
        // SAFETY: it takes two numbers.
        let held = Self(unsafe { GlobalAlloc(GMEM_MOVEABLE, size_of_val(units)) }?);
        // SAFETY: the memory was just allocated, and is nobody else's.
        let at = unsafe { GlobalLock(held.0) }.cast::<u16>();
        if at.is_null() {
            return Err(Error::from(E_OUTOFMEMORY));
        }
        // SAFETY: `at` is aligned for any type and has room for all of
        // `units`, which lies elsewhere.
        unsafe { at.copy_from_nonoverlapping(units.as_ptr(), units.len()) };
        // SAFETY: it was locked once, above. That it is locked no more is
        // told as an error of none.
        let _ = unsafe { GlobalUnlock(held.0) };
        Ok(held)
    }
}

#[expect(
    unsafe_code,
    reason = "the clipboard is had by the system's calls alone"
)]
impl Drop for Held {
    fn drop(&mut self) {
        // SAFETY: it was allocated here, and nobody was given it.
        let _ = unsafe { GlobalFree(Some(self.0)) };
    }
}
