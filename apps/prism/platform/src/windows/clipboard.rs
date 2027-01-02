// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::io;
use std::time::Duration;

use windows::Win32::Foundation::{E_OUTOFMEMORY, GlobalFree, HANDLE, HGLOBAL};
use windows::Win32::System::DataExchange::{
    CloseClipboard, EmptyClipboard, OpenClipboard, RegisterClipboardFormatW, SetClipboardData,
};
use windows::Win32::System::Memory::{GHND, GlobalAlloc, GlobalLock, GlobalUnlock};
use windows::core::{Error, PCWSTR, Result, w};
use zeroize::{Zeroize as _, Zeroizing};

/// The system's number for text of 16-bit units that a zero ends.
const CF_UNICODETEXT: u32 = 13;

/// What says of all that is there with it that it is in no history and on no other
/// device of its person's, and that no program is to keep it that watches. Each is a
/// number of four bytes. Windows goes by the last one's name alone, and other programs
/// may read it for a yes.
const KEPT_OUT: [(PCWSTR, u16); 3] = [
    (w!("CanIncludeInClipboardHistory"), 0),
    (w!("CanUploadToCloudClipboard"), 0),
    (w!("ExcludeClipboardContentFromMonitorProcessing"), 1),
];

/// Another program may have it open for a moment.
const TRIES: u32 = 10;
const AGAIN_AFTER: Duration = Duration::from_millis(10);

pub fn copy(text: &str) -> io::Result<()> {
    put(text, &[]).map_err(|why| io::Error::other(why.message()))
}

pub fn copy_secret(text: &str) -> io::Result<()> {
    put(text, &KEPT_OUT).map_err(|why| io::Error::other(why.message()))
}

/// Puts `text` in the place of what is there, and beside it each of `marks`.
fn put(text: &str, marks: &[(PCWSTR, u16)]) -> Result<()> {
    let units = units_of(text);
    // What cannot be held leaves what is there as it is.
    let mut held = Vec::new();
    for (name, says) in marks {
        held.push((registered(*name)?, Held::of(&[*says, 0])?));
    }
    // The marks are there before what they are of.
    held.push((CF_UNICODETEXT, Held::of(&units)?));
    let open = Opened::new()?;
    open.empty()?;
    for (format, held) in held {
        // Nothing of it stays where not all of it can be there.
        open.takes(format, held).inspect_err(|_| {
            let _ = open.empty();
        })?;
    }
    Ok(())
}

/// The text as it is there: a line ends with both characters, and all of it with a
/// zero. It has its room from the first, so that no part of it is left anywhere.
fn units_of(text: &str) -> Zeroizing<Vec<u16>> {
    let (line, before) = (u16::from(b'\n'), u16::from(b'\r'));
    let mut units = Zeroizing::new(Vec::with_capacity(2 * text.len() + 1));
    for unit in text.encode_utf16() {
        if unit == line && units.last() != Some(&before) {
            units.push(before);
        }
        units.push(unit);
    }
    units.push(0);
    units
}

/// The system's number for the format of this name.
#[expect(
    unsafe_code,
    reason = "the clipboard is had by the system's calls alone"
)]
fn registered(name: PCWSTR) -> Result<u32> {
    // SAFETY: each name is a constant that ends with a zero.
    match unsafe { RegisterClipboardFormatW(name) } {
        0 => Err(Error::from_thread()),
        format => Ok(format),
    }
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
            // By Microsoft's word nothing can be put there in no window's name. Data that
            // is there already is taken all the same.
            // SAFETY: no window is named.
            match unsafe { OpenClipboard(None) } {
                Ok(()) => return Ok(Self),
                Err(why) if tried == TRIES => return Err(why),
                Err(_) => std::thread::sleep(AGAIN_AFTER),
            }
            tried += 1;
        }
    }

    fn empty(&self) -> Result<()> {
        // SAFETY: it takes no argument, and this thread has the clipboard open.
        unsafe { EmptyClipboard() }
    }

    fn takes(&self, format: u32, held: Held) -> Result<()> {
        // SAFETY: the memory is movable, unlocked and of this format, and from here on
        // the system's.
        unsafe { SetClipboardData(format, Some(HANDLE(held.0.0))) }?;
        std::mem::forget(held);
        Ok(())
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

/// Memory of the system's for so many units, overwritten and freed unless it is given
/// away.
struct Held(HGLOBAL, usize);

#[expect(
    unsafe_code,
    reason = "the clipboard is had by the system's calls alone"
)]
impl Held {
    fn of(units: &[u16]) -> Result<Self> {
        // SAFETY: it takes two numbers.
        let held = unsafe { GlobalAlloc(GHND, size_of_val(units)) }?;
        let held = Self(held, units.len());
        held.with(|at| at.copy_from_slice(units))?;
        Ok(held)
    }

    fn with(&self, does: impl FnOnce(&mut [u16])) -> Result<()> {
        // SAFETY: the memory was allocated here, and nobody else was given it.
        let at = unsafe { GlobalLock(self.0) }.cast::<u16>();
        if at.is_null() {
            return Err(Error::from(E_OUTOFMEMORY));
        }
        // SAFETY: `at` is aligned for any type and has room for so many units, which
        // were zeros from the first. Nobody else has it while this does.
        does(unsafe { std::slice::from_raw_parts_mut(at, self.1) });
        // SAFETY: it was locked once, above. That it is locked no more is
        // told as an error of none.
        let _ = unsafe { GlobalUnlock(self.0) };
        Ok(())
    }
}

#[expect(
    unsafe_code,
    reason = "the clipboard is had by the system's calls alone"
)]
impl Drop for Held {
    fn drop(&mut self) {
        let _ = self.with(|at| at.zeroize());
        // SAFETY: it was allocated here, and nobody was given it.
        let _ = unsafe { GlobalFree(Some(self.0)) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_line_ends_with_both_characters_and_all_of_it_with_a_zero() {
        let units = |text: &str| text.encode_utf16().chain([0]).collect::<Vec<_>>();
        for (text, is_there) in [
            ("one", "one"),
            ("", ""),
            ("a\nb\r\nc\n\n", "a\r\nb\r\nc\r\n\r\n"),
            ("\r\r\n\r", "\r\r\n\r"),
            ("三 👩‍🚀\n", "三 👩‍🚀\r\n"),
        ] {
            assert_eq!(*units_of(text), units(is_there), "{text:?}");
        }
    }
}
