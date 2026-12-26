// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The program itself, started as whoever supervises a home starts it, with
//! a teller beside it that holds no key: what it is told by its exit, what it
//! says over its status pipe, and what it leaves for the next opening.

#![expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]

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

#[path = "cyfrd/admin.rs"]
mod admin;
#[path = "cyfrd/ends.rs"]
mod ends;
#[path = "cyfrd/hosted.rs"]
mod hosted;

const HOME: &str = "abcdefghijklmnop";
/// How long a test waits for anything.
const WITHIN: Duration = Duration::from_secs(20);

/// What `work` comes to, which may wait for a program that does not do what
/// it is to: past `WITHIN` the test has failed, and waits no more.
fn bounded<T: Send + 'static>(what: &str, work: impl FnOnce() -> T + Send + 'static) -> T {
    let (says, done) = mpsc::channel();
    thread::spawn(move || drop(says.send(work())));
    let done = done.recv_timeout(WITHIN);
    done.unwrap_or_else(|why| panic!("{what}: {why}"))
}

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

/// A teller that greets whoever greets it, and does nothing else. It is gone
/// when the test is, with its thread and its socket.
struct Teller {
    /// Each opening it was told of, in order.
    openings: Arc<Mutex<Vec<Opening>>>,
    /// Heard once for each greeting it keeps waiting.
    kept: mpsc::Receiver<()>,
    listener: Arc<UnixListener>,
    greets: Option<thread::JoinHandle<()>>,
}

/// One that answers every greeting.
fn teller(at: &Path) -> Teller {
    Teller::new(at, false)
}

impl Teller {
    /// One that answers whoever only asks, and with `keeps` lets whoever says
    /// which opening it is wait.
    fn new(at: &Path, keeps: bool) -> Self {
        let listener = Arc::new(UnixListener::bind(at).unwrap());
        let (openings, (waits, kept)) = (Arc::default(), mpsc::channel());
        let greets = {
            let (listener, openings) = (listener.clone(), Arc::clone(&openings));
            thread::spawn(move || greets(&listener, &openings, keeps.then_some(waits)))
        };
        Self {
            openings,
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
    openings: &Mutex<Vec<Opening>>,
    keeps: Option<mpsc::Sender<()>>,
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
        let Control::Job(Job::Hello { home, opening, .. }) = *control else {
            panic!("nothing but a greeting is asked")
        };
        assert_eq!(home.to_string(), HOME);
        if let (Some(waits), Some(_)) = (&keeps, opening) {
            kept.push(stream);
            let _ = waits.send(());
            continue;
        }
        let answer = {
            let mut openings = openings.lock().unwrap();
            openings.extend(opening);
            Answer::Hello {
                v: VERSION.to_owned(),
                floor: openings.last().map(|opening| opening.generation),
                intake: IntakeKey {
                    kid: "k1".to_owned(),
                    public_key: "p".repeat(87),
                },
            }
        };
        let _ = stream.write_all(&Frame::from(answer).write().unwrap());
    }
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

/// What serves the home `description` describes, and says so over `pipe` as
/// its descriptor 5. A shell hands the pipe on: nothing safe in Rust does.
fn serves(description: &Path, pipe: &Path) -> Command {
    let mut serves = Command::new("sh");
    serves
        .args(["-c", "exec \"$0\" serve --description \"$1\" 5>\"$2\""])
        .arg(env!("CARGO_BIN_EXE_cyfrd"))
        .args([description, pipe])
        .stdin(Stdio::null());
    serves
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
        Self::with(place, |pipe| serves(description, pipe))
    }

    /// Starts what `starts` says of the path of the status pipe.
    fn with(place: &Place, starts: impl FnOnce(&Path) -> Command) -> Self {
        let (mut started, read) = Self::unheard(place, starts);
        let (says, lines) = mpsc::channel();
        thread::spawn(move || {
            for line in BufReader::new(read).lines() {
                let line = serde_json::from_str(&line.unwrap()).unwrap();
                if says.send(line).is_err() {
                    break;
                }
            }
        });
        started.lines = lines;
        started
    }

    /// The same, whose lines are for whoever has the end of the status pipe
    /// that is a supervisor's.
    fn unheard(place: &Place, starts: impl FnOnce(&Path) -> Command) -> (Self, std::fs::File) {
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
        let started = Self::alone(&mut starts(&pipe));
        // There is nothing to open before the other end is.
        let opens = move || std::fs::File::open(&pipe).unwrap();
        (started, bounded("it opens its status pipe", opens))
    }

    /// Whatever `starts` starts, which says nothing to anybody.
    fn alone(starts: &mut Command) -> Self {
        let process = starts.stderr(Stdio::piped()).spawn().unwrap();
        let lines = mpsc::channel().1;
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

    /// The next line, or none once it says nothing more. That it rests, or is
    /// at work again, is not among them.
    fn line(&self) -> Option<Value> {
        loop {
            let line = self.any_line();
            let rests = |line: &Value| line["t"] == "idle" || line["t"] == "busy";
            if !line.as_ref().is_some_and(rests) {
                return line;
            }
        }
    }

    /// The next, whichever it is.
    fn any_line(&self) -> Option<Value> {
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
fn asks<S>(mut stream: S, host: &str, path: &str) -> String
where
    S: std::io::Read + std::io::Write + Send + 'static,
{
    let request = format!("GET {path} HTTP/1.1\r\nhost: {host}\r\nconnection: close\r\n\r\n");
    bounded("it answers", move || {
        stream.write_all(request.as_bytes()).unwrap();
        let mut answer = String::new();
        stream.read_to_string(&mut answer).unwrap();
        answer.lines().next().unwrap_or_default().to_owned()
    })
}

/// How the program ends that is started with `arguments`, as it is to by
/// itself.
fn runs(arguments: &[&str]) -> (i32, String) {
    let mut runs = Command::new(env!("CARGO_BIN_EXE_cyfrd"));
    Started::alone(runs.args(arguments)).ended()
}

#[test]
fn a_teller_of_a_tests_leaves_no_thread_and_no_listener_behind() {
    let place = Place::new();
    for keeps in [false, true] {
        let at = place.at("run/teller.sock");
        let teller = Teller::new(&at, keeps);
        // Its thread has the other one of each.
        let (openings, listener) = (
            Arc::downgrade(&teller.openings),
            Arc::downgrade(&teller.listener),
        );
        // Somebody comes and says nothing, and it goes on to the next.
        drop(UnixStream::connect(&at).unwrap());
        drop(teller);
        assert!(openings.upgrade().is_none() && listener.upgrade().is_none());
        let refused = UnixStream::connect(&at).unwrap_err();
        assert_eq!(refused.kind(), std::io::ErrorKind::ConnectionRefused);
        std::fs::remove_file(&at).unwrap();
    }
}

#[test]
fn what_it_cannot_be_started_with_is_said_and_not_tried_again() {
    for arguments in [
        &[][..],
        &["serve"],
        &["serve", "--description"],
        &["admin"],
        &["admin", "schema", "--description", "/x"],
        &["admin", "holders"],
        &["admin", "erase", "--description", "/x"],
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
    let teller = teller(&place.at("run/teller.sock"));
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
    let generations: Vec<_> = teller
        .openings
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
    let _teller = teller(&place.at("run/teller.sock"));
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
    let _teller = teller(&place.at("run/teller.sock"));
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    // The shell holds the only end there is to read.
    let script = "mkfifo \"$2\"; (head -n 1 <\"$2\" >/dev/null) & \
        exec \"$0\" serve --description \"$1\" 5>\"$2\"";
    let mut starts = Command::new("sh");
    starts
        .args(["-c", script])
        .arg(env!("CARGO_BIN_EXE_cyfrd"))
        .args([&description, &place.at("status")])
        .stdin(Stdio::null());
    // Once it has read that the home is open it reads no more, and is gone.
    let (code, said) = Started::alone(&mut starts).ended();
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
    let _teller = teller(&place.at("run/teller.sock"));
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    let started = Started::open(&place, &description);
    // As if another machine had taken the home.
    arca::testkit::by_hand(&place.at("home"), "UPDATE leases SET generation = 9");
    assert_eq!(started.line(), None, "it does not say that it closed");
    let (code, said) = started.ended();
    assert_eq!(code, 70);
    assert!(said.contains("another's"), "{said}");
}
