// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The process and its socket as one user can test them. What takes two is
//! `tests/custody-proof`.

mod support;
#[path = "process/transfer.rs"]
mod transfer;

use std::cell::Cell;
use std::fs::{File, Permissions};
use std::io::{ErrorKind, Read as _, Write as _};
use std::net::SocketAddr;
use std::os::unix::fs::{FileTypeExt as _, PermissionsExt as _};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitStatus, Output, Stdio};
use std::rc::Rc;
use std::time::{Duration, Instant};

use prima::teller::{
    Answer, Control, End, Exchange, FRAME_HEAD_BYTES, Flow, Frame, Job, MAX_DATA_BYTES, Opening,
    VERSION,
};
use support::{Scratch, home, own_user};
use teller::{Config, testkit};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};

fn socket(scratch: &Scratch) -> PathBuf {
    scratch.path().join("teller.sock")
}

fn teller(scratch: &Scratch, home: u32) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_cyfr-teller"));
    command
        .arg("--dir")
        .arg(scratch.path())
        .arg("--socket")
        .arg(socket(scratch))
        .args(["--home-uid", &home.to_string()])
        .stderr(Stdio::piped());
    command
}

fn refused(output: &Output, saying: &str) {
    let said = String::from_utf8_lossy(&output.stderr);
    assert_eq!(output.status.code(), Some(78), "{said}");
    assert!(said.contains(saying), "{said}");
}

fn connect(socket: &Path) -> UnixStream {
    let began = Instant::now();
    loop {
        match UnixStream::connect(socket) {
            Ok(stream) => return stream,
            Err(_) if began.elapsed() < Duration::from_secs(10) => {
                std::thread::sleep(Duration::from_millis(5));
            }
            Err(why) => panic!("it does not listen: {why}"),
        }
    }
}

struct TellerChild(Option<Child>);

impl TellerChild {
    fn spawn(command: &mut Command) -> Self {
        Self(Some(command.spawn().unwrap()))
    }

    fn child(&mut self) -> &mut Child {
        self.0.as_mut().unwrap()
    }

    fn wait_for_exit(mut self, within: Duration) -> ExitStatus {
        let deadline = Instant::now() + within;
        loop {
            if let Some(status) = self.child().try_wait().unwrap() {
                return status;
            }
            assert!(
                Instant::now() < deadline,
                "teller did not exit within {within:?}"
            );
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    fn crash(mut self) {
        self.child().kill().unwrap();
        self.child().wait().unwrap();
    }

    fn stop(mut self) -> Output {
        let ended = Command::new("kill")
            .arg(self.child().id().to_string())
            .status();
        assert!(ended.unwrap().success());
        self.child().wait().unwrap();
        self.0.take().unwrap().wait_with_output().unwrap()
    }
}

impl Drop for TellerChild {
    fn drop(&mut self) {
        if let Some(child) = &mut self.0 {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

#[test]
fn it_does_not_start_as_the_homes_user() {
    let scratch = Scratch::new();
    refused(
        &teller(&scratch, own_user()).output().unwrap(),
        "a user of its own",
    );
    assert!(!socket(&scratch).exists());
}

#[test]
fn it_does_not_start_on_a_folder_that_is_not_0700() {
    let scratch = Scratch::new();
    for mode in [0o500, 0o750, 0o705] {
        std::fs::set_permissions(scratch.path(), Permissions::from_mode(mode)).unwrap();
        refused(&teller(&scratch, own_user() + 1).output().unwrap(), "0700");
    }
}

#[test]
fn it_does_not_start_on_a_command_line_or_a_policy_it_cannot_read() {
    let scratch = Scratch::new();
    let bare = Command::new(env!("CARGO_BIN_EXE_cyfr-teller")).output();
    refused(&bare.unwrap(), "--home-uid");
    // How long it waits is its own to say, and nobody's on a command line.
    let told = teller(&scratch, own_user() + 1)
        .args(["--idle-secs", "2"])
        .output();
    refused(&told.unwrap(), "--idle-secs");
    std::fs::write(scratch.path().join("policy.json"), "[]").unwrap();
    refused(
        &teller(&scratch, own_user() + 1).output().unwrap(),
        "policy.json",
    );
}

#[test]
fn it_checks_itself_and_leaves_nothing() {
    let tested = |args: &[&str]| {
        let mut command = Command::new(env!("CARGO_BIN_EXE_cyfr-teller"));
        command.args(args).output().unwrap()
    };
    let output = tested(&["--self-test"]);
    assert_eq!(output.status.code(), Some(0));
    assert!(output.stdout.is_empty() && output.stderr.is_empty());
    // It is all it is asked, or an argument like any other.
    refused(&tested(&["--self-test", "--dir", "/tmp"]), "--self-test");
}

#[test]
fn a_stranger_is_hung_up_on_and_no_key_is_made_for_it() {
    let scratch = Scratch::new();
    let running = TellerChild::spawn(&mut teller(&scratch, own_user() + 1));
    let socket = socket(&scratch);
    let mut heard = Vec::new();
    let _ = connect(&socket).read_to_end(&mut heard);
    assert!(heard.is_empty());
    let mode = std::fs::metadata(&socket).unwrap().permissions().mode();
    assert_eq!(mode & 0o777, 0o660);
    assert!(!scratch.path().join("keyring.json").exists());

    let output = running.stop();
    assert_eq!(output.status.code(), Some(0));
    let said = String::from_utf8_lossy(&output.stderr);
    assert!(said.contains("not_the_home"), "{said}");
    assert!(!socket.exists());
}

/// However few files it is begun with, it opens as many as the system lets
/// it: a job that sends something has two.
#[test]
fn it_opens_as_many_files_as_it_may() {
    let scratch = Scratch::new();
    let own = teller(&scratch, own_user() + 1);
    let mut begun = Command::new("sh");
    begun.args(["-c", r#"ulimit -Sn 64; exec "$0" "$@""#]);
    begun.arg(own.get_program()).args(own.get_args());
    let mut running = TellerChild::spawn(begun.stderr(Stdio::piped()));
    drop(connect(&socket(&scratch)));
    let limits = format!("/proc/{}/limits", running.child().id());
    let limits = std::fs::read_to_string(limits).unwrap();
    let files = limits
        .lines()
        .find(|line| line.starts_with("Max open files"));
    let files: Vec<_> = files.unwrap().split_whitespace().skip(3).collect();
    assert_eq!(files[0], files[1], "{files:?}");
    assert!(files[0].parse::<u64>().is_ok_and(|files| files > 64));
    running.stop();
}

#[test]
fn a_socket_left_behind_is_replaced_and_nothing_else_is() {
    let scratch = Scratch::new();
    let socket = socket(&scratch);
    let home_uid = own_user() + 1;
    let running = TellerChild::spawn(&mut teller(&scratch, home_uid));
    connect(&socket);

    let log = scratch.path().join("duplicate.stderr");
    let duplicate =
        TellerChild::spawn(teller(&scratch, home_uid).stderr(File::create(&log).unwrap()));
    let status = duplicate.wait_for_exit(Duration::from_secs(10));
    let said = std::fs::read_to_string(log).unwrap();
    assert_eq!(status.code(), Some(1), "{said}");
    assert!(said.contains("another teller holds --dir"), "{said}");
    UnixStream::connect(&socket).unwrap();

    // The listener belongs to the child, so sibling tests cannot inherit it when they spawn.
    running.crash();
    assert!(
        std::fs::symlink_metadata(&socket)
            .unwrap()
            .file_type()
            .is_socket()
    );
    assert_eq!(
        UnixStream::connect(&socket).unwrap_err().kind(),
        ErrorKind::ConnectionRefused,
        "nobody listens"
    );

    let running = TellerChild::spawn(&mut teller(&scratch, home_uid));
    connect(&socket);
    assert_eq!(running.stop().status.code(), Some(0));

    std::fs::write(&socket, "a file").unwrap();
    let output = teller(&scratch, home_uid).output().unwrap();
    refused(&output, "no socket");
    assert_eq!(std::fs::read(&socket).unwrap(), b"a file");
}

/// A probe's answer.
fn probe(socket: &Path) -> Vec<u8> {
    let mut stream = connect(socket);
    let job = Job::Hello {
        v: VERSION.to_owned(),
        home: home(),
        opening: None,
    };
    stream
        .write_all(&Frame::from(job).write().unwrap())
        .unwrap();
    let mut answer = Vec::new();
    stream.read_to_end(&mut answer).unwrap();
    answer
}

/// Held by each test that serves in this process: a signal is to all of it.
static SIGNALS: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

/// What is still open when it is told to stop is cut after a while, and no
/// other job is taken meanwhile.
#[tokio::test]
async fn it_stops_with_a_session_open() {
    let _alone = SIGNALS.lock().await;
    use prima::teller::{Binding, Held};

    let scratch = Scratch::new();
    let config = Config {
        dir: scratch.path().to_owned(),
        socket: socket(&scratch),
        home_uid: own_user(),
        locus_identities: None,
    };
    // Every task is the runtime's own thread's, so each waits for the others.
    let ask = async |job: Job| {
        let mut stream = loop {
            match tokio::net::UnixStream::connect(&config.socket).await {
                Ok(stream) => break stream,
                Err(_) => tokio::time::sleep(Duration::from_millis(1)).await,
            }
        };
        let frame = Frame::from(job).write().unwrap();
        stream.write_all(&frame).await.unwrap();
        let mut head = [0; FRAME_HEAD_BYTES];
        stream.read_exact(&mut head).await.unwrap();
        let (_, length) = prima::teller::FrameKind::read(head).unwrap();
        let mut payload = vec![0; length];
        stream.read_exact(&mut payload).await.unwrap();
        match Control::decode(&payload).unwrap() {
            Control::Answer(answer) => (stream, answer),
            other => panic!("{other:?}"),
        }
    };
    let binding: Binding = support::binding_of(
        prima::teller::CredentialKind::ApiKey,
        "api.example.com",
        true,
    );
    let session = async {
        let greeting = Job::Hello {
            v: VERSION.to_owned(),
            home: home(),
            opening: Some(Opening {
                activation: prima::Activation::mint(1, [0; 10]),
                generation: support::opening(1),
                authority_rev: 0,
            }),
        };
        let (_, Answer::Hello { intake, .. }) = ask(greeting).await else {
            panic!("it is greeted");
        };
        let sealed = support::seal_as_a_browser(&intake, &binding, b"{\"value\":\"sk-1\"}");
        let seal = Job::Seal {
            generation: support::opening(1),
            binding: Box::new(binding.clone()),
            sealed,
        };
        let (_, Answer::Sealed { envelope }) = ask(seal).await else {
            panic!("it is kept");
        };
        let mask = Job::Mask {
            generation: support::opening(1),
            disclosed: vec![Held {
                binding: Box::new(binding.clone()),
                envelope,
            }],
        };
        let (mut open, answer) = ask(mask).await;
        assert_eq!(answer, Answer::Masking);
        // An open session keeps it awake past its idle time.
        tokio::time::sleep(Duration::from_millis(300)).await;
        let told = Instant::now();
        rustix::process::kill_process(rustix::process::getpid(), rustix::process::Signal::TERM)
            .unwrap();
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert!(
            UnixStream::connect(&config.socket).is_err(),
            "it takes no job"
        );
        assert_eq!(open.read(&mut [0; 1]).await.unwrap(), 0, "it is cut");
        told.elapsed()
    };
    let (idle, stop) = (Duration::from_millis(100), Duration::from_millis(500));
    let serving = testkit::serve_oneself(&config, None, idle, stop);
    let (served, took) = tokio::join!(serving, session);
    served.unwrap();
    assert!(took >= stop, "after {took:?}");
}

#[tokio::test]
async fn it_waits_cold_and_ends_once_it_was_warm_and_idle() {
    let _alone = SIGNALS.lock().await;
    let scratch = Scratch::new();
    let keyring = scratch.path().join("keyring.json");
    let config = Config {
        dir: scratch.path().to_owned(),
        socket: socket(&scratch),
        home_uid: own_user(),
        locus_identities: None,
    };
    let idle = Duration::from_millis(200);
    let serving = testkit::serve_oneself(&config, None, idle, idle);
    tokio::pin!(serving);
    let cold = tokio::time::timeout(3 * idle, &mut serving).await;
    assert!(cold.is_err(), "cold, it waits");
    assert!(!keyring.exists());

    let asked = config.socket.clone();
    let asked = tokio::task::spawn_blocking(move || probe(&asked));
    let (answer, served) = tokio::join!(asked, &mut serving);
    served.unwrap();
    assert!(matches!(
        Control::decode(&answer.unwrap()[FRAME_HEAD_BYTES..]),
        Ok(Control::Answer(_))
    ));
    assert!(keyring.exists());
    assert!(!config.socket.exists());
}

/// How long a request is that `trickling` leaves in the kernel.
const LEFT: usize = 48 * 1024;

/// An upstream that answers as soon as it is asked and then takes next to
/// nothing, a little each two seconds; and how many connections it has.
async fn trickling() -> (SocketAddr, Rc<Cell<usize>>) {
    let socket = tokio::net::TcpSocket::new_v4().unwrap();
    socket.set_recv_buffer_size(2 * 1024).unwrap();
    socket.bind(SocketAddr::from(([127, 0, 0, 1], 0))).unwrap();
    let listener = socket.listen(1024).unwrap();
    let address = listener.local_addr().unwrap();
    let open = Rc::new(Cell::new(0));
    let counts = open.clone();
    tokio::task::spawn_local(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let open = counts.clone();
            open.set(open.get() + 1);
            tokio::task::spawn_local(async move {
                let mut bytes = [0; 2 * 1024];
                let _ = stream.read(&mut bytes).await;
                // The kernel most likely has all of it by then. One that is
                // answered before is reset, and is none of those counted.
                tokio::time::sleep(Duration::from_millis(50)).await;
                let answer = b"HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok";
                let _ = stream.write_all(answer).await;
                loop {
                    tokio::time::sleep(Duration::from_secs(2)).await;
                    if !matches!(stream.read(&mut bytes).await, Ok(1..)) {
                        break;
                    }
                }
                open.set(open.get() - 1);
            });
        }
    });
    (address, open)
}

/// The next frame, or none once the connection is over.
async fn hears(stream: &mut tokio::net::UnixStream) -> Option<Frame> {
    let mut head = [0; FRAME_HEAD_BYTES];
    stream.read_exact(&mut head).await.ok()?;
    let (kind, length) = prima::teller::FrameKind::read(head).unwrap();
    let mut payload = vec![0; length];
    stream.read_exact(&mut payload).await.ok()?;
    Some(Frame::read(kind, payload).unwrap())
}

/// What `job`, which is one frame and an answer, is answered.
async fn answered(socket: &Path, job: Job) -> Answer {
    let mut stream = tokio::net::UnixStream::connect(socket).await.unwrap();
    let frame = Frame::from(job).write().unwrap();
    stream.write_all(&frame).await.unwrap();
    match hears(&mut stream).await {
        Some(Frame::Control(control)) => match *control {
            Control::Answer(answer) => answer,
            other => panic!("{other:?}"),
        },
        other => panic!("{other:?}"),
    }
}

/// Sends `LEFT` bytes as `job`, as there is credit for them, until it is
/// answered whole.
async fn sends(socket: &Path, job: Job) {
    let mut stream = tokio::net::UnixStream::connect(socket).await.unwrap();
    let mut exchange = Exchange::new();
    let body = vec![b'x'; LEFT];
    let pieces = body.chunks(MAX_DATA_BYTES);
    let pieces = pieces.map(|piece| Frame::Data(piece.to_vec()));
    let frames = [Frame::from(job)].into_iter().chain(pieces);
    let mut frames = frames.chain([Frame::from(Flow::End)]).peekable();
    loop {
        while let Some(frame) = frames.next_if(|frame| match frame {
            Frame::Data(bytes) => exchange.room(End::Home) >= bytes.len(),
            Frame::Control(_) => true,
        }) {
            exchange.pass(End::Home, &frame).unwrap();
            stream.write_all(&frame.write().unwrap()).await.unwrap();
        }
        let frame = hears(&mut stream).await.expect("it is answered");
        exchange.pass(End::Teller, &frame).unwrap();
        if let Frame::Control(control) = frame {
            match *control {
                Control::Flow(Flow::End) => return,
                Control::Answer(Answer::Refused { why, .. }) => panic!("{why:?}"),
                _ => {}
            }
        }
    }
}

fn greeting(opening: Option<u64>) -> Job {
    Job::Hello {
        v: VERSION.to_owned(),
        home: home(),
        opening: opening.map(|generation| Opening {
            activation: prima::Activation::mint(1, [0; 10]),
            generation: support::opening(generation),
            authority_rev: 0,
        }),
    }
}

/// A job that sends `LEFT` bytes over plain HTTP, whose key `socket`'s teller
/// keeps.
async fn sending(socket: &Path) -> Job {
    let mut key = support::binding();
    key.destination.scheme = prima::dest::Scheme::Http;
    key.destination.port = 80;
    let Answer::Hello { intake, .. } = answered(socket, greeting(Some(1))).await else {
        panic!("it is greeted");
    };
    let seal = Job::Seal {
        generation: support::opening(1),
        binding: Box::new(key.clone()),
        sealed: support::seal_as_a_browser(&intake, &key, b"{\"value\":\"sk-1\"}"),
    };
    let Answer::Sealed { envelope } = answered(socket, seal).await else {
        panic!("it is kept");
    };
    let mut job = support::send_job("http://api.openai.com/v1/chat/completions", &[]);
    if let Job::Send {
        binding,
        envelope: kept,
        address,
        limits,
        ..
    } = &mut job
    {
        (**binding, *kept) = (key, envelope);
        address.set_port(80);
        limits.request_bytes = LEFT as u64;
    }
    job
}

/// Runs `test` beside a teller that dials `upstream`, until the test is over
/// or the teller has been idle for `idle`, whichever is asked for.
fn beside<F: Future<Output = ()>>(
    idle: Duration,
    test: impl FnOnce(PathBuf, Rc<Cell<usize>>, tokio::task::JoinHandle<()>) -> F,
) {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build();
    let local = tokio::task::LocalSet::new();
    local.block_on(&runtime.unwrap(), async {
        let _alone = SIGNALS.lock().await;
        let scratch = Scratch::new();
        let config = Config {
            dir: scratch.path().to_owned(),
            socket: socket(&scratch),
            home_uid: own_user(),
            locus_identities: None,
        };
        let (upstream, open) = trickling().await;
        let at = config.socket.clone();
        let serving = tokio::task::spawn_local(async move {
            let served = testkit::serve_oneself(&config, Some(upstream), idle, idle);
            served.await.unwrap();
        });
        while !at.exists() {
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
        let test = test(at, open, serving);
        let ends = tokio::time::timeout(Duration::from_secs(30), test);
        ends.await.expect("the test ends");
    });
}

/// One person's requests, as many at once as `opus::places` gives them, to an
/// upstream that keeps every connection for as long as it may: they take no
/// place from the next, nor from anybody else.
#[test]
fn connections_that_are_let_finish_take_no_place_of_a_job() {
    const JOBS: usize = 512;
    const AT_ONCE: usize = 64;
    beside(
        Duration::from_secs(60),
        |socket, open, _serving| async move {
            let job = sending(&socket).await;
            let socket = &*socket;
            for _ in 0..JOBS / AT_ONCE + 1 {
                let asked = [(); AT_ONCE].map(|()| {
                    let (socket, job) = (socket.to_owned(), job.clone());
                    tokio::task::spawn_local(async move { sends(&socket, job).await })
                });
                for sent in asked {
                    sent.await.unwrap();
                }
            }
            // The control: some of them are there yet.
            assert!(open.get() >= AT_ONCE, "{} are open", open.get());
            let small = answered(socket, greeting(None));
            let small = tokio::time::timeout(Duration::from_secs(5), small).await;
            assert!(matches!(small, Ok(Answer::Hello { .. })));
        },
    );
}

/// Nor do they keep its keys in memory once nobody asks for anything.
#[test]
fn a_connection_that_is_let_finish_keeps_no_teller_awake() {
    beside(
        Duration::from_millis(300),
        |socket, open, serving| async move {
            sends(&socket, sending(&socket).await).await;
            assert_eq!(open.get(), 1);
            let ended = tokio::time::timeout(Duration::from_secs(3), serving).await;
            ended.expect("it is idle").unwrap();
            assert_eq!(open.get(), 1, "the upstream has it yet");
        },
    );
}
