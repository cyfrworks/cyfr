// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One question of Windows Hello's, from before it is asked until nothing of it
//! is left. One thread sees to all of that. It hears of each end by the same
//! signal, be it that Windows has an answer or that nobody waits for one.

use std::os::windows::io::{AsRawHandle as _, FromRawHandle as _, OwnedHandle};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::thread::sleep;
use std::time::{Duration, Instant};

use prism_host::keys::PresenceError;
use prism_host::outside::{Clock, Steady};
use windows::Security::Credentials::UI::UserConsentVerificationResult as Came;
use windows::Win32::Foundation::{HANDLE, HWND, WAIT_FAILED};
use windows::Win32::System::Threading::{CreateEventW, INFINITE, SetEvent};
use windows::Win32::UI::Input::KeyboardAndMouse::EnableWindow;
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DestroyWindow, DispatchMessageW, MSG, MWMO_INPUTAVAILABLE,
    MsgWaitForMultipleObjectsEx, PM_REMOVE, PeekMessageW, QS_ALLINPUT, SWP_NOACTIVATE, SWP_NOMOVE,
    SWP_NOSIZE, SWP_SHOWWINDOW, SetWindowPos, WINDOW_EX_STYLE, WS_POPUP,
};
use windows::core::{Error, PCWSTR, Result, w};
use windows_future::{AsyncStatus, IAsyncAction, IAsyncOperation};

/// When its person was there, or why they were not.
type Answer = std::result::Result<Steady, PresenceError>;

/// Where a question is put.
pub trait Desk: Send + 'static {
    /// How long a question that was taken back is seen after while the computer
    /// is awake. Windows takes half a second to close one, now and then some
    /// more, and asks again in another window after a PIN that was wrong.
    const GIVEN_UP: Duration = Duration::from_secs(15);

    /// Puts it up, over the window that it hands back.
    fn asks(&self, said: &str)
    -> std::result::Result<(HWND, IAsyncOperation<Came>), PresenceError>;

    /// Has whatever window close in which CYFR is asking what it `said`.
    fn closes(&self, said: &str);
}

/// The questions of one program, one after the other: the next is asked once
/// nothing of the one before is left, or it was given up. Two may say the same.
pub struct Line {
    one: Mutex<()>,
    now: Mutex<Weak<Question>>,
    has_ended: AtomicBool,
}

impl Line {
    pub const fn new() -> Self {
        Self {
            one: Mutex::new(()),
            now: Mutex::new(Weak::new()),
            has_ended: AtomicBool::new(false),
        }
    }

    /// Takes back what is asked now and sees it to its end. Nothing is asked
    /// after that.
    pub fn ends(&self) {
        self.has_ended.store(true, Ordering::SeqCst);
        let now = held(&self.now).upgrade();
        if let Some(question) = now {
            question.takes_back();
        }
        drop(held(&self.one));
    }
}

/// What `desk` answers to what is `said`, and when that was by `clock`. Whoever
/// waits for it no more has the question taken back.
pub async fn asked(
    line: &'static Line,
    desk: impl Desk,
    said: String,
    clock: Arc<dyn Clock>,
) -> Answer {
    struct Waits(Arc<Question>);
    impl Drop for Waits {
        fn drop(&mut self) {
            self.0.takes_back();
        }
    }
    let question = Question::new().map_err(|_| PresenceError::Unavailable)?;
    let waits = Waits(Arc::new(question));
    let its = waits.0.clone();
    let goes = IAsyncAction::spawn(move || {
        its.goes(line, &desk, &said, clock);
        Ok(())
    });
    // However that ends, what it came to is the question's to say.
    let _ = goes.await;
    waits.0.answer().unwrap_or(Err(PresenceError::Cancelled))
}

/// How long until it is looked at again whether a question is gone that was
/// taken back.
const AGAIN: Duration = Duration::from_millis(50);

struct Question {
    signal: Signal,
    came: Mutex<State>,
}

#[derive(Default)]
struct State {
    answer: Option<Answer>,
    is_taken_back: bool,
}

impl Question {
    fn new() -> Result<Self> {
        Ok(Self {
            signal: Signal::new()?,
            came: Mutex::default(),
        })
    }

    /// What it came to. One that was taken back came to nothing, whatever
    /// Windows says of it, and whenever.
    fn answer(&self) -> Option<Answer> {
        let came = held(&self.came);
        match came.is_taken_back {
            true => Some(Err(PresenceError::Cancelled)),
            false => came.answer,
        }
    }

    /// The first one counts.
    fn answers(&self, answer: Answer) {
        held(&self.came).answer.get_or_insert(answer);
        self.signal.gives();
    }

    fn takes_back(&self) {
        held(&self.came).is_taken_back = true;
        self.signal.gives();
    }

    /// Asks, and sees it to its end.
    fn goes<D: Desk>(self: &Arc<Self>, line: &Line, desk: &D, said: &str, clock: Arc<dyn Clock>) {
        let _one = held(&line.one);
        *held(&line.now) = Arc::downgrade(self);
        if self.answer().is_some() || line.has_ended.load(Ordering::SeqCst) {
            return;
        }
        let (window, prompt) = match desk.asks(said) {
            Ok(asked) => asked,
            Err(why) => return self.answers(Err(why)),
        };
        let stands_by = StandsBy::behind(window);
        let its = self.clone();
        let tells = prompt.when(move |came| {
            // Its person is there now, whenever that is heard of.
            let now = clock.now().steady;
            let answer = came.map_or(Err(PresenceError::Failed), told);
            its.answers(answer.map(|()| now));
        });
        let mut is_heard = tells.is_ok();
        while is_heard && self.answer().is_none() {
            is_heard = self.signal.rests(INFINITE).is_ok();
        }
        // Nobody waits for it, or nobody would hear of its answer. It is over
        // where Windows says so, and not as a window of it has closed.
        let is_up = || prompt.Status() == Ok(AsyncStatus::Started);
        let mut left = D::GIVEN_UP;
        while is_up() && !left.is_zero() {
            let began = Instant::now();
            desk.closes(said);
            if self.signal.rests(AGAIN.as_millis() as u32).is_err() {
                sleep(AGAIN);
            }
            // No look takes more of it than that: as the computer sleeps the
            // clock goes on, and nothing else does.
            left = left.saturating_sub(began.elapsed().min(D::GIVEN_UP / 3));
        }
        if is_up() {
            takes_presses(window);
        }
        drop(stands_by);
        if !is_heard {
            self.answers(Err(PresenceError::Failed));
        }
    }
}

/// Has `window` take presses again. Windows Hello gives them back only as its
/// question is over, and with one that was given up its person would have
/// nothing of CYFR's to press.
#[expect(unsafe_code, reason = "a window has no safe way in")]
fn takes_presses(window: HWND) {
    // SAFETY: of a window that is gone it is refused.
    let _ = unsafe { EnableWindow(window, true) };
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

/// What a thread waits for beside the messages to its windows. One that is
/// given while nobody waits is there for who waits next.
struct Signal(OwnedHandle);

impl Signal {
    #[expect(unsafe_code, reason = "Win32 is C")]
    fn new() -> Result<Self> {
        // SAFETY: it takes nothing.
        let event = unsafe { CreateEventW(None, false, false, None) }?;
        // SAFETY: it was made just now, and is nobody else's.
        Ok(Self(unsafe { OwnedHandle::from_raw_handle(event.0) }))
    }

    fn event(&self) -> HANDLE {
        HANDLE(self.0.as_raw_handle())
    }

    #[expect(unsafe_code, reason = "Win32 is C")]
    fn gives(&self) {
        // SAFETY: the event is there for as long as this is.
        let _ = unsafe { SetEvent(self.event()) };
    }

    /// Waits until it is given, a message comes or `most` milliseconds are over,
    /// and hands on what came to this thread's windows.
    #[expect(unsafe_code, reason = "Windows' messages have no safe way in")]
    fn rests(&self, most: u32) -> Result<()> {
        let events = [self.event()];
        // SAFETY: the event is there for as long as this is.
        let came = unsafe {
            MsgWaitForMultipleObjectsEx(Some(&events), most, QS_ALLINPUT, MWMO_INPUTAVAILABLE)
        };
        if came == WAIT_FAILED {
            return Err(Error::from_thread());
        }
        let mut message = MSG::default();
        // SAFETY: `message` is written to.
        while unsafe { PeekMessageW(&mut message, None, 0, 0, PM_REMOVE) }.as_bool() {
            // SAFETY: it is a message this thread was just handed.
            unsafe { DispatchMessageW(&message) };
        }
        Ok(())
    }
}

/// An empty window, which takes the front where no other of CYFR's can.
///
/// Windows Hello has the window that it asks over take no press, and takes its
/// own away before that one takes any again. Windows gives the front to
/// another program's then, and CYFR could not have it back. So this one lies
/// behind the window that asks for as long as the question is up. It takes the
/// front from nobody, and what is typed into it goes nowhere. As it goes, Windows
/// gives the front to the window that lay over it, or to the next of CYFR's.
///
/// It belongs to one that is never shown. With none it would be in the taskbar,
/// and as the asking window's own it would bring that before the prompt as its
/// person presses beside it.
struct StandsBy(
    Window,
    #[expect(dead_code, reason = "the first is of it")] Window,
);

impl StandsBy {
    #[expect(unsafe_code, reason = "a window has no safe way in")]
    fn behind(window: HWND) -> Result<Self> {
        let never_shown = Window::new(None)?;
        let it = Self(Window::new(Some(never_shown.0))?, never_shown);
        let stays = SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE;
        // SAFETY: it is this thread's own window. Where `window` is gone it is
        // refused.
        unsafe { SetWindowPos(it.0.0, Some(window), 0, 0, 0, 0, stays | SWP_SHOWWINDOW) }?;
        Ok(it)
    }
}

/// A window of this thread's, of no size and of a class that Windows has.
struct Window(HWND);

impl Window {
    #[expect(unsafe_code, reason = "a window has no safe way in")]
    fn new(of: Option<HWND>) -> Result<Self> {
        let (plain, class) = (WINDOW_EX_STYLE::default(), w!("STATIC"));
        let (name, none) = (PCWSTR::null(), None);
        // SAFETY: nothing is handed on to it.
        let window = unsafe {
            CreateWindowExW(
                plain, class, name, WS_POPUP, 0, 0, 0, 0, of, none, None, None,
            )
        };
        window.map(Self)
    }
}

impl Drop for Window {
    #[expect(unsafe_code, reason = "a window has no safe way in")]
    fn drop(&mut self) {
        // SAFETY: it is this thread's own window, and goes with what it belongs
        // to where that went first.
        let _ = unsafe { DestroyWindow(self.0) };
    }
}

fn held<T>(one: &Mutex<T>) -> MutexGuard<'_, T> {
    one.lock().unwrap_or_else(PoisonError::into_inner)
}

#[cfg(test)]
mod tests;
