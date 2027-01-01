// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home that is open says of itself while nobody asks it anything, and
//! how it closes on whoever does.

use std::time::SystemTime;

use super::ends::code;
use super::*;

/// How long a home has done nothing before it says so, and then some.
const QUIET: Duration = Duration::from_secs(5);

/// Whether it says nothing for `quiet`.
fn is_silent(started: &Started, quiet: Duration) -> bool {
    match started.lines.recv_timeout(quiet) {
        Err(mpsc::RecvTimeoutError::Timeout) => true,
        said => panic!("{said:?}"),
    }
}

fn now() -> u64 {
    let since = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH);
    u64::try_from(since.unwrap().as_millis()).unwrap()
}

/// A WebSocket to the home at `port`, open.
fn socket(port: u16) -> TcpStream {
    let mut socket = TcpStream::connect(("127.0.0.1", port)).unwrap();
    socket.set_read_timeout(Some(WITHIN)).unwrap();
    let upgrade = format!(
        "GET /sync HTTP/1.1\r\nhost: localhost:{port}\r\nconnection: upgrade\r\n\
         upgrade: websocket\r\nsec-websocket-version: 13\r\n\
         sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
    );
    socket.write_all(upgrade.as_bytes()).unwrap();
    let mut head = Vec::new();
    while !head.ends_with(b"\r\n\r\n") {
        let mut byte = [0];
        socket.read_exact(&mut byte).unwrap();
        head.extend(byte);
    }
    assert!(head.starts_with(b"HTTP/1.1 101 "));
    socket
}

#[test]
fn a_home_rests_while_nobody_is_connected_and_is_at_work_while_anybody_is() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let at = port();
    let description = place.describes(at, &json!({ "status_fd": 5 }));
    let started = Started::open(&place, &description);
    let (idle, busy) = (json!({ "t": "idle" }), json!({ "t": "busy" }));
    assert_eq!(started.any_line(), Some(idle.clone()));
    // It is asked for no reason of a run's or a person's.
    let shell = socket(at);
    assert_eq!(started.any_line(), Some(busy.clone()));
    assert!(is_silent(&started, QUIET));
    drop(shell);
    assert_eq!(started.any_line(), Some(idle));
    // Whoever only asks how it is keeps it from no rest for long.
    let localhost = format!("localhost:{at}");
    let here = TcpStream::connect(("127.0.0.1", at)).unwrap();
    assert_eq!(asks(here, &localhost, "/nothing"), "HTTP/1.1 404 Not Found");
    assert_eq!(started.any_line(), Some(busy));
    started.tells(Signal::TERM);
    let exit = json!({ "t": "exit", "generation": 1 });
    assert_eq!(started.line(), Some(exit));
    assert_eq!(started.ended(), (code("drained"), String::new()));
}

/// Whoever supervises a home may read nothing for a while, and the pipe is
/// full then. That the home is at work again is not lost: it would be closed
/// under whoever is there.
#[test]
fn a_supervisor_that_is_behind_hears_that_the_home_is_at_work_all_the_same() {
    use std::os::unix::fs::OpenOptionsExt as _;
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let at = port();
    let description = place.describes(at, &json!({ "status_fd": 5 }));
    let mut to = PathBuf::new();
    let (started, read) = Started::unheard(&place, |pipe| {
        to = pipe.to_owned();
        serves(&description, pipe)
    });
    let (says, lines) = mpsc::channel();
    let (goes_on, waits) = mpsc::channel::<()>();
    thread::spawn(move || {
        for line in BufReader::new(read).lines().map(Result::unwrap) {
            let is_idle = line == r#"{"t":"idle"}"#;
            if !line.is_empty() && says.send(line).is_err() {
                return;
            }
            // It reads nothing from here on, until it is told to.
            if is_idle && waits.recv().is_err() {
                return;
            }
        }
    });
    let hears = || lines.recv_timeout(WITHIN).unwrap();
    assert!(hears().starts_with(r#"{"t":"ready""#));
    assert_eq!(hears(), r#"{"t":"idle"}"#);
    let mut fills = std::fs::File::options();
    let nonblocking = i32::try_from(rustix::fs::OFlags::NONBLOCK.bits()).unwrap();
    let mut fills = fills
        .write(true)
        .custom_flags(nonblocking)
        .open(&to)
        .unwrap();
    for piece in [4096, 1] {
        while fills.write(&vec![b'\n'; piece]).is_ok() {}
    }
    let shell = socket(at);
    thread::sleep(QUIET);
    // Its lease went on meanwhile, and so it is there and answers.
    let roster = super::admin::state(&description);
    assert_eq!(roster, "open");
    goes_on.send(()).unwrap();
    assert_eq!(hears(), r#"{"t":"busy"}"#);
    drop(shell);
    assert_eq!(hears(), r#"{"t":"idle"}"#);
    // A last line it has no room for is waited for, and not for ever.
    while fills.write(b"\n").is_ok() {}
    started.tells(Signal::TERM);
    assert_eq!(started.ended().0, code("drained"));
}

/// The link service's channel to the home that listens for it at `at`, open,
/// with the `address` of the tunnel said over it.
fn link_channel(at: &Path, address: &str) -> UnixStream {
    let mut channel = UnixStream::connect(at).unwrap();
    channel.set_read_timeout(Some(WITHIN)).unwrap();
    let upgrade = format!(
        "GET /link/control HTTP/1.1\r\nhost: cyfr-link.localhost\r\nconnection: upgrade\r\n\
         upgrade: websocket\r\nsec-websocket-version: 13\r\n\
         sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n\
         sec-websocket-protocol: cyfr-link-control/v1\r\nx-cyfr-link-secret: {LINK_SECRET}\r\n\r\n"
    );
    channel.write_all(upgrade.as_bytes()).unwrap();
    let mut head = Vec::new();
    while !head.ends_with(b"\r\n\r\n") {
        let mut byte = [0];
        channel.read_exact(&mut byte).unwrap();
        head.extend(byte);
    }
    let head = String::from_utf8(head).unwrap();
    assert!(head.starts_with("HTTP/1.1 101 "), "{head}");
    // One text frame, under a mask that changes nothing.
    let said = json!({ "type": "link", "port": 4000, "address": address }).to_string();
    let length = u8::try_from(said.len()).unwrap();
    assert!(length < 126);
    channel
        .write_all(&[0x81, 0x80 | length, 0, 0, 0, 0])
        .unwrap();
    channel.write_all(said.as_bytes()).unwrap();
    channel
}

/// The link service holds its channel for as long as the home is reached by
/// it: a home that rested then would be closed under everybody who is.
#[test]
fn a_home_is_at_work_while_the_link_service_is_there_and_tells_its_link() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let at = place.at("run/cyfrd.sock");
    let listeners = json!({ "tunnel": tunnelled(&at) });
    let told = json!({ "status_fd": 5, "listeners": listeners });
    let description = place.describes(port(), &told);
    let started = Started::open(&place, &description);
    let (idle, busy) = (json!({ "t": "idle" }), json!({ "t": "busy" }));
    assert_eq!(started.any_line(), Some(idle.clone()));
    // Not brought yet, which is no fault: whoever waits for it asks again.
    let link = || super::admin::link_text(&description);
    assert_eq!(link(), "");
    let brought = format!(
        "cyfr://link/1/4000/tcpGFwW/{}",
        sanctum::testing::home_key()
    );
    // One that would be two lines, whoever tells it, is no link: the channel
    // is closed on whoever brings it.
    let mut refused = link_channel(&at, "tc1\nCYFR_ROSTER={}");
    assert_eq!(started.any_line(), Some(busy.clone()));
    let mut last = Vec::new();
    let _ = refused.read_to_end(&mut last);
    assert_eq!(
        last[..4],
        [0x88, 2, 0x03, 0xf0],
        "closed with 1008: {last:?}"
    );
    assert_eq!(link(), "");
    drop(refused);
    assert_eq!(started.any_line(), Some(idle.clone()));
    let channel = link_channel(&at, "tcpGFwW");
    assert_eq!(started.any_line(), Some(busy));
    let until = Instant::now() + WITHIN;
    while link() != brought {
        assert!(Instant::now() < until, "it does not tell its link");
    }
    assert!(is_silent(&started, QUIET));
    drop(channel);
    assert_eq!(started.any_line(), Some(idle));
    assert_eq!(link(), "");
    started.tells(Signal::TERM);
    // Nothing it wrote down has the link.
    assert_eq!(started.ended(), (code("drained"), String::new()));
}

/// An offer of files that ends in an hour, which its two people are told of.
#[test]
fn a_home_says_when_it_next_has_something_to_do() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    let first = Started::open(&place, &description);
    first.tells(Signal::TERM);
    assert_eq!(first.ended().0, 0);
    let due = now() + 60 * 60 * 1_000;
    let offer = format!(
        "INSERT INTO opus_file_sweeps (kind, offer_id, scope_id, person_id, recipient, thread_rev, \
         due_at) VALUES ('offer', 'an-offer', 'sth', 'per', 'per', 1, {due})"
    );
    arca::testkit::by_hand(&place.at("home"), &offer);
    let started = Started::open(&place, &description);
    let idle = json!({ "t": "idle", "next_wake": due });
    assert_eq!(started.any_line(), Some(idle));
    started.tells(Signal::TERM);
    let exit = json!({ "t": "exit", "next_wake": due, "generation": 2 });
    assert_eq!(started.any_line(), Some(exit));
    assert_eq!(started.ended().0, 0);
}

/// A consumer that is owed a record it cannot read tries again and again. The
/// home does not rest meanwhile, and is to be opened again at once.
#[test]
fn a_home_with_a_consumer_behind_does_not_rest() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    let first = Started::open(&place, &description);
    first.tells(Signal::TERM);
    assert_eq!(first.ended().0, 0);
    let record = "INSERT INTO outbox (kind, source_id, source_revision, payload, at) \
                  VALUES ('sanctum.seat.changed', 'nobody', 1, '{}', 0)";
    arca::testkit::by_hand(&place.at("home"), record);
    let started = Started::open(&place, &description);
    assert!(is_silent(&started, QUIET));
    let asked = now();
    started.tells(Signal::TERM);
    let exit = started.any_line().unwrap();
    let wakes = exit["next_wake"].as_u64().unwrap();
    assert!((asked..=now()).contains(&wakes), "{exit}");
    assert_eq!(started.ended().0, 0);
}

/// One that never says all of its request, and so is never answered. The home
/// waits for it for a while, and told once more it does not.
#[test]
fn a_home_that_is_told_twice_to_stop_waits_for_no_answer() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let at = port();
    let description = place.describes(at, &json!({ "status_fd": 5 }));
    let started = Started::open(&place, &description);
    // Those who wait for nothing are no reason to wait.
    let (quiet, shell) = (TcpStream::connect(("127.0.0.1", at)).unwrap(), socket(at));
    let mut slow = TcpStream::connect(("127.0.0.1", at)).unwrap();
    let begun = format!(
        "POST /auth/sign-in HTTP/1.1\r\nhost: localhost:{at}\r\norigin: http://localhost:{at}\r\n\
         content-type: application/json\r\ncontent-length: 9\r\n\r\n{{"
    );
    slow.write_all(begun.as_bytes()).unwrap();
    thread::sleep(Duration::from_millis(200));
    started.tells(Signal::TERM);
    thread::sleep(Duration::from_secs(2));
    let mut byte = [0];
    slow.set_read_timeout(Some(Duration::from_millis(10)))
        .unwrap();
    let waits = slow.read(&mut byte).unwrap_err().kind();
    assert_eq!(waits, std::io::ErrorKind::WouldBlock, "it is waited for");
    let began = Instant::now();
    started.tells(Signal::TERM);
    let exit = json!({ "t": "exit", "generation": 1 });
    assert_eq!(started.line(), Some(exit));
    let within = began.elapsed();
    assert!(within < Duration::from_secs(3), "{within:?}");
    let (ended, said) = started.ended();
    assert_eq!(ended, code("drained"));
    assert_eq!(
        said,
        "cyfrd: nobody knows what came of connections.loopback\n"
    );
    drop((quiet, shell));
}

#[test]
fn a_home_that_nobody_waits_in_closes_at_once_though_they_are_connected() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let at = port();
    let description = place.describes(at, &json!({ "status_fd": 5 }));
    let started = Started::open(&place, &description);
    let there = (TcpStream::connect(("127.0.0.1", at)).unwrap(), socket(at));
    let began = Instant::now();
    started.tells(Signal::TERM);
    assert_eq!(started.ended(), (code("drained"), String::new()));
    let within = began.elapsed();
    assert!(within < Duration::from_secs(3), "{within:?}");
    drop(there);
}

/// However few files it is begun with, it opens as many as the system lets
/// it, and one that may have no more goes on with what it has.
#[test]
fn a_home_opens_as_many_files_as_it_may() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    for (limits, hard) in [("ulimit -Sn 128", None), ("ulimit -n 256", Some("256"))] {
        let description = place.describes(port(), &json!({ "status_fd": 5 }));
        let started = Started::with(&place, |pipe| {
            let script = format!("{limits}; exec \"$0\" serve --description \"$1\" 5>\"$2\"");
            let mut serves = Command::new("sh");
            serves
                .args(["-c", &script, env!("CARGO_BIN_EXE_cyfrd")])
                .args([&description, pipe])
                .stdin(Stdio::null());
            serves
        });
        let started = started.ready();
        let limits = format!("/proc/{}/limits", started.process.id());
        let limits = std::fs::read_to_string(limits).unwrap();
        let mut files = limits.lines();
        let files = files.find(|line| line.starts_with("Max open files"));
        let files: Vec<_> = files.unwrap().split_whitespace().skip(3).take(2).collect();
        assert_eq!(files[0], files[1], "{files:?}");
        assert!(hard.is_none_or(|hard| files[0] == hard), "{files:?}");
        started.tells(Signal::TERM);
        assert_eq!(started.ended().0, 0);
    }
}
