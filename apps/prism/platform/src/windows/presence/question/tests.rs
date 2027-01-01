// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::pin::pin;
use std::sync::atomic::{AtomicU64, AtomicUsize};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::task::{Context, Poll, Waker};

use prism_host::outside::Now;
use windows::Win32::UI::Input::KeyboardAndMouse::IsWindowEnabled;

use super::*;

/// A clock that is looked at: each look is a moment of its own.
#[derive(Default)]
struct Looks(AtomicU64);

impl Clock for Looks {
    fn now(&self) -> Now {
        let steady = self.0.fetch_add(1, Ordering::SeqCst);
        Now { steady, wall: 0 }
    }
}

/// What a desk of no screen was told, in its order.
type Told = Arc<Mutex<Vec<String>>>;

/// What a desk says whose window takes presses while it is asked over.
const GIVEN_BACK: &str = "its window takes presses";

#[expect(unsafe_code, reason = "a window has no safe way in")]
fn is_enabled(window: HWND) -> bool {
    // SAFETY: it only looks, and one that is none is not.
    unsafe { IsWindowEnabled(window) }.as_bool()
}

/// A desk whose prompts are no windows. What its person does comes by `does`,
/// and a prompt that is told to close does so at the `closes_at`th time.
struct Tried {
    told: Told,
    person: Mutex<Option<Receiver<Came>>>,
    does: Sender<Came>,
    closes_at: usize,
    on_close: Came,
    /// How long the computer sleeps as the first is told to close.
    sleeps: Duration,
    /// The window that it asks over, or none.
    over: isize,
    closed: AtomicUsize,
    refuses: Option<PresenceError>,
}

impl Tried {
    fn new(told: &Told, closes_at: usize) -> Self {
        let (does, person) = channel();
        Self {
            told: told.clone(),
            person: Mutex::new(Some(person)),
            does,
            closes_at,
            on_close: Came::Canceled,
            sleeps: Duration::ZERO,
            over: 0,
            closed: AtomicUsize::new(0),
            refuses: None,
        }
    }

    /// One whose person has done `came` before anybody looks.
    fn done(told: &Told, came: Came) -> Self {
        let it = Self::new(told, 0);
        it.does.send(came).unwrap();
        it
    }

    fn says(&self, what: &str) {
        held(&self.told).push(what.to_owned());
    }
}

impl Desk for Tried {
    const GIVEN_UP: Duration = Duration::from_millis(400);

    fn asks(
        &self,
        said: &str,
    ) -> std::result::Result<(HWND, IAsyncOperation<Came>), PresenceError> {
        self.says(&format!("asks {said}"));
        if let Some(why) = self.refuses {
            return Err(why);
        }
        let person = held(&self.person).take().expect("it is asked once");
        let prompt = IAsyncOperation::spawn(move || person.recv().map_err(|_| Error::empty()));
        Ok((HWND(self.over as *mut _), prompt))
    }

    fn closes(&self, said: &str) {
        self.says(&format!("closes {said}"));
        if is_enabled(HWND(self.over as *mut _)) {
            self.says(GIVEN_BACK);
        }
        let before = self.closed.fetch_add(1, Ordering::SeqCst);
        if before == 0 {
            sleep(self.sleeps);
        }
        if before + 1 == self.closes_at {
            self.does.send(self.on_close).unwrap();
        }
    }
}

fn line() -> &'static Line {
    Box::leak(Box::new(Line::new()))
}

/// What `waits` comes to, or nothing where that takes too long.
fn comes<T>(waits: impl Future<Output = T>) -> Option<T> {
    let mut waits = pin!(waits);
    let mut context = Context::from_waker(Waker::noop());
    (0..400).find_map(|_| match waits.as_mut().poll(&mut context) {
        Poll::Ready(it) => Some(it),
        Poll::Pending => {
            sleep(Duration::from_millis(10));
            None
        }
    })
}

/// Begins to wait for what `desk` answers, and lets go of it once it `told`
/// `what`.
fn lets_go(line: &'static Line, desk: Tried, said: &str, what: &str) {
    let told = desk.told.clone();
    let clock = Arc::new(Looks::default());
    let mut waits = Box::pin(asked(line, desk, said.to_owned(), clock));
    let mut context = Context::from_waker(Waker::noop());
    assert!(waits.as_mut().poll(&mut context).is_pending());
    until(&told, what);
}

fn until(told: &Told, what: &str) {
    let is_so = (0..400).any(|_| {
        sleep(Duration::from_millis(10));
        held(told).iter().any(|it| it == what)
    });
    assert!(is_so, "never {what}: {:?}", held(told));
}

/// Waits until nothing is left of what was asked on `line`.
fn rests(line: &Line) {
    drop(held(&line.one));
}

/// Only what Windows calls verified is a person.
#[test]
fn each_answer_of_windows_is_told_for_what_it_is() {
    for (came, is) in [
        (Came::Verified, Ok(())),
        (Came::Canceled, Err(PresenceError::Cancelled)),
        (Came::RetriesExhausted, Err(PresenceError::LockedOut)),
        (Came::DeviceBusy, Err(PresenceError::Failed)),
        (Came::DeviceNotPresent, Err(PresenceError::Unavailable)),
        (Came::NotConfiguredForUser, Err(PresenceError::Unavailable)),
        (Came::DisabledByPolicy, Err(PresenceError::Unavailable)),
        (Came(99), Err(PresenceError::Unavailable)),
    ] {
        assert_eq!(told(came), is, "{came:?}");
    }
}

/// It is the moment at which Windows said so, and nobody looked at the clock
/// again. Nothing is closed.
#[test]
fn an_answer_is_of_the_moment_that_it_came() {
    let told = Told::default();
    // Once where it is there before anybody waits, and once while they do.
    for is_there in [true, false] {
        let clock = Arc::new(Looks::default());
        let desk = match is_there {
            true => Tried::done(&told, Came::Verified),
            false => Tried::new(&told, 0),
        };
        let does = desk.does.clone();
        if !is_there {
            IAsyncAction::spawn(move || {
                sleep(Duration::from_millis(100));
                does.send(Came::Verified).unwrap();
                Ok(())
            });
        }
        let at = comes(asked(line(), desk, "a".to_owned(), clock.clone()));
        assert_eq!(at, Some(Ok(0)));
        assert_eq!(clock.now().steady, 1, "the clock was looked at once");
        assert_eq!(*held(&told), ["asks a"]);
        held(&told).clear();
    }
}

#[test]
fn what_cannot_be_asked_says_why() {
    let told = Told::default();
    for why in [PresenceError::Cancelled, PresenceError::Unavailable] {
        let mut desk = Tried::new(&told, 0);
        desk.refuses = Some(why);
        let came = comes(asked(
            line(),
            desk,
            "a".to_owned(),
            Arc::new(Looks::default()),
        ));
        assert_eq!(came, Some(Err(why)));
    }
    assert_eq!(*held(&told), ["asks a", "asks a"]);
}

/// Windows may put up another window after the first was closed, as it does
/// where the PIN was wrong: it is closed for as long as Windows has no answer.
#[test]
fn a_question_that_is_taken_back_is_closed_until_it_is_over() {
    let (line, told) = (line(), Told::default());
    lets_go(line, Tried::new(&told, 3), "a", "asks a");
    rests(line);
    assert_eq!(*held(&told), ["asks a", "closes a", "closes a", "closes a"]);
    sleep(4 * AGAIN);
    assert_eq!(held(&told).len(), 4, "and no longer than that");
}

/// Two may say the same, so none is asked while the one before may yet be up.
/// One that does not close is given up.
#[test]
fn the_next_waits_for_the_end_of_one_that_was_taken_back() {
    let (line, told) = (line(), Told::default());
    let began = Instant::now();
    lets_go(line, Tried::new(&told, usize::MAX), "a", "asks a");
    let next = Tried::done(&told, Came::Verified);
    let came = comes(asked(
        line,
        next,
        "a".to_owned(),
        Arc::new(Looks::default()),
    ));
    assert_eq!(came, Some(Ok(0)));
    let most = Tried::GIVEN_UP;
    assert!(began.elapsed() >= most, "it was not waited for");
    assert!(began.elapsed() < 5 * most, "it was waited for too long");
    let told = held(&told);
    let [first, closes @ .., next] = &told[..] else {
        panic!("{told:?}");
    };
    assert_eq!([first, next], ["asks a"; 2]);
    assert!(closes.iter().all(|it| it == "closes a"), "{closes:?}");
}

/// A computer that sleeps meanwhile takes none of the time that a question has
/// to close.
#[test]
fn a_question_is_seen_to_its_end_after_a_sleep() {
    let (line, told) = (line(), Told::default());
    let mut desk = Tried::new(&told, 3);
    desk.sleeps = 3 * Tried::GIVEN_UP;
    lets_go(line, desk, "a", "asks a");
    rests(line);
    assert_eq!(*held(&told), ["asks a", "closes a", "closes a", "closes a"]);
}

/// The window that it was asked over takes presses again once it is given up,
/// though Windows Hello still holds it, and not before.
#[test]
#[expect(unsafe_code, reason = "a window has no safe way in")]
fn the_window_of_one_that_was_given_up_takes_presses() {
    let (line, told) = (line(), Told::default());
    let window = Window::new(None).unwrap();
    // SAFETY: it is this thread's own window.
    let _ = unsafe { EnableWindow(window.0, false) };
    let mut desk = Tried::new(&told, usize::MAX);
    desk.over = window.0.0 as isize;
    let clock = Arc::new(Looks::default());
    let mut waits = Box::pin(asked(line, desk, "a".to_owned(), clock));
    let mut context = Context::from_waker(Waker::noop());
    assert!(waits.as_mut().poll(&mut context).is_pending());
    // What is done to the window waits until its own thread hears of it.
    let signal = Signal::new().unwrap();
    let hears = |is_so: &dyn Fn() -> bool| {
        (0..400).any(|_| {
            signal.rests(10).unwrap();
            is_so()
        })
    };
    assert!(hears(&|| held(&told).iter().any(|it| it == "asks a")));
    drop(waits);
    assert!(hears(&|| is_enabled(window.0)), "nobody gave it back");
    assert!(hears(&|| line.one.try_lock().is_ok()), "it never ended");
    let told = held(&told);
    assert!(!told.iter().any(|it| it == GIVEN_BACK), "{told:?}");
}

#[test]
fn one_that_is_taken_back_before_its_turn_is_never_asked() {
    let (line, told) = (line(), Told::default());
    let one = held(&line.one);
    let clock = Arc::new(Looks::default());
    let mut waits = Box::pin(asked(line, Tried::new(&told, 0), "a".to_owned(), clock));
    let mut context = Context::from_waker(Waker::noop());
    assert!(waits.as_mut().poll(&mut context).is_pending());
    drop(waits);
    drop(one);
    sleep(4 * AGAIN);
    rests(line);
    assert_eq!(*held(&told), [""; 0]);
}

/// As the program ends: what is asked is over before that returns.
#[test]
fn nothing_is_asked_once_the_line_has_ended() {
    let (line, told) = (line(), Told::default());
    let desk = Tried::new(&told, 2);
    let clock = Arc::new(Looks::default());
    let mut waits = Box::pin(asked(line, desk, "a".to_owned(), clock.clone()));
    let mut context = Context::from_waker(Waker::noop());
    assert!(waits.as_mut().poll(&mut context).is_pending());
    until(&told, "asks a");
    let ends = IAsyncAction::spawn(move || {
        line.ends();
        Ok(())
    });
    assert_eq!(comes(ends.into_future()), Some(Ok(())), "it never ended");
    assert_eq!(*held(&told), ["asks a", "closes a", "closes a"]);
    assert_eq!(comes(waits), Some(Err(PresenceError::Cancelled)));
    let next = asked(line, Tried::new(&told, 0), "b".to_owned(), clock);
    assert_eq!(comes(next), Some(Err(PresenceError::Cancelled)));
    assert_eq!(held(&told).len(), 3, "nothing more was asked");
}

/// The signal counts whenever it was given, and messages are seen to meanwhile.
#[test]
fn a_signal_is_there_for_who_waits_next() {
    let signal = Signal::new().unwrap();
    signal.gives();
    let began = Instant::now();
    signal.rests(10_000).unwrap();
    signal.rests(100).unwrap();
    assert!(began.elapsed() < Duration::from_secs(5));
    assert!(began.elapsed() >= Duration::from_millis(90), "once each");
}

/// Hello can recognise a face after the program has taken back the question,
/// before the word to close reaches its window. The caller still waits for it.
#[test]
fn a_yes_that_comes_as_the_program_ends_is_none() {
    let (line, told) = (line(), Told::default());
    let mut desk = Tried::new(&told, 1);
    desk.on_close = Came::Verified;
    let clock = Arc::new(Looks::default());
    let mut waits = Box::pin(asked(line, desk, "a".to_owned(), clock));
    let mut context = Context::from_waker(Waker::noop());
    assert!(waits.as_mut().poll(&mut context).is_pending());
    until(&told, "asks a");
    line.ends();
    assert!(held(&told).iter().any(|it| it == "closes a"));
    assert_eq!(comes(waits), Some(Err(PresenceError::Cancelled)));
}

/// It was there already, and its caller had not come round to it.
#[test]
fn a_yes_that_nobody_has_heard_of_goes_with_the_end() {
    let (line, told) = (line(), Told::default());
    let one = held(&line.one);
    let desk = Tried::done(&told, Came::Verified);
    let clock = Arc::new(Looks::default());
    let mut waits = Box::pin(asked(line, desk, "a".to_owned(), clock));
    let mut context = Context::from_waker(Waker::noop());
    assert!(waits.as_mut().poll(&mut context).is_pending());
    drop(one);
    until(&told, "asks a");
    rests(line);
    line.ends();
    assert_eq!(comes(waits), Some(Err(PresenceError::Cancelled)));
}
