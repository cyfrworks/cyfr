// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The process and its socket as one user can test them. What takes two is
//! `tests/custody-proof`.

mod support;

use std::fs::{File, Permissions};
use std::io::{ErrorKind, Read as _, Write as _};
use std::os::unix::fs::{FileTypeExt as _, PermissionsExt as _};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitStatus, Output, Stdio};
use std::time::{Duration, Instant};

use prima::teller::{Control, FRAME_HEAD_BYTES, Frame, Job, VERSION};
use support::{Scratch, home, own_user};
use teller::{Config, testkit};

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
    use prima::teller::{Answer, Binding, Held, Opening};
    use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};

    let scratch = Scratch::new();
    let config = Config {
        dir: scratch.path().to_owned(),
        socket: socket(&scratch),
        home_uid: own_user(),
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
            }),
        };
        let (_, Answer::Hello { intake, .. }) = ask(greeting).await else {
            panic!("it is greeted");
        };
        let sealed = support::seal_as_a_browser(&intake, &binding, b"{\"value\":\"sk-1\"}");
        let seal = Job::Seal {
            generation: support::opening(1),
            binding: binding.clone(),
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
    let serving = testkit::serve_oneself(&config, idle, stop);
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
    };
    let idle = Duration::from_millis(200);
    let serving = testkit::serve_oneself(&config, idle, idle);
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
