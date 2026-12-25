// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Every way into a home: what a connection is sealed with, who is let in by
//! which listener, and how many at once.

use std::net::SocketAddr;
use std::os::fd::AsRawFd as _;
use std::os::unix::fs::DirBuilderExt as _;
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};

use serde_json::{Value, json};
use tokio::io::{AsyncRead, AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::{TcpSocket, TcpStream, UnixStream};
use tokio::runtime::Handle;
use tokio::sync::mpsc;
use tokio::time::{Instant, timeout};

use super::*;
use crate::description::tests::{described, least};
use crate::scope::Policy;

const WITHIN: Duration = Duration::from_secs(10);
/// How long nothing happens before nothing is taken to.
const NOTHING: Duration = Duration::from_millis(100);

/// A folder of a test's own, gone when this is.
struct Place(PathBuf);

impl Place {
    fn new() -> Self {
        static MADE: AtomicUsize = AtomicUsize::new(0);
        let nth = MADE.fetch_add(1, Ordering::Relaxed);
        let name = format!("cyfrd-listen-{}-{nth}", std::process::id());
        let place = std::env::temp_dir().join(name);
        let made = std::fs::DirBuilder::new().mode(0o700).create(&place);
        made.unwrap();
        Self(place)
    }

    fn at(&self, name: &str) -> PathBuf {
        self.0.join(name)
    }
}

impl Drop for Place {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// Who came: by which listener, and who the kernel says it is. None for a
/// runner.
type Came = Option<(Ingress, Peer)>;

/// Listeners at work, which answer everyone with one byte and then wait for
/// theirs.
struct Open {
    root: Scope,
    at: Vec<Option<SocketAddr>>,
    came: mpsc::UnboundedReceiver<Came>,
}

impl Open {
    async fn new(more: &Value) -> Self {
        let mut whole = least();
        for (name, value) in more.as_object().unwrap() {
            whole[name] = value.clone();
        }
        let description = described(&whole).unwrap_or_else(|why| panic!("{why}"));
        let listeners = Listeners::bind(&description).await;
        let listeners = listeners.unwrap_or_else(|why| panic!("{why}"));
        let at = listeners.doors.iter().map(|door| match &door.on {
            On::Tcp(listener) => listener.local_addr().ok(),
            On::Unix(_) => None,
        });
        let at = at.collect();
        let root = Scope::root(Handle::current());
        let (comes, came) = mpsc::unbounded_channel();
        let answers: Answers = Arc::new(move |asked| {
            let (who, mut connection) = match asked {
                LetIn::Asker(sealed) => {
                    let who = (sealed.ingress(), *sealed.peer());
                    (Some(who), sealed.into_connection())
                }
                LetIn::Runner(connection) => (None, connection),
            };
            comes.send(who).unwrap();
            Box::pin(async move {
                let _ = connection.write_all(b"!").await;
                let _ = connection.read_u8().await;
            })
        });
        let connections = root.child("domains", Policy::Never);
        let accepts = root.child("listeners", Policy::Never);
        listeners.serve(&accepts, &connections, &answers);
        Self { root, at, came }
    }

    fn port(&self, nth: usize) -> SocketAddr {
        self.at[nth].unwrap()
    }

    async fn came(&mut self) -> Came {
        timeout(WITHIN, self.came.recv()).await.unwrap().unwrap()
    }
}

/// Whether `stream` was let in, or was closed and not.
async fn is_in(stream: &mut (impl AsyncRead + Unpin)) -> bool {
    match timeout(WITHIN, stream.read_u8()).await.unwrap() {
        Ok(byte) => byte == b'!',
        Err(_) => false,
    }
}

/// A connection to `to` from the address `from` of this machine.
async fn from(from: &str, to: SocketAddr) -> TcpStream {
    let socket = TcpSocket::new_v4().unwrap();
    socket.bind(format!("{from}:0").parse().unwrap()).unwrap();
    socket.connect(to).await.unwrap()
}

#[tokio::test]
async fn each_connection_is_sealed_with_the_listener_that_took_it() {
    let place = Place::new();
    let given = StdListener::bind(place.at("http.sock")).unwrap();
    let mut open = Open::new(&json!({
        "listeners": {
            "loopback": { "bind": "127.0.0.1:0", "hosts": ["localhost"] },
            "proxy": { "bind": "127.0.0.1:0", "hosts": ["home.example"] },
            "tunnel": { "socket": place.at("cyfrd.sock"), "hosts": ["home.link.example"] },
            "home": { "fd": given.as_raw_fd(), "hosts": ["home-01.example"] },
        },
        "trusted_proxies": ["127.0.0.2"],
        "locus": {
            "worker": "http://127.0.0.1:1", "service": "wrk_home", "host_api": "http://127.0.0.1:1",
            "host_bind": "127.0.0.1:0", "secret": "07".repeat(32),
        },
    }))
    .await;
    // Whoever started the home holds its own of what it handed over.
    drop(given);
    let own = Peer::Process {
        uid: geteuid().as_raw(),
    };
    for (nth, ingress, at) in [
        (0, Ingress::Loopback, "127.0.0.1"),
        (1, Ingress::Proxy, "127.0.0.2"),
    ] {
        let mut stream = from(at, open.port(nth)).await;
        assert!(is_in(&mut stream).await);
        let peer = Peer::Address(stream.local_addr().unwrap());
        assert_eq!(open.came().await, Some((ingress, peer)));
    }
    for (name, ingress) in [
        ("cyfrd.sock", Ingress::Tunnel),
        ("http.sock", Ingress::HomeSocket),
    ] {
        let mut stream = UnixStream::connect(place.at(name)).await.unwrap();
        assert!(is_in(&mut stream).await);
        assert_eq!(open.came().await, Some((ingress, own)));
    }
    let mut stream = from("127.0.0.1", open.port(4)).await;
    assert!(is_in(&mut stream).await);
    assert_eq!(open.came().await, None);
    // The socket it made is its user's and its group's.
    let made = std::fs::metadata(place.at("cyfrd.sock")).unwrap();
    assert_eq!(made.permissions().mode() & 0o777, 0o660);
}

#[tokio::test]
async fn nobody_but_a_trusted_proxy_comes_by_the_proxys_listener() {
    let mut open = Open::new(&json!({
        "listeners": { "proxy": { "bind": "127.0.0.1:0", "hosts": ["home.example"] } },
        "trusted_proxies": ["127.0.0.2", "127.0.0.3"],
    }))
    .await;
    for (at, trusted) in [
        ("127.0.0.1", false),
        ("127.0.0.2", true),
        ("127.0.0.4", false),
        ("127.0.0.3", true),
    ] {
        let mut stream = from(at, open.port(0)).await;
        assert_eq!(is_in(&mut stream).await, trusted, "{at}");
        if trusted {
            assert!(matches!(open.came().await, Some((Ingress::Proxy, _))));
        }
    }
    assert!(open.came.try_recv().is_err());
}

#[test]
fn who_may_come_by_each_listener_is_the_kernels_to_say() {
    let at = |text: &str| Peer::Address(format!("{text}:9").parse().unwrap());
    let user = |uid| Peer::Process { uid };
    let own = geteuid().as_raw();
    let proxy = Way::Proxy(vec![
        "10.0.0.3".parse().unwrap(),
        "fd00::3".parse().unwrap(),
    ]);
    for (way, peer, may) in [
        (&Way::Home, user(0), true),
        (&Way::Home, user(own), true),
        (&Way::Home, user(own + 1), false),
        (&Way::Home, at("127.0.0.1"), false),
        (&Way::Tunnel, user(own + 1), true),
        (&Way::Loopback, at("127.0.0.1"), true),
        (&proxy, at("10.0.0.3"), true),
        (&proxy, at("[::ffff:10.0.0.3]"), true),
        (&proxy, at("[fd00::3]"), true),
        (&proxy, at("10.0.0.4"), false),
        (&proxy, user(0), false),
    ] {
        assert_eq!(way.lets_in(&peer), may, "{}: {peer:?}", way.name());
    }
}

#[tokio::test]
async fn a_peer_has_so_many_connections_and_the_rest_are_others() {
    let mut open =
        Open::new(&json!({ "limits": { "connections": 4, "peer_connections": 2 } })).await;
    let at = open.port(0);
    let mut first = from("127.0.0.1", at).await;
    let mut second = from("127.0.0.1", at).await;
    assert!(is_in(&mut first).await && is_in(&mut second).await);
    // Its third is closed, from whichever port, and another's is let in.
    assert!(!is_in(&mut from("127.0.0.1", at).await).await);
    let mut other = from("127.0.0.2", at).await;
    assert!(is_in(&mut other).await);
    // One that ends makes room for its own.
    drop(first);
    let until = Instant::now() + WITHIN;
    let mut again = from("127.0.0.1", at).await;
    while !is_in(&mut again).await {
        assert!(Instant::now() < until);
        again = from("127.0.0.1", at).await;
    }
    for _ in 0..4 {
        assert!(open.came().await.is_some());
    }
    assert!(open.came.try_recv().is_err());
}

#[tokio::test]
async fn a_listener_has_room_for_so_many_and_the_rest_wait() {
    let open = Open::new(&json!({ "limits": { "connections": 3, "peer_connections": 2 } })).await;
    let at = open.port(0);
    let mut held = Vec::new();
    for peer in ["127.0.0.1", "127.0.0.2", "127.0.0.3"] {
        let mut stream = from(peer, at).await;
        assert!(is_in(&mut stream).await);
        held.push(stream);
    }
    // It is connected, and nobody has taken it.
    let mut fourth = from("127.0.0.4", at).await;
    assert!(timeout(NOTHING, fourth.read_u8()).await.is_err());
    held.pop();
    assert!(is_in(&mut fourth).await);
    // The home closes: nobody new is taken, and who is there is waited for.
    drop((held, fourth));
    let dropped = open.root.close(Instant::now() + WITHIN).await;
    assert_eq!(dropped, Vec::<String>::new());
    assert!(TcpStream::connect(at).await.is_err());
}

#[tokio::test]
async fn a_descriptor_that_nobody_listens_at_is_no_listener() {
    let refused = |number: i32| {
        let number = u32::try_from(number).unwrap();
        match given(number) {
            Err(Stop::Refused(why)) => why,
            other => panic!("{:?}", other.map(drop)),
        }
    };
    assert!(refused(9_999).ends_with("descriptor 9999 was not handed over"));
    let no_listener = "is no socket that is listened at";
    let file = std::fs::File::open("/proc/self/exe").unwrap();
    assert!(refused(file.as_raw_fd()).ends_with(no_listener));
    // One of a connection, and one that is no Unix socket.
    let (one, _other) = std::os::unix::net::UnixStream::pair().unwrap();
    assert!(refused(one.as_raw_fd()).ends_with(no_listener));
    let tcp = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    assert!(refused(tcp.as_raw_fd()).ends_with(no_listener));
}

#[tokio::test]
async fn a_place_that_is_taken_is_tried_again_and_one_that_is_no_socket_is_not() {
    let place = Place::new();
    let binds = async |listeners: Value| {
        let mut whole = least();
        whole["listeners"] = listeners;
        let description = described(&whole).ok().unwrap();
        Listeners::bind(&description).await.map(drop)
    };
    let taken = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let at = taken.local_addr().unwrap().to_string();
    let bound = binds(json!({ "loopback": { "bind": at, "hosts": ["localhost"] } })).await;
    assert!(matches!(bound, Err(Stop::Unavailable(_))), "{bound:?}");
    let tunnel = json!({ "tunnel": { "socket": place.at("a.sock"), "hosts": ["localhost"] } });
    std::fs::write(place.at("a.sock"), "somebody's").unwrap();
    let bound = binds(tunnel.clone()).await;
    assert!(matches!(bound, Err(Stop::Refused(_))), "{bound:?}");
    assert_eq!(std::fs::read(place.at("a.sock")).unwrap(), b"somebody's");
    // A socket is what an earlier opening left.
    std::fs::remove_file(place.at("a.sock")).unwrap();
    drop(StdListener::bind(place.at("a.sock")).unwrap());
    assert_eq!(binds(tunnel).await, Ok(()));
}
