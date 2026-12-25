// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The program itself, started as whoever supervises a home starts it, with
//! a teller beside it that holds no key: what it is told by its exit, what it
//! says over its status pipe, and what it leaves for the next opening.

use std::io::{BufRead as _, BufReader, Read as _, Write as _};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::os::unix::fs::{DirBuilderExt as _, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::thread;
use std::time::{Duration, Instant};

use prima::teller::{
    Answer, Control, FRAME_HEAD_BYTES, Frame, FrameKind, IntakeKey, Job, Opening, VERSION,
};
use rustix::process::{Pid, Signal, kill_process};
use serde_json::{Value, json};

#[path = "cyfrd/ends.rs"]
mod ends;
#[path = "cyfrd/hosted.rs"]
mod hosted;

const HOME: &str = "abcdefghijklmnop";
/// How long a test waits for anything.
const WITHIN: Duration = Duration::from_secs(20);

/// One home's folders, gone when the test is.
struct Place(PathBuf);

impl Place {
    fn new() -> Self {
        static MADE: AtomicUsize = AtomicUsize::new(0);
        let nth = MADE.fetch_add(1, Ordering::Relaxed);
        let name = format!("cyfrd-{}-{nth}", std::process::id());
        let place = std::env::temp_dir().join(name);
        let made = |path: &Path| std::fs::DirBuilder::new().mode(0o700).create(path);
        made(&place).unwrap();
        for folder in ["home", "run"] {
            made(&place.join(folder)).unwrap();
        }
        Self(place)
    }

    fn at(&self, name: &str) -> PathBuf {
        self.0.join(name)
    }

    /// The description of a home here, reached at `port`, with `more`.
    fn describes(&self, port: u16, more: &Value) -> PathBuf {
        let mut whole = json!({
            "version": 1,
            "home_id": HOME,
            "folder": self.at("home"),
            "teller": self.at("run/teller.sock"),
            "directory": "http://127.0.0.1:1",
            "listeners": {
                "loopback": { "bind": format!("127.0.0.1:{port}"), "hosts": ["localhost"] },
                "home": { "socket": self.at("run/http.sock"), "hosts": ["home.example"] },
            },
        });
        for (name, value) in more.as_object().unwrap() {
            whole[name] = value.clone();
        }
        let path = self.at(&format!("home-{port}.json"));
        std::fs::write(&path, whole.to_string()).unwrap();
        std::fs::set_permissions(&path, PermissionsExt::from_mode(0o400)).unwrap();
        path
    }
}

impl Drop for Place {
    fn drop(&mut self) {
        // A test that failed is already on its way out.
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// A teller that greets whoever greets it, and does nothing else. It answers
/// each opening it was told of, in order.
fn teller(at: &Path) -> Arc<Mutex<Vec<Opening>>> {
    let (listener, told) = (UnixListener::bind(at).unwrap(), Arc::default());
    let openings: Arc<Mutex<Vec<Opening>>> = Arc::clone(&told);
    thread::spawn(move || {
        while let Ok((mut stream, _)) = listener.accept() {
            let mut head = [0; FRAME_HEAD_BYTES];
            if stream.read_exact(&mut head).is_err() {
                continue;
            }
            let (kind, length): (FrameKind, usize) = FrameKind::read(head).unwrap();
            let mut payload = vec![0; length];
            stream.read_exact(&mut payload).unwrap();
            let Frame::Control(control) = Frame::read(kind, payload).unwrap() else {
                panic!("a job is no data")
            };
            let Control::Job(Job::Hello { home, opening, .. }) = *control else {
                panic!("nothing but a greeting is asked")
            };
            assert_eq!(home.to_string(), HOME);
            let mut openings = openings.lock().unwrap();
            openings.extend(opening);
            let answer = Answer::Hello {
                v: VERSION.to_owned(),
                floor: openings.last().map(|opening| opening.generation),
                intake: IntakeKey {
                    kid: "k1".to_owned(),
                    public_key: "p".repeat(87),
                },
            };
            let answer = Frame::from(answer).write().unwrap();
            stream.write_all(&answer).unwrap();
        }
    });
    told
}

/// A port that is a test's own. The machine gives out none of these by
/// itself, to whoever listens at any or connects from any: one of those may be
/// somebody else's again before the home listens at it.
fn port() -> u16 {
    static MADE: AtomicUsize = AtomicUsize::new(0);
    const FIRST: usize = 10_000;
    // The machine's own begin at 32768.
    const MANY: usize = 20_000;
    // Another process of tests begins somewhere else.
    let begin = std::process::id() as usize * 101;
    loop {
        let nth = MADE.fetch_add(1, Ordering::Relaxed);
        let port = u16::try_from(FIRST + (begin + nth) % MANY).unwrap();
        if TcpListener::bind(("127.0.0.1", port)).is_ok() {
            return port;
        }
    }
}

/// A home that was started, and what it says over its status pipe.
struct Started {
    process: Child,
    /// Each line, and then nothing once the pipe is closed.
    lines: mpsc::Receiver<Value>,
}

impl Started {
    /// Starts the home `description` describes, with its status on
    /// descriptor 5.
    fn new(place: &Place, description: &Path) -> Self {
        Self::with(place, |pipe| {
            // A shell hands the pipe on: nothing safe in Rust does.
            let mut starts = Command::new("sh");
            starts
                .args(["-c", "exec \"$0\" serve --description \"$1\" 5>\"$2\""])
                .arg(env!("CARGO_BIN_EXE_cyfrd"))
                .args([description, pipe])
                .stdin(Stdio::null());
            starts
        })
    }

    /// Starts what `starts` says of the path of the status pipe.
    fn with(place: &Place, starts: impl FnOnce(&Path) -> Command) -> Self {
        static MADE: AtomicUsize = AtomicUsize::new(0);
        let pipe = place.at(&format!("status-{}", MADE.fetch_add(1, Ordering::Relaxed)));
        let made = rustix::fs::mknodat(
            rustix::fs::CWD,
            &pipe,
            rustix::fs::FileType::Fifo,
            rustix::fs::Mode::from_raw_mode(0o600),
            0,
        );
        made.unwrap();
        let process = starts(&pipe).stderr(Stdio::piped()).spawn().unwrap();
        let (says, lines) = mpsc::channel();
        let read = BufReader::new(std::fs::File::open(&pipe).unwrap());
        thread::spawn(move || {
            for line in read.lines() {
                let line = serde_json::from_str(&line.unwrap()).unwrap();
                if says.send(line).is_err() {
                    break;
                }
            }
        });
        Self { process, lines }
    }

    /// Started, and open: it lets people in.
    fn open(place: &Place, description: &Path) -> Self {
        Self::new(place, description).ready()
    }

    /// This one, once it says that it is open.
    fn ready(self) -> Self {
        let Some(ready) = self.line() else {
            let (code, said) = self.ended();
            panic!("it ends with {code} and does not open: {said}");
        };
        assert_eq!(ready["t"], "ready");
        assert!(ready["activation"].as_str().unwrap().starts_with("act_"));
        self
    }

    /// The next line, or none once it says nothing more.
    fn line(&self) -> Option<Value> {
        match self.lines.recv_timeout(WITHIN) {
            Ok(line) => Some(line),
            Err(mpsc::RecvTimeoutError::Disconnected) => None,
            Err(mpsc::RecvTimeoutError::Timeout) => panic!("it says nothing"),
        }
    }

    fn tells(&self, signal: Signal) {
        let id = Pid::from_child(&self.process);
        kill_process(id, signal).unwrap();
    }

    /// How it ended, and what it wrote as it did.
    fn ended(mut self) -> (i32, String) {
        let until = Instant::now() + WITHIN;
        let status = loop {
            if let Some(status) = self.process.try_wait().unwrap() {
                break status;
            }
            assert!(Instant::now() < until, "it does not end");
            thread::sleep(Duration::from_millis(5));
        };
        let mut said = String::new();
        let mut errors = self.process.stderr.take().unwrap();
        errors.read_to_string(&mut said).unwrap();
        (status.code().expect("no signal ends it"), said)
    }
}

impl Drop for Started {
    fn drop(&mut self) {
        // One that ended is gone already.
        let _ = self.process.kill();
        let _ = self.process.wait();
    }
}

/// The status line of the answer to `GET <path>` for `host`.
fn asks(mut stream: impl std::io::Read + std::io::Write, host: &str, path: &str) -> String {
    let request = format!("GET {path} HTTP/1.1\r\nhost: {host}\r\nconnection: close\r\n\r\n");
    stream.write_all(request.as_bytes()).unwrap();
    let mut answer = String::new();
    stream.read_to_string(&mut answer).unwrap();
    answer.lines().next().unwrap_or_default().to_owned()
}

fn runs(arguments: &[&str]) -> (i32, String) {
    let ran = Command::new(env!("CARGO_BIN_EXE_cyfrd"))
        .args(arguments)
        .output()
        .unwrap();
    let said = String::from_utf8(ran.stderr).unwrap();
    (ran.status.code().unwrap(), said)
}

#[test]
fn what_it_cannot_be_started_with_is_said_and_not_tried_again() {
    for arguments in [
        &[][..],
        &["serve"],
        &["serve", "--description"],
        &["admin", "schema"],
        &["serve", "--description", "/x", "--teller", "/y"],
    ] {
        let (code, said) = runs(arguments);
        assert_eq!(code, 78);
        assert!(said.contains("usage"), "{said}");
    }
    let (code, said) = runs(&["serve", "--description", "/nowhere/home.json"]);
    assert_eq!(code, 78);
    assert!(said.contains("cannot be read"), "{said}");

    let place = Place::new();
    let unknown = place.describes(port(), &json!({ "colour": "blue" }));
    let (code, said) = runs(&["serve", "--description", unknown.to_str().unwrap()]);
    assert_eq!(
        (code, said.contains("colour"), said.contains("blue")),
        (78, true, false)
    );
    // Nothing of the home was touched.
    assert_eq!(std::fs::read_dir(place.at("home")).unwrap().count(), 0);
}

#[test]
fn a_home_opens_serves_and_closes_and_the_next_opening_goes_on() {
    let place = Place::new();
    let told = teller(&place.at("run/teller.sock"));
    let (at, host) = (port(), port());
    let locus = json!({
        "worker": "http://127.0.0.1:1",
        "service": "wrk_home",
        "host_api": format!("http://127.0.0.1:{host}"),
        "host_bind": format!("127.0.0.1:{host}"),
        "secret": "07".repeat(32),
    });
    let description = place.describes(at, &json!({ "status_fd": 5, "locus": locus }));
    let started = Started::open(&place, &description);
    let here: SocketAddr = ([127, 0, 0, 1], at).into();
    let there = place.at("run/http.sock");
    // It answers to its own names, each on its own listener.
    let local = || TcpStream::connect(here).unwrap();
    let hosted = || UnixStream::connect(&there).unwrap();
    let (no_page, elsewhere) = ("HTTP/1.1 404 Not Found", "HTTP/1.1 421 Misdirected Request");
    let localhost = format!("localhost:{at}");
    assert_eq!(asks(local(), &localhost, "/nothing"), no_page);
    assert_eq!(asks(local(), "home.example", "/nothing"), elsewhere);
    assert_eq!(asks(hosted(), "home.example", "/nothing"), no_page);
    assert_eq!(asks(hosted(), "localhost", "/nothing"), elsewhere);
    // And to the runners of its Locus, who have no screen to ask for.
    let runner = TcpStream::connect(SocketAddr::from(([127, 0, 0, 1], host))).unwrap();
    assert_eq!(asks(runner, "127.0.0.1", "/"), no_page);
    let mode = std::fs::metadata(&there).unwrap().permissions().mode();
    assert_eq!(mode & 0o777, 0o660);

    // Whoever opens it meanwhile is told to try again, and changes nothing.
    let other = place.describes(port(), &json!({}));
    let (code, said) = runs(&["serve", "--description", other.to_str().unwrap()]);
    assert_eq!(code, 75, "{said}");
    assert_eq!(asks(hosted(), "home.example", "/nothing"), no_page);

    started.tells(Signal::TERM);
    let exit = json!({ "t": "exit", "generation": 1 });
    assert_eq!((started.line(), started.line()), (Some(exit), None));
    let (code, said) = started.ended();
    assert_eq!((code, said.as_str()), (0, ""));

    let started = Started::open(&place, &description);
    let generations: Vec<_> = told
        .lock()
        .unwrap()
        .iter()
        .map(|opening| opening.generation.get())
        .collect();
    assert_eq!(generations, [1, 2]);
    started.tells(Signal::INT);
    assert_eq!(started.ended().0, 0);
}

#[test]
fn a_home_that_cannot_be_reached_says_so_at_once_and_leaves_nothing_behind() {
    let place = Place::new();
    let _told = teller(&place.at("run/teller.sock"));
    let taken = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let at = taken.local_addr().unwrap().port();
    let description = place.describes(at, &json!({}));
    let began = Instant::now();
    let (code, said) = runs(&["serve", "--description", description.to_str().unwrap()]);
    let within = began.elapsed();
    assert_eq!(code, 75, "{said}");
    assert!(said.contains("cannot be listened at"), "{said}");
    // What a home begins has 15 s to end. This one had begun nothing.
    assert!(within < Duration::from_secs(5), "{within:?}");

    // The next opening finds the home let go of.
    drop(taken);
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    let started = Started::open(&place, &description);
    started.tells(Signal::TERM);
    assert_eq!(started.ended().0, 0);
}

#[test]
fn a_home_ends_with_whoever_supervises_it() {
    let place = Place::new();
    let _told = teller(&place.at("run/teller.sock"));
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    // The shell holds the only end there is to read.
    let script = "mkfifo \"$2\"; (head -n 1 <\"$2\" >/dev/null) & \
        exec \"$0\" serve --description \"$1\" 5>\"$2\"";
    let process = Command::new("sh")
        .args(["-c", script])
        .arg(env!("CARGO_BIN_EXE_cyfrd"))
        .args([&description, &place.at("status")])
        .stdin(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    // Once it has read that the home is open it reads no more, and is gone.
    let started = Started {
        process,
        lines: mpsc::channel().1,
    };
    let (code, said) = started.ended();
    assert_eq!((code, said.as_str()), (0, ""));
}

#[test]
fn a_teller_that_is_not_there_is_waited_for_until_somebody_says_stop() {
    let place = Place::new();
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    let started = Started::new(&place, &description);
    thread::sleep(Duration::from_millis(200));
    let began = Instant::now();
    started.tells(Signal::TERM);
    // It was never open, and it says nothing of having closed.
    assert_eq!(started.line(), None);
    assert_eq!(started.ended().0, 0);
    assert!(began.elapsed() < Duration::from_secs(5));
    assert_eq!(std::fs::read_dir(place.at("home")).unwrap().count(), 0);
}

#[test]
fn a_home_that_lost_its_file_writes_nothing_and_ends() {
    let place = Place::new();
    let _told = teller(&place.at("run/teller.sock"));
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    let started = Started::open(&place, &description);
    // As if another machine had taken the home.
    arca::testkit::by_hand(&place.at("home"), "UPDATE leases SET generation = 9");
    assert_eq!(started.line(), None, "it does not say that it closed");
    let (code, said) = started.ended();
    assert_eq!(code, 70);
    assert!(said.contains("another's"), "{said}");
}
