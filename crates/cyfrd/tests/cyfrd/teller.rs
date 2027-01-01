// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A teller for a home that is a process of its own, whichever program's
//! test starts it.

use std::io::{Read as _, Write as _};
use std::os::unix::net::UnixListener;
use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use prima::Mark;
use prima::teller::{
    Answer, Control, FRAME_HEAD_BYTES, Frame, FrameKind, IntakeKey, Job, Opening, TellerRefusal,
    VERSION,
};

pub(crate) const HOME: &str = "abcdefghijklmnop";
/// How long a test waits for anything.
pub(crate) const WITHIN: Duration = Duration::from_secs(20);

/// A teller that greets whoever greets it, and does nothing else. It is gone
/// when the test is, with its thread and its socket.
pub(crate) struct Teller {
    /// Each opening it was told of, in order.
    pub(crate) openings: Arc<Mutex<Vec<Opening>>>,
    /// How often it was greeted.
    pub(crate) greeted: Arc<AtomicUsize>,
    /// Heard once for each greeting it keeps waiting.
    pub(crate) kept: mpsc::Receiver<()>,
    pub(crate) listener: Arc<UnixListener>,
    greets: Option<thread::JoinHandle<()>>,
}

/// How it answers.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Does {
    Greet,
    /// Greets whoever only asks, and lets whoever says which opening it is
    /// wait.
    Keep,
    /// Has nothing to do with anybody.
    Refuse,
    /// The same with whoever says which opening it is.
    RefuseOpenings,
}

impl Teller {
    pub(crate) fn new(at: &Path, does: Does) -> Self {
        let listener = Arc::new(UnixListener::bind(at).unwrap());
        let (openings, greeted) = (Arc::default(), Arc::default());
        let (waits, kept) = mpsc::channel();
        let greets = {
            let listener = listener.clone();
            let told = (Arc::clone(&openings), Arc::clone(&greeted));
            thread::spawn(move || greets(&listener, (&told.0, &told.1), does, &waits))
        };
        Self {
            openings,
            greeted,
            kept,
            listener,
            greets: Some(greets),
        }
    }
}

impl Drop for Teller {
    fn drop(&mut self) {
        // Whoever waits for the next to come is told that nobody does.
        rustix::net::shutdown(&*self.listener, rustix::net::Shutdown::Both).unwrap();
        let greeted = self.greets.take().unwrap().join();
        // What it was asked and is not to be fails the test, unless something
        // has already.
        if !thread::panicking() {
            greeted.unwrap();
        }
    }
}

fn greets(
    listener: &UnixListener,
    (openings, greeted): (&Mutex<Vec<Opening>>, &AtomicUsize),
    does: Does,
    waits: &mpsc::Sender<()>,
) {
    let mut kept = Vec::new();
    while let Ok((mut stream, _)) = listener.accept() {
        // A home that ends meanwhile is one that says no more.
        stream.set_read_timeout(Some(WITHIN)).unwrap();
        let mut head = [0; FRAME_HEAD_BYTES];
        if stream.read_exact(&mut head).is_err() {
            continue;
        }
        let (kind, length): (FrameKind, usize) = FrameKind::read(head).unwrap();
        let mut payload = vec![0; length];
        if stream.read_exact(&mut payload).is_err() {
            continue;
        }
        let Frame::Control(control) = Frame::read(kind, payload).unwrap() else {
            panic!("a job is no data")
        };
        let Control::Job(job) = *control else {
            panic!("a home asks for jobs")
        };
        // It is asked which home this is as well, which no test here is about.
        let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap();
        let now = now.as_millis().try_into().unwrap();
        if let Some(vouched) = sanctum::testing::vouched(&job, now) {
            let _ = stream.write_all(&Frame::from(vouched).write().unwrap());
            continue;
        }
        let Job::Hello { home, opening, .. } = job else {
            panic!("nothing else is asked")
        };
        assert_eq!(home.to_string(), HOME);
        greeted.fetch_add(1, Ordering::SeqCst);
        if does == Does::Keep && opening.is_some() {
            kept.push(stream);
            let _ = waits.send(());
            continue;
        }
        let refuses = does == Does::RefuseOpenings && opening.is_some();
        let answer = if refuses || does == Does::Refuse {
            Answer::Refused {
                why: TellerRefusal::OtherHome,
                sent: false,
            }
        } else {
            let mut openings = openings.lock().unwrap();
            openings.extend(opening);
            Answer::Hello {
                v: VERSION.to_owned(),
                floor: openings.iter().map(Opening::mark).reduce(Mark::furthest),
                intake: IntakeKey {
                    kid: "k1".to_owned(),
                    public_key: "p".repeat(87),
                },
            }
        };
        let _ = stream.write_all(&Frame::from(answer).write().unwrap());
    }
}
