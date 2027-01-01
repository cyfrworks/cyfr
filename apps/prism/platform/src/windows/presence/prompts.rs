// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The prompts of Windows Hello that are on the screen. Windows tells of none
//! whose it is, and which lies over which goes by what somebody pressed last.
//! Only what one says tells it from another program's.

use std::iter::successors;

use windows::Win32::Foundation::{HWND, LPARAM, WPARAM};
use windows::Win32::System::Com::{
    CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx, CoUninitialize,
};
use windows::Win32::System::Variant::VARIANT;
use windows::Win32::UI::Accessibility::{
    CUIAutomation8, IUIAutomation2, IUIAutomationCondition, TreeScope_Descendants,
    UIA_NamePropertyId,
};
use windows::Win32::UI::WindowsAndMessaging::{FindWindowExW, PostMessageW, WM_CLOSE};
use windows::core::{PCWSTR, Result, w};

/// What the windows are of in which Windows Hello asks.
const PROMPT: PCWSTR = w!("Credential Dialog Xaml Host");

/// How long a window that does not answer is waited for, in milliseconds.
const READS_MS: u32 = 1_000;

/// Tells the prompt to close that says what CYFR `said`, as its person would
/// close it. Called off by Windows' own way a question is forgotten, and its
/// window stays there with nobody behind it. Where none says it, none is told.
pub fn closes(said: &str) {
    closes_of(there(), said);
}

/// Of `these` windows tells each to close that says what CYFR `said`.
#[expect(unsafe_code, reason = "a message to a window has no safe way in")]
fn closes_of(these: impl Iterator<Item = HWND>, said: &str) {
    let Ok(reads) = Reads::out(said) else {
        return;
    };
    for its in these.filter(|it| reads.says(*it)) {
        // SAFETY: the message says no more than that, and one to a window that
        // is gone is refused.
        let _ = unsafe { PostMessageW(Some(its), WM_CLOSE, WPARAM(0), LPARAM(0)) };
    }
}

/// Those that are there now, for whichever program.
#[expect(unsafe_code, reason = "others' windows have no safe way in")]
fn there() -> impl Iterator<Item = HWND> {
    let next = |after: Option<HWND>| {
        // SAFETY: it only looks.
        unsafe { FindWindowExW(None, after, PROMPT, None) }.ok()
    };
    successors(next(None), move |it| next(Some(*it)))
}

/// What finds a sentence in a window of another program's, as what reads the
/// screen out to its person does.
struct Reads {
    reader: IUIAutomation2,
    says: IUIAutomationCondition,
    /// Goes after both.
    _com: Com,
}

impl Reads {
    #[expect(unsafe_code, reason = "what reads a screen has no safe way in")]
    fn out(said: &str) -> Result<Self> {
        let com = Com::begins()?;
        // SAFETY: the class is Windows' own, and is of the type it is read as.
        let reader: IUIAutomation2 =
            unsafe { CoCreateInstance(&CUIAutomation8, None, CLSCTX_INPROC_SERVER) }?;
        // SAFETY: it takes a number.
        unsafe { reader.SetConnectionTimeout(READS_MS) }?;
        // SAFETY: as above.
        unsafe { reader.SetTransactionTimeout(READS_MS) }?;
        // SAFETY: a name is a text.
        let says =
            unsafe { reader.CreatePropertyCondition(UIA_NamePropertyId, &VARIANT::from(said)) }?;
        Ok(Self {
            reader,
            says,
            _com: com,
        })
    }

    /// Whether `window` says it by now.
    #[expect(unsafe_code, reason = "what reads a screen has no safe way in")]
    fn says(&self, window: HWND) -> bool {
        // SAFETY: of a window that is gone it says an error.
        let Ok(whole) = (unsafe { self.reader.ElementFromHandle(window) }) else {
            return false;
        };
        // SAFETY: both are there for as long as this is.
        unsafe { whole.FindFirst(TreeScope_Descendants, &self.says) }.is_ok()
    }
}

/// This thread's share of what Windows calls its own classes by.
struct Com;

impl Com {
    #[expect(unsafe_code, reason = "COM has no safe way in")]
    fn begins() -> Result<Self> {
        // SAFETY: it takes nothing, and where it is refused nothing ends it.
        unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) }.ok()?;
        Ok(Self)
    }
}

impl Drop for Com {
    #[expect(unsafe_code, reason = "COM has no safe way in")]
    fn drop(&mut self) {
        // SAFETY: it ends what `begins` began on this thread, once.
        unsafe { CoUninitialize() };
    }
}

#[cfg(test)]
mod tests;
