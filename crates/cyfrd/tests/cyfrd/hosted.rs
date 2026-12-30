// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home started as the hosting daemon starts one: told of itself over a
//! pipe, handed the socket its requests come by, heard over another pipe, and
//! with nothing in its environment.

use std::io::PipeReader;
use std::os::fd::OwnedFd;

use prima::testkit::{own_vectors, text};

use super::ends::code;
use super::host::Host;
use super::*;

/// `told`, a description of `host_control.json`, of a home in `place`: what
/// it names is there, and is this test's own. The rest is as it is written.
fn placed(place: &Place, told: &Value) -> Value {
    let mut told = told.clone();
    let here = |name: &str| Value::from(place.at(name).to_str().unwrap());
    told["folder"] = here("home");
    told["teller"] = here("run/teller.sock");
    for (name, listener) in told["listeners"].as_object_mut().unwrap() {
        if listener["bind"].is_string() {
            listener["bind"] = format!("127.0.0.1:{}", port()).into();
        }
        if listener["socket"].is_string() {
            listener["socket"] = here(&format!("run/{name}.sock"));
        }
    }
    if told["locus"].is_object() {
        for role in ["address", "builds", "backends"] {
            if told["locus"][role].is_string() {
                told["locus"][role] = "127.0.0.1:1".into();
            }
        }
        told["locus"]["identities"] = here("locus.json");
    }
    if told["prism"].is_string() {
        told["prism"] = here("prism");
        prism(&place.at("prism"));
    }
    if told["seed"].is_string() {
        let seed = concat!(env!("CARGO_MANIFEST_DIR"), "/../../seed");
        told["seed"] = std::fs::canonicalize(seed).unwrap().to_str().into();
    }
    if told["blobs"]["path"].is_string() {
        told["blobs"]["path"] = here("home/blobs");
    }
    if told["replica"].is_object() {
        told["replica"]["socket"] = here("run/replica.sock");
        arca::testkit::Storage::at(&place.at("run/replica.sock"));
    }
    if told["witness"].is_string() {
        told["witness"] = here("run/witness.sock");
    }
    if told["place"].is_string() {
        told["place"] = here("run/place.sock");
    }
    told
}

/// The witness that `told` names, for as long as a test has it, or none.
fn witness(told: &Value) -> Option<Host> {
    let at = told["witness"].as_str()?;
    Some(Host::new(Path::new(at), HOME))
}

/// The least that is a screen.
fn prism(at: &Path) {
    let manifest = json!({
        "kernel": {
            "document": "index.html",
            "account_directory": "the-directory",
            "script": "_k/e3b0c44298fc1c14.js",
        },
        "app": { "hash": "1dbd8e82f50180c0", "root": "_app/1dbd8e82f50180c0/", "files": ["inventory.json", "main.js"] },
    });
    for folder in ["_k", "_app/1dbd8e82f50180c0"] {
        std::fs::create_dir_all(at.join(folder)).unwrap();
    }
    for (name, text) in [
        ("manifest.json", manifest.to_string()),
        ("index.html", "<!doctype html>the-directory".to_owned()),
        ("_k/e3b0c44298fc1c14.js", String::new()),
        (
            "_app/1dbd8e82f50180c0/inventory.json",
            r#"{"wasm":[],"workers":[]}"#.to_owned(),
        ),
        ("_app/1dbd8e82f50180c0/main.js", String::new()),
    ] {
        std::fs::write(at.join(name), text).unwrap();
    }
}

/// The descriptions the contract accepts, each with all it says of them.
fn accepted() -> &'static [Value] {
    own_vectors("host_control").cases("descriptions")
}

/// The first a hosting daemon writes, of a home in `place`.
fn told(place: &Place) -> Value {
    let hosted = accepted().iter().find(|case| case["hosted"] == true);
    placed(place, &hosted.unwrap()["description"])
}

/// Starts a home that is told `told` and handed `listener`.
fn starts(place: &Place, told: &Value, listener: OwnedFd) -> Started {
    let vectors = own_vectors("host_control");
    let descriptors = vectors.section("descriptors");
    let [description, given, status] =
        ["description", "listener", "status"].map(|name| descriptors[name].as_u64().unwrap());
    // What a shell is handed as its own three it hands on as the home's.
    let script = format!(
        "status=$1; shift; exec \"$0\" \"$@\" \
         {description}<&1 {given}<&0 0</dev/null 1>/dev/null {status}>\"$status\""
    );
    let (read, mut write): (PipeReader, _) = std::io::pipe().unwrap();
    write.write_all(told.to_string().as_bytes()).unwrap();
    // It is whole, and nobody writes to it any more.
    drop(write);
    Started::with(place, |pipe| {
        let mut starts = Command::new("/bin/sh");
        starts
            .args(["-c", &script, env!("CARGO_BIN_EXE_cyfrd")])
            .arg(pipe)
            .args(vectors.texts("command"))
            .env_clear()
            .stdin(Stdio::from(listener))
            .stdout(Stdio::from(read));
        starts
    })
}

#[test]
fn a_hosted_home_answers_whoever_came_before_it_was_open() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let listener = UnixListener::bind(place.at("run/http.sock")).unwrap();
    let told = told(&place);
    let _witness = witness(&told);
    let host = text(&told["listeners"]["home"]["hosts"][0]).to_owned();
    for generation in [1, 2] {
        let early = UnixStream::connect(place.at("run/http.sock")).unwrap();
        early.set_read_timeout(Some(WITHIN)).unwrap();
        let request = format!("GET /nothing HTTP/1.1\r\nhost: {host}\r\nconnection: close\r\n\r\n");
        (&early).write_all(request.as_bytes()).unwrap();
        // The daemon keeps its own, for the home's next opening.
        let handed = listener.try_clone().unwrap();
        let started = starts(&place, &told, handed.into()).ready();
        let mut answer = String::new();
        (&early).read_to_string(&mut answer).unwrap();
        assert!(answer.starts_with("HTTP/1.1 404 "), "{answer}");
        // What the machine shows of it is where it reads, and not what.
        let shown = std::fs::read(format!("/proc/{}/cmdline", started.process.id())).unwrap();
        let shown = String::from_utf8(shown).unwrap();
        let shown: Vec<_> = shown.trim_end_matches('\0').split('\0').skip(1).collect();
        assert_eq!(shown, own_vectors("host_control").texts("command"));

        started.tells(Signal::TERM);
        let exit = json!({ "t": "exit", "generation": generation });
        assert_eq!((started.line(), started.line()), (Some(exit), None));
        let (ended, said) = started.ended();
        assert_eq!((ended, said.as_str()), (code("drained"), ""));
    }
}

/// Every one of them, handed over as a hosting daemon hands one over. One
/// that is not to open is refused before anything is made.
#[test]
fn every_description_that_is_accepted_opens_a_home_or_is_said_not_to() {
    let vectors = own_vectors("host_control");
    let descriptors = vectors.section("descriptors");
    for case in accepted() {
        let (why, place) = (&case["why"], Place::new());
        let _teller = teller(&place.at("run/teller.sock"));
        let mut told = placed(&place, &case["description"]);
        let _witness = witness(&told);
        let home = &case["description"]["listeners"]["home"];
        if case["hosted"] == true {
            assert_eq!(home["fd"], descriptors["listener"], "{why}");
            assert_eq!(told["status_fd"], descriptors["status"], "{why}");
        }
        // Each is heard, so that it is known to open.
        told["status_fd"] = descriptors["status"].clone();
        let at = place.at("run/handed.sock");
        let handed: OwnedFd = if home["fd"].is_u64() {
            UnixListener::bind(&at).unwrap().into()
        } else {
            std::fs::File::open("/dev/null").unwrap().into()
        };
        let started = starts(&place, &told, handed);
        if case["opens"] == true {
            let started = started.ready();
            if home["fd"].is_u64() {
                let host = text(&home["hosts"][0]);
                let asked = asks(UnixStream::connect(&at).unwrap(), host, "/nothing");
                assert_eq!(asked, "HTTP/1.1 404 Not Found", "{why}");
            }
            started.tells(Signal::TERM);
            let (ended, said) = started.ended();
            let said = besides_its_locus(&said);
            assert_eq!((ended, &*said), (code("drained"), ""), "{why}");
        } else {
            assert_eq!(started.line(), None, "{why}");
            let (ended, said) = started.ended();
            assert_eq!(ended, code("description_refused"), "{why}: {said}");
            assert_eq!(std::fs::read_dir(place.at("home")).unwrap().count(), 0);
        }
    }
    let count = |is: &str| accepted().iter().filter(|case| case[is] == true).count();
    assert!(count("hosted") >= 2 && count("opens") < accepted().len());
}

/// How a home ends that is told `told` and handed `listener`, which is to be
/// before it asks anybody or makes anything.
fn refused(place: &Place, told: &Value, listener: OwnedFd) -> String {
    let started = starts(place, told, listener);
    assert_eq!(started.line(), None);
    let (ended, said) = started.ended();
    assert_eq!(ended, code("description_refused"), "{said}");
    assert_eq!(std::fs::read_dir(place.at("home")).unwrap().count(), 0);
    said
}

#[test]
fn a_home_that_is_handed_no_listener_where_it_is_told_of_one_does_not_open() {
    let place = Place::new();
    // Nobody is asked anything.
    let null = std::fs::File::open("/dev/null").unwrap();
    let said = refused(&place, &told(&place), null.into());
    assert!(said.contains("descriptor 4"), "{said}");
}

#[test]
fn a_descriptor_is_one_thing_and_one_end_of_a_pipe() {
    let place = Place::new();
    let handed = || {
        let at = place.at("run/http.sock");
        let _ = std::fs::remove_file(&at);
        OwnedFd::from(UnixListener::bind(at).unwrap())
    };
    let whole = told(&place);
    let mut status = whole.clone();
    status["status_fd"] = 3.into();
    let said = refused(&place, &status, handed());
    assert!(
        said.contains("status_fd is where --description is"),
        "{said}"
    );
    let mut home = whole.clone();
    home["listeners"]["home"]["fd"] = 3.into();
    let said = refused(&place, &home, handed());
    assert!(said.contains("home.fd is where --description is"), "{said}");

    // The end of a pipe that is read, where the one that is written to goes.
    // The home would be the reader it waits for the end of.
    let (read, _write) = std::io::pipe().unwrap();
    let mut other = whole;
    other["status_fd"] = 4.into();
    other["listeners"] = json!({
        "loopback": { "bind": format!("127.0.0.1:{}", port()), "hosts": ["localhost"] },
    });
    let said = refused(&place, &other, read.into());
    assert!(said.contains("descriptor 4 is not the end"), "{said}");
}

/// A pipe ends once nobody can write to it, and is missed once nobody can
/// read it. A home that is handed both ends of one could wait for ever.
#[test]
fn a_pipe_whose_other_end_the_home_has_too_is_refused_at_once() {
    let place = Place::new();
    let teller = UnixListener::bind(place.at("run/teller.sock")).unwrap();
    teller.set_nonblocking(true).unwrap();
    let refuses = |started: Started, one: u32, other: u32| {
        let began = Instant::now();
        let (ended, said) = started.ended();
        assert_eq!(ended, code("description_refused"), "{said}");
        let why = format!("descriptor {one} is of a pipe whose other end is {other}");
        assert!(said.contains(&why), "{said}");
        let within = began.elapsed();
        assert!(within < Duration::from_secs(5), "{within:?}");
        assert!(teller.accept().is_err(), "it asks nobody");
        assert_eq!(std::fs::read_dir(place.at("home")).unwrap().count(), 0);
    };
    // The description's, as its status pipe or as nothing it is told of.
    let vectors = own_vectors("host_control");
    for other in [5, 7] {
        let (read, mut write) = std::io::pipe().unwrap();
        let mut told = told(&place);
        told["listeners"] = json!({
            "loopback": { "bind": format!("127.0.0.1:{}", port()), "hosts": ["localhost"] },
        });
        told.as_object_mut().unwrap().remove("status_fd");
        if other == 5 {
            told["status_fd"] = other.into();
        }
        write.write_all(told.to_string().as_bytes()).unwrap();
        let script =
            format!("exec \"$0\" \"$@\" 3<&1 {other}>&0 4</dev/null 0</dev/null 1>/dev/null");
        let mut starts = Command::new("/bin/sh");
        starts
            .args(["-c", &script, env!("CARGO_BIN_EXE_cyfrd")])
            .args(vectors.texts("command"))
            .stdin(Stdio::from(write))
            .stdout(Stdio::from(read));
        let started = Started::alone(&mut starts);
        // What this process has of the pipe goes with it.
        drop(starts);
        refuses(started, 3, other);
    }
    // And the status pipe's.
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    let (started, _read) = Started::unheard(&place, |pipe| {
        let script = "exec \"$0\" serve --description \"$1\" 5>\"$2\" 6<\"$2\"";
        let mut starts = Command::new("/bin/sh");
        starts
            .args(["-c", script, env!("CARGO_BIN_EXE_cyfrd")])
            .args([&description, pipe])
            .stdin(Stdio::null());
        starts
    });
    refuses(started, 5, 6);
}

/// One in no folder of the machine's, which whoever is on its network could
/// connect to.
#[test]
fn a_listener_that_has_no_path_is_refused() {
    use std::os::linux::net::SocketAddrExt as _;
    let place = Place::new();
    let name = format!("cyfrd-{}", std::process::id());
    let at = std::os::unix::net::SocketAddr::from_abstract_name(name).unwrap();
    let listener = UnixListener::bind_addr(&at).unwrap();
    let said = refused(&place, &told(&place), listener.into());
    let why = "listeners.home.fd is of a socket that has no path from the root";
    assert!(said.contains(why), "{said}");
}

#[test]
fn no_socket_of_the_homes_own_takes_the_place_of_the_one_it_is_handed() {
    use std::os::unix::fs::{MetadataExt as _, symlink};
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let at = place.at("run/http.sock");
    let listener = UnixListener::bind(&at).unwrap();
    let inode = || std::fs::metadata(&at).unwrap().ino();
    let (made, whole) = (inode(), told(&place));
    let _witness = witness(&whole);
    // The same folder by another name.
    symlink(place.at("run"), place.at("also")).unwrap();
    let handed = || OwnedFd::from(listener.try_clone().unwrap());
    for (tunnel, other) in [
        (&at, "listeners.tunnel.socket"),
        (&place.at("also/http.sock"), "listeners.tunnel.socket"),
    ] {
        let mut told = whole.clone();
        told["listeners"]["tunnel"] = tunnelled(tunnel);
        let said = refused(&place, &told, handed());
        let why = format!("listeners.home.fd is where {other} is");
        assert!(said.contains(&why), "{said}");
    }
    let mut told = whole.clone();
    told["teller"] = at.to_str().into();
    let said = refused(&place, &told, handed());
    assert!(
        said.contains("listeners.home.fd is where teller is"),
        "{said}"
    );
    // Nor of the teller's, however it is spelled.
    let mut told = whole.clone();
    told["listeners"]["tunnel"] = tunnelled(&place.at("also/teller.sock"));
    let said = refused(&place, &told, handed());
    assert!(said.contains("tunnel.socket is where teller is"), "{said}");

    assert_eq!(inode(), made);
    // One beside it is no other's place.
    let mut told = whole;
    told["listeners"]["tunnel"] = tunnelled(&place.at("run/cyfrd.sock"));
    let started = starts(&place, &told, handed()).ready();
    started.tells(Signal::TERM);
    assert_eq!(started.ended().0, code("drained"));
    assert_eq!(inode(), made);
}

/// A WebSocket is handed on by whoever answered the request it began as, and
/// is a connection of its peer's until it is closed.
#[test]
fn a_connection_that_became_a_websocket_keeps_its_place() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    for (connections, waits) in [(1, true), (2, false)] {
        let at = port();
        let limits = json!({ "connections": connections, "peer_connections": 1 });
        let more = json!({ "status_fd": 5, "limits": limits });
        let started = Started::open(&place, &place.describes(at, &more));
        let connects = || {
            let stream = TcpStream::connect(("127.0.0.1", at)).unwrap();
            stream.set_read_timeout(Some(WITHIN)).unwrap();
            stream
        };
        let mut socket = connects();
        let upgrade = format!(
            "GET /sync HTTP/1.1\r\nhost: localhost:{at}\r\nconnection: upgrade\r\n\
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

        // Its answer has long been given by now, and it has its place still.
        let soon = Duration::from_millis(300);
        thread::sleep(soon);
        let mut next = connects();
        let request = format!("GET /nothing HTTP/1.1\r\nhost: localhost:{at}\r\n\r\n");
        // One that was closed already may not be written to.
        let _ = next.write_all(request.as_bytes());
        next.set_read_timeout(Some(soon)).unwrap();
        let mut byte = [0];
        let read = next.read(&mut byte);
        if waits {
            let why = read.unwrap_err().kind();
            assert_eq!(why, std::io::ErrorKind::WouldBlock);
        } else {
            assert!(!matches!(read, Ok(1)), "{read:?}");
            assert!(!matches!(&read, Err(why) if why.kind() == std::io::ErrorKind::WouldBlock));
        }
        // And gives it back when it is closed.
        drop(socket);
        let until = Instant::now() + WITHIN;
        if !waits {
            next = connects();
            next.write_all(request.as_bytes()).unwrap();
        }
        next.set_read_timeout(Some(WITHIN)).unwrap();
        while !matches!(next.read(&mut byte), Ok(1)) {
            assert!(!waits && Instant::now() < until);
            next = connects();
            let _ = next.write_all(request.as_bytes());
        }
        assert_eq!(&byte, b"H");
        started.tells(Signal::TERM);
        assert_eq!(started.ended().0, code("drained"));
    }
}

/// A home that takes few connections has them shared out as one that takes
/// many: everyone here comes by the one that hosts it. A client whose sockets
/// say nothing leaves room for the next, and all who have proven nothing for
/// whoever is let in.
#[test]
fn a_home_that_takes_few_connections_leaves_room_for_the_next_client() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let limits = json!({ "connections": 8 });
    let more = json!({ "status_fd": 5, "limits": limits });
    let started = Started::open(&place, &place.describes(port(), &more));
    let asks = |client: &str, path: &str, more: &str| {
        let mut stream = UnixStream::connect(place.at("run/http.sock")).unwrap();
        stream.set_read_timeout(Some(WITHIN)).unwrap();
        let request = format!(
            "GET {path} HTTP/1.1\r\nhost: home.example\r\nx-forwarded-proto: https\r\n\
             x-forwarded-for: {client}\r\n{more}\r\n"
        );
        stream.write_all(request.as_bytes()).unwrap();
        let mut head = [0; 12];
        stream.read_exact(&mut head).unwrap();
        let status = String::from_utf8(head[9..].to_vec()).unwrap();
        (status, stream)
    };
    let opens = |client: &str| {
        let upgrade = "connection: upgrade\r\nupgrade: websocket\r\n\
             sec-websocket-version: 13\r\nsec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n";
        asks(client, "/device/websocket", upgrade)
    };
    let mut held = Vec::new();
    for (client, status) in [
        ("192.0.2.1", "101"),
        ("192.0.2.1", "101"),
        ("192.0.2.1", "429"),
        ("192.0.2.2", "101"),
        ("192.0.2.2", "101"),
        ("192.0.2.3", "429"),
    ] {
        let (said, socket) = opens(client);
        assert_eq!(said, status, "{client}");
        if status == "101" {
            held.push(socket);
        }
    }
    // Whatever needs no place is answered.
    for client in ["192.0.2.1", "192.0.2.3"] {
        let (said, _) = asks(client, "/api/health", "");
        assert_eq!(said, "200", "{client}");
    }
    drop(held);
    started.tells(Signal::TERM);
    assert_eq!(started.ended().0, code("drained"));
}
