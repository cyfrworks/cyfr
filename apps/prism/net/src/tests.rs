// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

#![expect(
    clippy::disallowed_methods,
    reason = "a test's stand-ins are nobody's to supervise"
)]

use std::collections::VecDeque;
use std::net::SocketAddr;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicU64, Ordering};

use hyper::header::{HeaderMap, SET_COOKIE};
use prism_host::Raw;
use prism_host::assets::DESK_CACHE_BYTES;
use prism_host::by_link::{ByLink, Unled};
use prism_host::catalog::Catalog;
use prism_host::channel::{Known, STEP_MS};
use prism_host::kept::{Kept, There};
use prism_host::keys::PublicKey;
use prism_host::links::GrantState;
use prism_host::lock::DeviceState;
use prism_host::outside::{Clock as _, SystemClock, SystemDraw};
use prism_host::prima::device::came::LEAST;
use prism_host::prima::device::whose::Question;
use prism_host::prima::link::PlainLink;
use prism_host::prima::op::IdempotencyKey;
use prism_host::prima::websocket::accept_of;
use prism_host::prima::{CardId, EntryId, GateRejection, Secret};
use prism_host::routes::{Places, Route};
use prism_host::signin::Called;
use prism_host::sync::SILENCE_MS;
use prism_host::system::page::Note;
use prism_host::testkit::{
    CATALOG_DIGEST, FakeHolder, FakeHome, FakeLockWatch, FakeLog, directory, following, note_of,
    peer, signed_in,
};
use prism_host::transport::{Net, Telling};
use rustls::client::WebPkiServerVerifier;
use rustls::crypto::CryptoProvider;
use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use rustls::{NamedGroup, RootCertStore, ServerConfig};
use semver::Version;
use serde_json::{Value as Json, json};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _, BufReader, duplex};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{Notify, watch};
use tokio::time::{Instant, sleep, timeout};
use tokio_rustls::TlsAcceptor;

use super::*;
use crate::dial::{Stream, first, in_turn, is_gone_to};
use crate::link::{Running, leads};

const WITHIN: Duration = Duration::from_secs(20);

// ----- A home, at a port of this computer's.

/// One request, as it came.
#[derive(Debug, Clone, Default)]
struct Asked {
    /// The method and the path.
    line: String,
    headers: BTreeMap<String, String>,
    body: String,
    /// Which connection it came by.
    connection: u64,
}

impl Asked {
    fn header(&self, name: &str) -> Option<&str> {
        self.headers.get(name).map(String::as_str)
    }
}

/// What is answered at the door in the place of the home's own answer: these
/// very bytes, or that the connection is closed once the request was read.
#[derive(Clone)]
enum Says {
    Bytes(String),
    Nothing,
    /// The home's own answer, once this says so.
    Once(Arc<Notify>),
    /// The answer, and then the connection's end.
    Last(String),
}

struct House {
    home: Home,
    /// Its link, where it is reached by that alone.
    link: Option<PlainLink>,
    device: Mutex<FakeHome>,
    /// What each connection began with.
    began: Mutex<Vec<String>>,
    /// What is answered whose it is in the place of its own answer.
    shows: Mutex<VecDeque<String>>,
    /// The cookie of the last session, and how many there were.
    session: Mutex<(String, u64)>,
    asked: Mutex<Vec<Asked>>,
    says: Mutex<VecDeque<Says>>,
    /// What came over `/sync`.
    synced: Mutex<Vec<Json>>,
    connections: AtomicU64,
    /// Raised when all sockets are to be cut.
    cuts: watch::Sender<u64>,
}

fn answer(status: &str, more: &str, body: &str) -> String {
    format!(
        "HTTP/1.1 {status}\r\ncontent-length: {}\r\n{more}\r\n{body}",
        body.len()
    )
}

impl House {
    /// One for the device of `key`, in the clear or by `tls`.
    async fn opens(key: PublicKey, tls: Option<TlsAcceptor>) -> Arc<Self> {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let scheme = if tls.is_some() { "https" } else { "http" };
        let home = Home::parse(&format!("{scheme}://localhost:{port}")).unwrap();
        Self::listens(listener, FakeHome::new(home, key), None, tls)
    }

    /// One that is reached by its link alone, whoever leads there.
    async fn behind_a_link(key: PublicKey) -> Arc<Self> {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let (device, link) = FakeHome::by_link("linked", port, key);
        Self::listens(listener, device, Some(link), None)
    }

    fn listens(
        listener: TcpListener,
        device: FakeHome,
        link: Option<PlainLink>,
        tls: Option<TlsAcceptor>,
    ) -> Arc<Self> {
        let house = Arc::new(Self {
            home: device.home().clone(),
            link,
            device: Mutex::new(device),
            began: Mutex::default(),
            shows: Mutex::default(),
            session: Mutex::default(),
            asked: Mutex::default(),
            says: Mutex::default(),
            synced: Mutex::default(),
            connections: AtomicU64::new(0),
            cuts: watch::Sender::new(0),
        });
        let serves = house.clone();
        tokio::spawn(async move {
            loop {
                let (stream, _) = listener.accept().await.unwrap();
                let (house, tls) = (serves.clone(), tls.clone());
                tokio::spawn(async move {
                    let stream: Stream = match tls {
                        None => Box::new(stream),
                        Some(tls) => match tls.accept(stream).await {
                            Ok(stream) => Box::new(stream),
                            Err(_) => return,
                        },
                    };
                    let _ = house.serves(BufReader::new(stream)).await;
                });
            }
        });
        house
    }

    fn asked(&self) -> Vec<Asked> {
        held(&self.asked).clone()
    }

    fn lines(&self) -> Vec<String> {
        self.asked().into_iter().map(|it| it.line).collect()
    }

    fn says_next(&self, says: Says) {
        held(&self.says).push_back(says);
    }

    async fn serves(&self, mut stream: BufReader<Stream>) -> std::io::Result<()> {
        let connection = self.connections.fetch_add(1, Ordering::Relaxed);
        let mut is_new = true;
        loop {
            let mut head = Vec::new();
            while !head.ends_with(b"\r\n\r\n") {
                head.push(stream.read_u8().await?);
            }
            let head = String::from_utf8(head).unwrap();
            let mut lines = head.lines();
            let line = lines.next().unwrap().trim_end_matches(" HTTP/1.1");
            let headers: BTreeMap<String, String> = lines
                .filter_map(|it| it.split_once(": "))
                .map(|(name, value)| (name.to_owned(), value.to_owned()))
                .collect();
            let length = headers
                .get("content-length")
                .map_or(0, |it| it.parse().unwrap());
            let mut body = vec![0; length];
            stream.read_exact(&mut body).await?;
            if std::mem::take(&mut is_new) {
                held(&self.began).push(line.to_owned());
            }
            if let Some(query) = line.strip_prefix("GET /auth/whose?") {
                let own = held(&self.shows).pop_front();
                let said = own.unwrap_or_else(|| answer("200 OK", "", &self.shown(query)));
                stream.write_all(said.as_bytes()).await?;
                stream.flush().await?;
                continue;
            }
            let asked = Asked {
                line: line.to_owned(),
                headers,
                body: String::from_utf8(body).unwrap(),
                connection,
            };
            held(&self.asked).push(asked.clone());
            let says = held(&self.says).pop_front();
            let own = match says {
                Some(Says::Nothing) => return Ok(()),
                Some(Says::Bytes(bytes)) => Some(bytes),
                Some(Says::Once(says)) => {
                    says.notified().await;
                    None
                }
                Some(Says::Last(bytes)) => {
                    stream.write_all(bytes.as_bytes()).await?;
                    return stream.shutdown().await;
                }
                None => None,
            };
            let said = own.or_else(|| self.answers(&asked));
            let Some(said) = said else {
                return self.is_a_socket(stream, &asked).await;
            };
            stream.write_all(said.as_bytes()).await?;
            stream.flush().await?;
        }
    }

    /// What it answers whose it is.
    fn shown(&self, query: &str) -> String {
        let (nonce, reads) = Question::asked_by(query).unwrap();
        let device = held(&self.device);
        let question = Question::new(self.home.clone(), device.peer, nonce, reads);
        let now = SystemClock::start().now().wall;
        json::write(&device.shows(&question.unwrap(), now).to_json())
    }

    /// What the home answers, or none for what becomes a socket.
    fn answers(&self, asked: &Asked) -> Option<String> {
        let session = held(&self.session).0.clone();
        let is_in = !session.is_empty()
            && asked.header("cookie") == Some(&session)
            && asked.header("origin") == Some(self.home.as_str());
        Some(match asked.line.as_str() {
            "GET /login" => {
                let page = format!(
                    r#"<!doctype html><html data-account-directory="{}">"#,
                    directory().as_str()
                );
                answer("200 OK", "", &page)
            }
            "GET /device/websocket" => return None,
            "GET /sync" if is_in => return None,
            "POST /auth/device/complete" => {
                let ticket = asked.body.strip_prefix("ticket=").unwrap();
                if !held(&self.device).redeems(ticket) {
                    return Some(answer("401 Unauthorized", "", "{}"));
                }
                let mut session = held(&self.session);
                let (nth, port) = (session.1 + 1, self.home.as_str().rsplit(':').next());
                *session = (format!("cyfr_session=s{nth}:{}", port.unwrap()), nth);
                let cookie = &session.0;
                let more = format!("set-cookie: {cookie}; HttpOnly; SameSite=Strict; Path=/\r\n");
                answer("200 OK", &more, "{}")
            }
            _ if is_in => answer("200 OK", "", r#"{"done":{}}"#),
            _ => answer("403 Forbidden", "", "{}"),
        })
    }

    async fn is_a_socket(
        &self,
        mut stream: BufReader<Stream>,
        asked: &Asked,
    ) -> std::io::Result<()> {
        let accept = accept_of(asked.header("sec-websocket-key").unwrap());
        let head = format!(
            "HTTP/1.1 101 Switching Protocols\r\nconnection: Upgrade\r\nupgrade: websocket\r\n\
             sec-websocket-accept: {accept}\r\n\r\n"
        );
        stream.write_all(head.as_bytes()).await?;
        stream.flush().await?;
        let mut cuts = self.cuts.subscribe();
        loop {
            let (opcode, payload) = tokio::select! {
                came = hears(&mut stream) => came?,
                _ = cuts.changed() => return Ok(()),
            };
            if opcode == 0x9 {
                says(&mut stream, 0xa, &payload).await?;
                continue;
            }
            if opcode == 0x8 {
                held(&self.asked).push(Asked {
                    line: format!("closed {}", asked.line),
                    ..Asked::default()
                });
                return Ok(());
            }
            let text = String::from_utf8(payload).unwrap();
            let answers = if asked.line == "GET /device/websocket" {
                let now = SystemClock::start().now().wall;
                held(&self.device).hears(&text, now)
            } else {
                self.synced(&text)
            };
            for answer in answers {
                says(&mut stream, 0x1, answer.as_bytes()).await?;
            }
        }
    }

    fn synced(&self, text: &str) -> Vec<String> {
        let frame: Json = serde_json::from_str(text).unwrap();
        let said = match frame["t"].as_str().unwrap() {
            "hello" => {
                let nth = held(&self.session).1;
                let session = format!("ses_01a09fee-045b-770b-b745-a62792bb88{nth:02}");
                vec![
                    json!({"t": "ready", "activation": "act_01a09fee-045b-770b-b745-a62792bb8800",
                    "session_id": session, "session_expires": 1, "app": "",
                    "catalog": CATALOG_DIGEST, "release": "2.1.0"}),
                ]
            }
            _ => Vec::new(),
        };
        held(&self.synced).push(frame);
        said.iter().map(Json::to_string).collect()
    }

    /// Waits until `is` of what was asked so far, or fails.
    async fn until(&self, what: &str, is: impl Fn(&Self) -> bool) {
        let waits = async {
            while !is(self) {
                sleep(Duration::from_millis(5)).await;
            }
        };
        let came = timeout(WITHIN, waits).await;
        assert!(came.is_ok(), "{what}: {:?}", self.lines());
    }

    /// Whether the host agreed `times` over `/sync`: its cards are read then.
    fn agreed(&self, times: usize) -> bool {
        let reads = |it: &&Json| it["stream"] == "system.cards";
        held(&self.synced).iter().filter(reads).count() == times
    }

    fn way(&self) -> Way {
        way_to(&self.home, Trust::of_the_system())
    }
}

fn way_to(home: &Home, trust: Trust) -> Way {
    let to = (Place::of(home, false).unwrap(), Some(Whose::of(home, None)));
    Way::to(to, Arc::new(trust), Handle::current())
}

/// One to a place that is no home.
fn way_to_a_service(home: &Home, trust: Trust) -> Way {
    let to = (Place::of(home, false).unwrap(), None);
    Way::to(to, Arc::new(trust), Handle::current())
}

/// One frame of a client's: its opcode, and what it holds.
async fn hears(stream: &mut BufReader<Stream>) -> std::io::Result<(u8, Vec<u8>)> {
    let first = stream.read_u8().await?;
    let second = stream.read_u8().await?;
    assert_ne!(second & 0x80, 0, "a client masks what it says");
    let length = match second & 0x7f {
        126 => u64::from(stream.read_u16().await?),
        127 => stream.read_u64().await?,
        length => u64::from(length),
    };
    let mut mask = [0; 4];
    stream.read_exact(&mut mask).await?;
    let mut payload = vec![0; usize::try_from(length).unwrap()];
    stream.read_exact(&mut payload).await?;
    for (byte, mask) in payload.iter_mut().zip(mask.iter().cycle()) {
        *byte ^= mask;
    }
    Ok((first & 0x0f, payload))
}

async fn says(stream: &mut BufReader<Stream>, opcode: u8, payload: &[u8]) -> std::io::Result<()> {
    let mut frame = vec![0x80 | opcode];
    match payload.len() {
        length @ 0..126 => frame.push(length as u8),
        length => {
            frame.push(126);
            frame.extend(u16::try_from(length).unwrap().to_be_bytes());
        }
    }
    frame.extend(payload);
    stream.write_all(&frame).await?;
    stream.flush().await
}

// ----- The program around the host.

struct App {
    homes: Mutex<Homes>,
    network: OnceLock<Network>,
    clock: SystemClock,
    watch: Arc<FakeLockWatch>,
    /// What the next start would find.
    kept: Mutex<Kept>,
    /// What there was to do that is nobody's here, each in a word.
    did: Mutex<Vec<String>>,
}

/// It carries out what the host says while it holds it, so that nothing is
/// done out of order.
impl Program for App {
    fn tell(&self, then: Telling<'_>) {
        let mut homes = held(&self.homes);
        let now = self.clock.now();
        let mut acts = VecDeque::from(then(&mut homes, now));
        while let Some(act) = acts.pop_front() {
            match act {
                Act::Net { home, net } => net.carry(&home, self.network.get().unwrap()),
                Act::Keep(kept) => {
                    acts.extend(homes.was_kept(There::is((*kept).clone()), now));
                    *held(&self.kept) = *kept;
                }
                Act::CreateSystem { instance } => {
                    acts.extend(homes.system_listen(instance, now));
                }
                // Its person reads it, and closes the window.
                Act::ToSystem { instance, told } if told.write().contains("not_confirmed") => {
                    held(&self.did).push("not confirmed".to_owned());
                    acts.extend(homes.system_gone(instance, now));
                }
                Act::ToSystem { instance, told } if told.write().contains("not_finished") => {
                    held(&self.did).push("not finished".to_owned());
                    acts.extend(homes.system_gone(instance, now));
                }
                Act::ToMain { payload, .. } if payload.json.contains(r#""signed":true"#) => {
                    held(&self.did).push("signed".to_owned());
                }
                _ => {}
            }
        }
    }
}

fn key() -> PublicKey {
    FakeHolder::of_seed([3; 32]).key()
}

impl App {
    fn opens() -> Arc<Self> {
        Self::opens_by(Trust::of_the_system())
    }

    fn opens_by(trust: Trust) -> Arc<Self> {
        Self::opens_with(trust, Arc::new(Gate::default()))
    }

    fn opens_with(trust: Trust, dial: Arc<dyn Starts>) -> Arc<Self> {
        let watch = Arc::new(FakeLockWatch::unlocked());
        let holder = Arc::new(FakeHolder::new([3; 32], watch.clone()));
        let homes = Homes::new(
            Catalog::GENERATED,
            Version::new(2, 1, 0),
            Arc::new(SystemDraw),
            signed_in(&holder, &watch),
            following(&holder, true),
            "Laptop",
            DESK_CACHE_BYTES,
        );
        let app = Arc::new(Self {
            homes: Mutex::new(homes),
            network: OnceLock::new(),
            clock: SystemClock::start(),
            watch,
            kept: Mutex::default(),
            did: Mutex::default(),
        });
        let network = Network::by(trust, app.clone(), directory(), Handle::current(), dial);
        assert!(app.network.set(network).is_ok());
        let ticks = Arc::downgrade(&app);
        tokio::spawn(async move {
            while let Some(app) = ticks.upgrade() {
                app.tell(Box::new(Homes::tick));
                drop(app);
                sleep(Duration::from_millis(10)).await;
            }
        });
        app
    }

    /// Goes to a home, with what is `known` of it.
    fn goes_to(&self, home: &Home, known: Option<Known>) {
        self.tell(Box::new(|homes, now| {
            homes
                .enroll(home.clone(), Places::default(), "one", known)
                .unwrap();
            homes.connect(home, None, now).unwrap()
        }));
    }

    fn device(&self, state: DeviceState) {
        self.watch.set(state);
        self.tell(Box::new(|homes, now| homes.device(state, now)));
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_home_is_gone_to_from_its_page_to_its_cards() {
    let (house, app) = (House::opens(key(), None).await, App::opens());
    app.goes_to(&house.home, None);
    house.until("the two agree", |it| it.agreed(1)).await;
    let asked = house.asked();
    let lines: Vec<&str> = asked.iter().map(|it| it.line.as_str()).collect();
    assert_eq!(
        lines,
        [
            "GET /login",
            "GET /device/websocket",
            "POST /auth/device/complete",
            "GET /sync",
        ]
    );
    let [page, channel, ticket, sync] = &asked[..] else {
        unreachable!()
    };
    // Each says who asks as far as the home has to know it, and no further.
    let origin = Some(house.home.as_str());
    let session = held(&house.session).0.clone();
    for (asked, from, by) in [
        (page, None, None),
        (channel, None, None),
        (ticket, origin, None),
        (sync, origin, Some(session.as_str())),
    ] {
        assert_eq!(asked.header("origin"), from, "{}", asked.line);
        assert_eq!(asked.header("cookie"), by, "{}", asked.line);
        assert!(house.home.as_str().ends_with(asked.header("host").unwrap()));
    }
    let client = held(&house.device).client();
    assert!(held(&app.kept).write().contains(client.as_str()));
}

#[tokio::test(flavor = "multi_thread")]
async fn a_home_whose_sockets_are_cut_is_there_again_under_its_session() {
    let (house, app) = (House::opens(key(), None).await, App::opens());
    let known = held(&house.device).known();
    app.goes_to(&house.home, Some(known));
    house.until("the two agree", |it| it.agreed(1)).await;
    house.cuts.send_modify(|it| *it += 1);
    house.until("they do again", |it| it.agreed(2)).await;
    // This home kept the session, so no other was unlocked.
    house
        .until("the channel is back", |it| {
            let lines = it.lines();
            lines
                .iter()
                .filter(|it| *it == "GET /device/websocket")
                .count()
                == 2
        })
        .await;
    assert_eq!(held(&house.session).1, 1);
    assert!(!house.lines().contains(&"GET /login".to_owned()));
}

/// A test of the whole way that a lock ends: what was unlocked is locked at
/// the home, both sockets are closed, and nothing more is said to it before
/// the device is unlocked again.
#[tokio::test(flavor = "multi_thread")]
async fn a_locked_device_leaves_every_home_and_comes_back() {
    let app = App::opens();
    let houses = [
        House::opens(key(), None).await,
        House::opens(key(), None).await,
    ];
    for house in &houses {
        let known = held(&house.device).known();
        app.goes_to(&house.home, Some(known));
        house.until("the two agree", |it| it.agreed(1)).await;
    }
    app.device(DeviceState::Locked);
    for house in &houses {
        house
            .until("both are closed", |it| {
                let lines = it.lines();
                lines.iter().filter(|it| it.starts_with("closed")).count() == 2
            })
            .await;
        assert!(held(&house.device).open.is_empty(), "the session is locked");
    }
    let before = houses.each_ref().map(|it| it.asked().len());
    sleep(Duration::from_millis(600)).await;
    assert_eq!(houses.each_ref().map(|it| it.asked().len()), before);
    app.device(DeviceState::Unlocked);
    for house in &houses {
        house.until("the two agree again", |it| it.agreed(2)).await;
        // Under another session, and never the other home's.
        assert_eq!(held(&house.session).1, 2);
        let own = house.home.as_str().rsplit(':').next().unwrap();
        for asked in house.asked() {
            assert!(asked.header("cookie").is_none_or(|it| it.ends_with(own)));
        }
    }
}

// ----- The HTTP door.

fn call(op: &str) -> Post {
    Post {
        errand: Errand::Call {
            enrolled: 1,
            number: 1,
        },
        op: op.to_owned(),
        args: Raw::parse(r#"{"n":1}"#).unwrap(),
        idem: Some(IdempotencyKey::parse("k1").unwrap()),
        confirmation: Some(CardId::mint(1, [1; 10])),
    }
}

/// A way to `house` with a session there.
async fn unlocked(house: &House) -> Way {
    let way = house.way();
    let ticket = held(&house.device).ticketed();
    assert!(redeems(&way, &ticket).await);
    way
}

#[tokio::test]
async fn a_call_says_who_asks_and_is_answered_or_not() {
    let house = House::opens(key(), None).await;
    // Without a session nothing is sent.
    assert_eq!(calls(&house.way(), call("a.b")).await, None);
    assert!(house.asked().is_empty());
    let way = unlocked(&house).await;
    let done = calls(&way, call("canvas.read")).await.unwrap().unwrap();
    assert_eq!(done.as_str(), r#"{"done":{}}"#);
    let asked = house.asked().pop().unwrap();
    assert_eq!(asked.line, "POST /api/v2/call/canvas.read");
    assert_eq!(asked.body, r#"{"n":1}"#);
    let card = CardId::mint(1, [1; 10]).to_string();
    for (name, value) in [
        ("content-type", "application/json"),
        ("idempotency-key", "k1"),
        ("cyfr-confirmation", card.as_str()),
        ("origin", house.home.as_str()),
        ("cookie", held(&house.session).0.as_str()),
        ("accept-encoding", "identity"),
    ] {
        assert_eq!(asked.header(name), Some(value));
    }

    let why = GateRejection::confirm(CardId::mint(1, [2; 10]));
    let refusal = serde_json::to_string(&why).unwrap();
    let long = "x".repeat(CALL.bytes + 1);
    let elsewhere = "location: https://evil.example/\r\n";
    for (said, came) in [
        (
            answer("428 Precondition Required", "", &refusal),
            Some(Err(why)),
        ),
        // What is before the home says something, and somewhere else.
        (answer("502 Bad Gateway", "", "<html>"), None),
        (answer("302 Found", elsewhere, ""), None),
        (answer("200 OK", "", &long), None),
        (
            "HTTP/1.1 200 OK\r\ncontent-length: 9\r\n\r\n{}".to_owned(),
            None,
        ),
        ("nothing of the kind\r\n\r\n".to_owned(), None),
    ] {
        house.says_next(Says::Last(said.clone()));
        let answered = calls(&way, call("canvas.read")).await;
        assert_eq!(answered, came, "{}", &said[..said.len().min(60)]);
    }
}

/// How much runs here beside the test itself.
fn alive() -> usize {
    Handle::current().metrics().num_alive_tasks()
}

/// Waits until no more runs here than `before`: what was begun since is over.
async fn until_alive(before: usize) {
    let waits = async {
        while alive() > before {
            sleep(Duration::from_millis(5)).await;
        }
    };
    assert!(timeout(WITHIN, waits).await.is_ok(), "something goes on");
}

/// Connections are kept for what is asked next. One the home closed while
/// nothing was asked by it costs nothing, and a request that was read is
/// never sent again.
#[tokio::test]
async fn a_request_goes_once_and_by_a_connection_there_is() {
    let house = House::opens(key(), None).await;
    let before = alive();
    let way = unlocked(&house).await;
    for _ in 0..3 {
        assert!(calls(&way, call("a.b")).await.unwrap().is_ok());
    }
    let by: Vec<u64> = house.asked().iter().map(|it| it.connection).collect();
    assert_eq!(by, [0, 0, 0, 0]);
    house.says_next(Says::Last(answer("200 OK", "", "{}")));
    assert!(calls(&way, call("a.b")).await.unwrap().is_ok());
    // Both ends of the connection are closed by then.
    until_alive(before).await;
    assert!(calls(&way, call("a.b")).await.unwrap().is_ok());
    let before = house.asked().len();
    assert_eq!(house.asked()[before - 1].connection, 1);
    house.says_next(Says::Nothing);
    assert_eq!(calls(&way, call("a.b")).await, None);
    assert_eq!(house.asked().len(), before + 1);
}

/// A home is dialed anew because it was lost. A connection to it that is still
/// kept may lead nowhere without saying so, and nothing is asked by it.
#[tokio::test(flavor = "multi_thread")]
async fn a_home_that_was_lost_is_asked_by_a_new_connection() {
    let (house, app) = (House::opens(key(), None).await, App::opens());
    let known = held(&house.device).known();
    app.goes_to(&house.home, Some(known));
    house.until("the two agree", |it| it.agreed(1)).await;
    let asks = |number| {
        let errand = Errand::Call {
            enrolled: 1,
            number,
        };
        let post = Post {
            errand,
            ..call("a.b")
        };
        app.network.get().unwrap().post(&house.home, &post);
    };
    let by = |house: &House| -> Vec<u64> {
        let asked = house.asked().into_iter();
        let calls = asked.filter(|it| it.line.contains("/api/"));
        calls.map(|it| it.connection).collect()
    };
    asks(1);
    house.until("it is called", |it| by(it).len() == 1).await;
    // The connection is kept once the answer has come.
    let network = app.network.get().unwrap();
    let is_answered = async {
        while !held(&network.0.homes)[house.home.as_str()].posts.is_empty() {
            sleep(Duration::from_millis(5)).await;
        }
    };
    timeout(WITHIN, is_answered).await.unwrap();
    asks(2);
    house
        .until("it is called again", |it| by(it).len() == 2)
        .await;
    assert_eq!(by(&house)[0], by(&house)[1]);
    house.cuts.send_modify(|it| *it += 1);
    house.until("they agree again", |it| it.agreed(2)).await;
    asks(3);
    house
        .until("it is called anew", |it| by(it).len() == 3)
        .await;
    assert_ne!(by(&house)[1], by(&house)[2]);
}

/// A provider's code goes to the home that asked, under its session. Whether
/// the home took it is told either way: the application reads its accounts
/// again, or its person hears that the connection was not finished. Where the home's
/// answer is lost, or is none of its own, they hear that nobody knows.
#[tokio::test(flavor = "multi_thread")]
async fn a_providers_code_is_handed_in_and_what_came_of_it_is_told() {
    let (house, app) = (House::opens(key(), None).await, App::opens());
    let known = held(&house.device).known();
    app.goes_to(&house.home, Some(known));
    house.until("the two agree", |it| it.agreed(1)).await;
    app.tell(Box::new(|homes, now| {
        let mut acts = homes.show(&house.home, now);
        let made = acts.iter().find_map(|it| match it {
            Act::CreateMain { generation, .. } => Some(*generation),
            _ => None,
        });
        acts.extend(homes.bridge_listen(made.unwrap(), now).unwrap());
        acts
    }));
    let state = format!("n.{}", "A".repeat(43));
    let network = app.network.get().unwrap();
    // What is told of it, in order, once that is as much as is `expected`.
    let comes_to = async |home: &Home, says: Option<Says>, expected: &[&str]| {
        held(&app.did).clear();
        held(&house.says).extend(says);
        network.hand_in(Redeem {
            home: home.clone(),
            epoch: 1,
            entry: EntryId::mint(1, [1; 10]),
            state: GrantState::parse(&state).unwrap(),
            code: Secret::new("a code".to_owned()),
        });
        let came = async {
            while held(&app.did).len() < expected.len() {
                sleep(Duration::from_millis(5)).await;
            }
        };
        timeout(WITHIN, came).await.unwrap();
        assert_eq!(*held(&app.did), expected);
    };
    comes_to(&house.home, None, &["signed"]).await;
    let asked = house.asked().pop().unwrap();
    assert_eq!(asked.line, "POST /auth/oauth/callback");
    let body: Json = serde_json::from_str(&asked.body).unwrap();
    assert_eq!(body, json!({"state": state, "code": "a code"}));
    assert_eq!(asked.header("cookie"), Some(&*held(&house.session).0));
    assert_eq!(asked.header("origin"), Some(house.home.as_str()));
    let refuses = |class: &str| {
        let why = json!({"class": class, "reason": "grant_not_found", "message": "No."});
        Says::Bytes(answer("409 Conflict", "", &why.to_string()))
    };
    comes_to(&house.home, Some(refuses("not_found")), &["not finished"]).await;
    for unknown in [
        Says::Nothing,
        Says::Bytes(answer("502 Bad Gateway", "", "{}")),
        refuses("uncertain"),
    ] {
        comes_to(&house.home, Some(unknown), &["signed", "not confirmed"]).await;
    }
    // There is no way to one that was left meanwhile.
    let before = house.asked().len();
    let gone = Home::parse("https://alice.example").unwrap();
    comes_to(&gone, None, &["not finished"]).await;
    assert_eq!(house.asked().len(), before);
}

/// What becomes of a ticket is waited for whatever else is asked of its home
/// meanwhile: the host has no session before it hears of that.
#[tokio::test(flavor = "multi_thread")]
async fn a_ticket_on_its_way_goes_on_beside_a_page() {
    let (house, app) = (House::opens(key(), None).await, App::opens());
    let (network, says) = (app.network.get().unwrap(), Arc::new(Notify::new()));
    house.says_next(Says::Once(says.clone()));
    let ticket = held(&house.device).ticketed();
    let route = Route::Address {
        home: house.home.clone(),
        is_told: false,
    };
    network.through(&house.home, &route);
    network.redeem(&house.home, 1, &ticket);
    house
        .until("the ticket is there", |it| it.lines().len() == 1)
        .await;
    network.look(&house.home);
    house
        .until("the page is read", |it| it.lines().len() == 2)
        .await;
    says.notify_one();
    let has_session = || {
        let homes = held(&network.0.homes);
        let way = &homes[house.home.as_str()].way;
        way.request(Method::GET, "/", As::Session).is_some()
    };
    let is_in = async {
        while !has_session() {
            sleep(Duration::from_millis(5)).await;
        }
    };
    assert!(timeout(WITHIN, is_in).await.is_ok(), "it was given up");
}

/// A home that takes no more of a large message holds nothing of the app's once
/// that is given up: no connection stays for what would never be taken.
#[tokio::test]
async fn a_post_that_is_given_up_ends_its_connection() {
    let (tls, vouches) = shows("localhost");
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let home = Home::parse(&format!("https://localhost:{port}")).unwrap();
    let way = Arc::new(way_to_a_service(&home, trusts(vouches)));
    let session = [(SET_COOKIE, "a=1".parse().unwrap())];
    assert!(way.keeps(&HeaderMap::from_iter(session)));
    let before = alive();
    let args = format!(r#"{{"pad":"{}"}}"#, "x".repeat(32 * 1024 * 1024));
    let post = Post {
        args: Raw::parse(&args).unwrap(),
        ..call("a.b")
    };
    let by = way.clone();
    let posts = tokio::spawn(async move { calls(&by, post).await });
    let mut stream = tls
        .accept(listener.accept().await.unwrap().0)
        .await
        .unwrap();
    // It reads how the message begins, and then nothing more.
    assert_eq!(stream.read_u8().await.unwrap(), b'P');
    sleep(Duration::from_millis(100)).await;
    assert!(alive() > before + 1 && !posts.is_finished());
    posts.abort();
    until_alive(before).await;
}

#[tokio::test]
async fn a_ticket_that_gives_no_one_cookie_is_none() {
    let house = House::opens(key(), None).await;
    let way = unlocked(&house).await;
    let two = "set-cookie: a=1\r\nset-cookie: b=2\r\n";
    let long = format!("set-cookie: a={}\r\n", "x".repeat(5_000));
    for more in ["", two, "set-cookie: =1\r\n", "set-cookie: a\r\n", &long] {
        house.says_next(Says::Bytes(answer("200 OK", more, "{}")));
        assert!(!redeems(&way, "t").await, "{more:.40}");
        // The session before it is over with it.
        assert_eq!(calls(&way, call("a.b")).await, None);
    }
    assert!(!house.lines().iter().any(|it| it.contains("/api/")));
}

#[tokio::test]
async fn a_page_names_a_directory_or_is_no_homes() {
    let house = House::opens(key(), None).await;
    let way = house.way();
    assert_eq!(directory_of(&way).await, Ok(Ok(directory())));
    let elsewhere = "location: https://evil.example/login\r\n";
    let none = Ok(Err(Unnamed::Missing));
    let silent = Err(Unmet::Silent);
    for (said, came) in [
        (answer("200 OK", "", "<html>"), none.clone()),
        (answer("404 Not Found", "", "<html>"), none.clone()),
        (
            answer("403 Forbidden", "", r#"{"reason":"link_refused"}"#),
            none.clone(),
        ),
        (answer("302 Found", elsewhere, ""), none),
        (answer("503 Service Unavailable", "", ""), silent.clone()),
        (answer("429 Too Many Requests", "", ""), silent.clone()),
        (
            answer("200 OK", "", &"x".repeat(PAGE.bytes + 1)),
            silent.clone(),
        ),
    ] {
        house.says_next(Says::Bytes(said.clone()));
        assert_eq!(directory_of(&way).await, came, "{said:.30}");
    }
    // One that does not say how long it is ends with its connection, and is
    // read no further than one that does.
    let page = r#"<html data-account-directory="https://account.example">"#;
    for (more, came) in [(0, Ok(Ok(directory()))), (PAGE.bytes, silent)] {
        let long = format!("HTTP/1.1 200 OK\r\n\r\n{page}{}", " ".repeat(more));
        house.says_next(Says::Last(long));
        assert_eq!(directory_of(&way).await, came, "{more}");
    }
}

// ----- Whose it is.

/// Each connection begins with that question, by a word of its own, and hears
/// nothing else before it is answered.
#[tokio::test(flavor = "multi_thread")]
async fn whose_a_home_is_is_asked_first_on_every_connection() {
    for house in [
        House::opens(key(), None).await,
        House::behind_a_link(key()).await,
    ] {
        let app = match house.link {
            Some(_) => App::opens_with(Trust::of_the_system(), {
                Arc::new(Shares(Gate::to(&house)))
            }),
            None => App::opens(),
        };
        match house.link {
            Some(_) => app.goes_through(&house),
            None => app.goes_to(&house.home, None),
        }
        house.until("the two agree", |it| it.agreed(1)).await;
        let began = held(&house.began).clone();
        assert!(began.len() > 2);
        assert_eq!(
            began.len() as u64,
            house.connections.load(Ordering::Relaxed)
        );
        for (nth, line) in began.iter().enumerate() {
            assert!(line.starts_with("GET /auth/whose?nonce="), "{line}");
            assert!(!began[..nth].contains(line), "no word is used twice");
        }
    }
}

#[tokio::test]
async fn who_does_not_show_that_it_is_the_home_is_told_nothing() {
    let house = House::opens(key(), None).await;
    let other = House::opens(key(), None).await;
    let [its, another] = [&house, &other].map(|it| held(&it.device).home_key());
    let way = house.way();
    way.knows(its);
    assert_eq!(directory_of(&way).await, Ok(Ok(directory())));
    // What it answered before is no answer now, nor is what is none.
    let (_, met) = Open::over(&house.way(), Line::Device).await.unwrap();
    let before = json::write(&met.shown.unwrap().answer.to_json());
    for (status, body, why) in [
        ("200 OK", before.as_str(), Unmet::Another),
        ("200 OK", "{}", Unmet::NoHome),
        ("200 OK", "<html>", Unmet::NoHome),
        ("404 Not Found", "", Unmet::NoHome),
        (
            "403 Forbidden",
            r#"{"reason":"link_refused"}"#,
            Unmet::NoHome,
        ),
        ("503 Service Unavailable", "", Unmet::Silent),
        ("429 Too Many Requests", "", Unmet::Silent),
    ] {
        way.begins_anew();
        held(&house.shows).push_back(answer(status, "", body));
        let asked = house.asked().len();
        assert_eq!(directory_of(&way).await, Err(why), "{status} {body}");
        held(&house.shows).push_back(answer(status, "", body));
        assert_eq!(Open::over(&way, Line::Device).await.err(), Some(why));
        assert_eq!(house.asked().len(), asked, "{status} {body}");
    }
    // Another home stands there now: a connection that is open is not asked
    // again, and none opens to it.
    assert_eq!(directory_of(&way).await, Ok(Ok(directory())));
    let asked = house.asked().len();
    way.knows(another);
    assert_eq!(directory_of(&way).await, Err(Unmet::Another));
    assert_eq!(house.asked().len(), asked);
}

/// Somebody typed an address: what answers there is held to all that needs no
/// key of the home's, before it is told who asks or brought what lets them in.
#[tokio::test]
async fn whoever_answers_no_question_is_told_nothing_though_no_key_is_known() {
    let house = House::opens(key(), None).await;
    let (_, met) = Open::over(&house.way(), Line::Device).await.unwrap();
    let shown = met.shown.unwrap();
    let before = json::write(&shown.answer.to_json());
    let now = SystemClock::start().now().wall;
    let long_over = now - 30 * 24 * 60 * 60 * 1_000;
    let over = held(&house.device).shows(&shown.question, long_over);
    for body in [before, json::write(&over.to_json())] {
        let way = house.way();
        let asked = house.asked().len();
        for _ in 0..2 {
            held(&house.shows).push_back(answer("200 OK", "", &body));
        }
        assert_eq!(directory_of(&way).await, Err(Unmet::Another), "{body}");
        let opened = Open::over(&way, Line::Device).await;
        assert_eq!(opened.err(), Some(Unmet::Another));
        assert_eq!(house.asked().len(), asked, "{body}");
    }
}

/// A home of a release that this app speaks nothing with any more shows that as it says
/// whose it is, at an address and by its link: it hears nothing of anybody.
#[tokio::test]
async fn an_older_home_is_told_apart_before_it_is_told_anything() {
    for house in [
        House::opens(key(), None).await,
        House::behind_a_link(key()).await,
    ] {
        let gate = Gate::to(&house);
        let way = match house.link {
            Some(_) => through(&house, &gate),
            None => house.way(),
        };
        held(&house.device).reads = LEAST - 1;
        assert_eq!(directory_of(&way).await, Err(Unmet::TooOld));
        let opened = Open::over(&way, Line::Device).await;
        assert_eq!(opened.err(), Some(Unmet::TooOld));
        assert!(house.asked().is_empty());
        assert!(held(&house.device).texts.is_empty());
    }
}

/// Nobody waits for a home that no way leads to.
#[tokio::test(flavor = "multi_thread")]
async fn a_home_that_no_way_leads_to_is_said_to_be_silent_at_once() {
    let (house, app) = (House::opens(key(), None).await, App::opens());
    let known = Some(held(&house.device).known());
    let mut dialed = None;
    let mut due = None;
    app.tell(Box::new(|homes, now| {
        let home = house.home.clone();
        homes
            .enroll(home.clone(), Places::default(), "one", known)
            .unwrap();
        // No way is said to the network.
        for act in homes.connect(&home, None, now).unwrap() {
            if let Act::Net {
                net: Net::Dial(socket),
                ..
            } = act
            {
                dialed = Some(socket);
            }
        }
        due = homes.due(now);
        Vec::new()
    }));
    let network = app.network.get().unwrap();
    network.dial(&house.home, dialed.unwrap());
    let is_told = async {
        while held(&app.homes).due(app.clock.now()) >= due {
            sleep(Duration::from_millis(5)).await;
        }
    };
    assert!(timeout(WITHIN, is_told).await.is_ok(), "nobody says so");
}

/// Of a home that no key is known of the host has the answer, and holds it to
/// the key that one names.
#[tokio::test]
async fn what_a_home_showed_goes_with_its_channel() {
    let house = House::opens(key(), None).await;
    let its = held(&house.device).home_key();
    let way = house.way();
    let (_, met) = Open::over(&way, Line::Device).await.unwrap();
    assert_eq!(met.came.peer(), None);
    assert_eq!(met.shown.unwrap().is_of(&its), Ok(()));
    way.knows(its);
    let (_, met) = Open::over(&way, Line::Device).await.unwrap();
    assert_eq!(met.shown, None);
}

// ----- Sockets.

#[tokio::test]
async fn what_opens_no_socket_is_none() {
    let house = House::opens(key(), None).await;
    let way = house.way();
    assert!(Open::over(&way, Line::Device).await.is_ok());
    let switches = "HTTP/1.1 101 Switching Protocols\r\nconnection: Upgrade\r\n";
    let accept = "sec-websocket-accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n";
    for said in [
        // It answers another key.
        format!("{switches}upgrade: websocket\r\n{accept}\r\n"),
        format!("{switches}upgrade: websocket\r\n\r\n"),
        format!("{switches}upgrade: h2c\r\n{accept}\r\n"),
        answer("200 OK", "", ""),
        answer("302 Found", "location: /elsewhere\r\n", ""),
        answer("429 Too Many Requests", "", "{}"),
    ] {
        house.says_next(Says::Last(said.clone()));
        let opened = Open::over(&way, Line::Device).await;
        assert_eq!(opened.err(), Some(Unmet::Silent), "{said}");
    }
    // Nor is anything asked for a session there is none of.
    let before = house.asked().len();
    assert!(Open::over(&way, Line::Sync).await.is_err());
    assert_eq!(house.asked().len(), before);
}

/// Whoever leaves is there until the home has closed too. A home that answers
/// the last thing it was asked is not cut off for it, and reads that the socket
/// is closed.
#[tokio::test]
async fn a_socket_is_left_once_the_home_closes_it() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let at = listener.local_addr().unwrap();
    let (ours, theirs) = tokio::join!(TcpStream::connect(at), listener.accept());
    let mut open = Open::of(Box::new(ours.unwrap()), Line::Device);
    let mut home = BufReader::new(Box::new(theirs.unwrap().0) as Stream);
    open.says("a lock").await.unwrap();
    assert_eq!(hears(&mut home).await.unwrap(), (0x1, b"a lock".to_vec()));
    let leaves = tokio::spawn(open.leaves());
    // It has closed by now, and the home has yet to read that.
    sleep(Duration::from_millis(100)).await;
    for _ in 0..2 {
        says(&mut home, 0x1, b"locked").await.unwrap();
        sleep(Duration::from_millis(50)).await;
    }
    assert_eq!(hears(&mut home).await.unwrap(), (0x8, vec![0x03, 0xe8]));
    assert!(!leaves.is_finished());
    drop(home);
    timeout(WITHIN, leaves).await.unwrap().unwrap();
}

/// An open socket of the device's channel, and the home's end of it.
fn open() -> (Open, BufReader<Stream>) {
    let (ours, theirs) = duplex(1024 * 1024);
    let open = Open::of(Box::new(ours), Line::Device);
    (open, BufReader::new(Box::new(theirs)))
}

#[tokio::test(start_paused = true)]
async fn a_channel_that_leads_nowhere_is_found_out() {
    let (mut open, mut theirs) = open();
    let began = Instant::now();
    assert!(matches!(open.next().await, Came::Quiet));
    let quiet = began.elapsed();
    assert_eq!(quiet, Duration::from_millis(SILENCE_MS));
    open.pings().await.unwrap();
    assert_eq!(hears(&mut theirs).await.unwrap(), (0x9, vec![]));
    // It is there, and is asked again as late as before.
    says(&mut theirs, 0xa, b"").await.unwrap();
    assert!(matches!(open.next().await, Came::Quiet));
    open.pings().await.unwrap();
    // Now it does not say so.
    assert!(matches!(open.next().await, Came::Quiet));
    assert!(open.pings().await.is_none());
    // It has as long as for any word of its own.
    let answered = Duration::from_millis(STEP_MS);
    assert_eq!(began.elapsed(), quiet * 2 + answered);
}

#[tokio::test]
async fn a_socket_says_and_hears_what_there_is_whole() {
    let (mut open, mut theirs) = open();
    for length in [0, 125, 126, 70_000] {
        let text = "x".repeat(length);
        open.says(&text).await.unwrap();
        assert_eq!(hears(&mut theirs).await.unwrap(), (0x1, text.into_bytes()));
    }
    says(&mut theirs, 0x1, "ü".as_bytes()).await.unwrap();
    says(&mut theirs, 0x9, b"there?").await.unwrap();
    says(&mut theirs, 0x8, b"\x11\x33over").await.unwrap();
    assert!(matches!(open.next().await, Came::Text(text) if text == "ü"));
    let Came::Ping(ping) = open.next().await else {
        panic!("a ping")
    };
    open.pongs(&ping).await.unwrap();
    assert_eq!(hears(&mut theirs).await.unwrap(), (0xa, b"there?".to_vec()));
    let Came::Over(Some(why)) = open.next().await else {
        panic!("a close")
    };
    assert_eq!((why.code, why.reason.as_str()), (4403, "over"));
    let closes = async {
        let closed = hears(&mut theirs).await.unwrap();
        drop(theirs);
        closed
    };
    let ((), closed) = tokio::join!(open.leaves(), closes);
    assert_eq!(closed, (0x8, vec![0x03, 0xe8]));
    // What is past the bound of a frame ends it, by its head alone.
    let (mut open, mut theirs) = self::open();
    let head = [&[0x81, 127][..], &(1_u64 << 40).to_be_bytes()].concat();
    theirs.write_all(&head).await.unwrap();
    theirs.flush().await.unwrap();
    assert!(matches!(open.next().await, Came::Over(None)));
}

// ----- Who is there.

#[test]
fn whatever_connects_offers_the_post_quantum_exchange_first() {
    provide();
    let provider = CryptoProvider::get_default().expect("one is provided");
    assert_eq!(provider.kx_groups[0].name(), NamedGroup::X25519MLKEM768);
}

/// A home that shows a certificate of `name`'s, and who vouches for that one.
fn shows(name: &str) -> (TlsAcceptor, Arc<WebPkiServerVerifier>) {
    let made = rcgen::generate_simple_self_signed(vec![name.to_owned()]).unwrap();
    let certificate: CertificateDer<'static> = made.cert.der().clone();
    let key = PrivateKeyDer::try_from(made.signing_key.serialize_der()).unwrap();
    let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
    let tls = ServerConfig::builder_with_provider(provider.clone())
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(vec![certificate.clone()], key)
        .unwrap();
    let mut roots = RootCertStore::empty();
    roots.add(certificate).unwrap();
    let verifier = WebPkiServerVerifier::builder_with_provider(Arc::new(roots), provider);
    (TlsAcceptor::from(Arc::new(tls)), verifier.build().unwrap())
}

/// A system that trusts whom `vouches` says.
fn trusts(vouches: Arc<WebPkiServerVerifier>) -> Trust {
    Trust::by(move |_| Some(vouches.clone()))
}

#[tokio::test]
async fn a_home_over_tls_is_who_it_says_or_is_told_nothing() {
    let (tls, vouches) = shows("localhost");
    let house = House::opens(key(), Some(tls)).await;
    let way = way_to(&house.home, trusts(vouches));
    assert_eq!(directory_of(&way).await, Ok(Ok(directory())));
    assert!(Open::over(&way, Line::Device).await.is_ok());
    let before = house.asked().len();
    // Whom the system trusts did not vouch for it, or the system trusts nobody,
    // and the last one is another's.
    let (tls, vouches) = shows("elsewhere.example");
    let other = House::opens(key(), Some(tls)).await;
    for (home, trust) in [
        (&house.home, Trust::of_the_system()),
        (&house.home, Trust::by(|_| None)),
        (&other.home, trusts(vouches)),
    ] {
        let way = way_to(home, trust);
        assert_eq!(directory_of(&way).await, Err(Unmet::Untrusted));
        let opened = Open::over(&way, Line::Device).await;
        assert_eq!(opened.err(), Some(Unmet::Untrusted));
    }
    assert_eq!((house.asked().len(), other.asked().len()), (before, 0));
    // Where nobody speaks TLS, or nobody is, there is no certificate to trust.
    let plain = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = plain.local_addr().unwrap().port();
    tokio::spawn(async move {
        let mut stream = plain.accept().await.unwrap().0;
        let says = answer("400 Bad Request", "", "");
        stream.write_all(says.as_bytes()).await.unwrap();
    });
    for port in [port, 1] {
        let home = Home::parse(&format!("https://localhost:{port}")).unwrap();
        let way = way_to(&home, Trust::of_the_system());
        assert_eq!(directory_of(&way).await, Err(Unmet::Silent));
    }
}

/// A person whose home has a certificate of its own is told so, and goes on
/// there once their system trusts it: nothing is started again.
#[tokio::test(flavor = "multi_thread")]
async fn a_home_is_trusted_as_soon_as_the_system_does() {
    for is_known in [false, true] {
        let (tls, vouches) = shows("localhost");
        let house = House::opens(key(), Some(tls)).await;
        let trusted = Arc::new(Mutex::new(shows("elsewhere.example").1));
        let reads = trusted.clone();
        let app = App::opens_by(Trust::by(move |_| Some(held(&reads).clone())));
        let known = is_known.then(|| held(&house.device).known());
        app.goes_to(&house.home, known);
        let is_told = async {
            while note_of(&held(&app.homes), &house.home) != Some(Note::Untrusted {}) {
                sleep(Duration::from_millis(5)).await;
            }
        };
        timeout(WITHIN, is_told).await.unwrap();
        assert!(house.asked().is_empty());
        *held(&trusted) = vouches;
        house.until("the two agree", |it| it.agreed(1)).await;
    }
}

/// An address that leads nowhere holds up nothing, whichever is first.
#[tokio::test]
async fn a_place_is_reached_by_the_address_that_answers() {
    let at = |text: &str| text.parse::<SocketAddr>().unwrap();
    let (four, six) = (at("192.0.2.1:9"), at("[2001:db8::1]:9"));
    let other = at("192.0.2.2:9");
    assert_eq!(in_turn(vec![six, four, other]), [six, four, other]);
    assert_eq!(in_turn(vec![four, other, six]), [four, six, other]);
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let there = listener.local_addr().unwrap();
    for addresses in [vec![four, other, there], vec![there, four], vec![there]] {
        let began = Instant::now();
        let stream = first(addresses).await.unwrap();
        assert_eq!(stream.peer_addr().unwrap(), there);
        assert!(began.elapsed() < Duration::from_secs(5));
    }
    // A port that is held and not listened at, so that nobody else takes it.
    let held = tokio::net::TcpSocket::new_v4().unwrap();
    held.bind(at("127.0.0.1:0")).unwrap();
    let silent = held.local_addr().unwrap();
    assert!(first(vec![silent]).await.is_err());
    assert!(first(Vec::new()).await.is_err());
}

/// By what a home is reached that has this link.
fn by_link(link: &PlainLink) -> ByLink {
    let kept = json!({"v": 1, "homes": [{
        "account": FakeLog::new(1).account().to_string(), "name": "one",
        "home": link.home(), "home_key": link.home_key().to_string(),
        "link": link.as_str(), "tunnel": "1f".repeat(32), "own": peer().hex(),
    }]});
    let kept = Kept::read(kept.to_string().as_bytes()).unwrap();
    let account = FakeLog::new(1).account();
    let home = kept.homes_of(&account).next().unwrap();
    home.places.link.clone().unwrap()
}

impl House {
    fn by_link(&self) -> ByLink {
        by_link(self.link.as_ref().unwrap())
    }
}

/// What `cyfr-dial` says of a link that it goes by.
fn goes_by(home: &str) -> String {
    json!({"home": home, "own": peer().hex(), "server": "6b".repeat(32)}).to_string()
}

/// What stands for `cyfr-dial`: it leads to a house of this computer's, by the
/// pipe that the program has.
#[derive(Default)]
struct Gate {
    /// Where the house is, and the port it listens at.
    to: Mutex<(String, u16)>,
    /// What it says in the place of by which key the link is gone by.
    says: Mutex<Option<String>>,
    /// What it answers in the place of a connection.
    answers: Mutex<Option<StatusCode>>,
    /// What each was told, in order.
    told: Mutex<Vec<String>>,
    /// How many run, and the most that did at once.
    runs: Arc<AtomicU64>,
    most: AtomicU64,
    /// Raised when all of them are to end by themselves.
    ends: Option<watch::Sender<u64>>,
}

/// Counts one that runs, until it is let go of.
struct Counts(Arc<AtomicU64>);

impl Drop for Counts {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::SeqCst);
    }
}

#[derive(Clone)]
struct Spawns;

impl<F: Future<Output: Send> + Send + 'static> hyper::rt::Executor<F> for Spawns {
    fn execute(&self, runs: F) {
        tokio::spawn(runs);
    }
}

/// It is as the program is, for whoever shares it.
struct Shares(Arc<Gate>);

impl Starts for Shares {
    fn starts(&self) -> std::io::Result<Running> {
        let (pipe, other) = duplex(64 * 1024);
        let gate = self.0.clone();
        let before = gate.runs.fetch_add(1, Ordering::SeqCst);
        gate.most.fetch_max(before + 1, Ordering::SeqCst);
        let counts = Counts(gate.runs.clone());
        let (is_over, over) = tokio::sync::oneshot::channel::<()>();
        let mut ends = gate.ends.as_ref().map(watch::Sender::subscribe);
        tokio::spawn(async move {
            // The count goes first, and then it is over.
            let _its = (counts, is_over);
            let ended = async {
                match &mut ends {
                    Some(ends) => drop(ends.changed().await),
                    None => std::future::pending().await,
                }
            };
            tokio::select! {
                () = gate.carries(Box::new(other)) => {}
                () = ended => {}
            }
        });
        let (pipe, ends) = (Box::new(pipe), Box::pin(async { drop(over.await) }));
        Ok(Running { pipe, ends })
    }
}

impl Starts for Gate {
    fn starts(&self) -> std::io::Result<Running> {
        Err(std::io::ErrorKind::NotFound.into())
    }
}

impl Gate {
    fn to(house: &House) -> Arc<Self> {
        let home = house.home.as_str().to_owned();
        let port = home.rsplit(':').next().unwrap().parse().unwrap();
        Arc::new(Self {
            to: Mutex::new((home, port)),
            ends: Some(watch::Sender::new(0)),
            ..Self::default()
        })
    }

    async fn carries(&self, mut pipe: Stream) {
        let mut line = Vec::new();
        loop {
            match pipe.read_u8().await {
                Ok(b'\n') => break,
                Ok(byte) => line.push(byte),
                Err(_) => return,
            }
        }
        held(&self.told).push(String::from_utf8(line).unwrap());
        let (home, port) = held(&self.to).clone();
        let says = held(&self.says).clone();
        let says = says.unwrap_or_else(|| goes_by(&home)) + "\n";
        if pipe.write_all(says.as_bytes()).await.is_err() {
            return;
        }
        let at = home.trim_start_matches("http://").to_owned();
        let answers = *held(&self.answers);
        let service = hyper::service::service_fn(move |request: hyper::Request<_>| {
            assert_eq!(request.method(), Method::CONNECT);
            assert_eq!(request.uri().authority().unwrap().as_str(), at);
            async move {
                let mut response = hyper::Response::new(http::Whole::default());
                if let Some(status) = answers {
                    *response.status_mut() = status;
                    return Ok::<_, std::convert::Infallible>(response);
                }
                let mut stream = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
                tokio::spawn(async move {
                    let opened = hyper::upgrade::on(request).await.unwrap();
                    let mut opened = link::Through(opened);
                    let _ = tokio::io::copy_bidirectional(&mut opened, &mut stream).await;
                });
                Ok(response)
            }
        });
        let speaks = hyper::server::conn::http2::Builder::new(Spawns);
        let _ = speaks.serve_connection(http::Io(pipe), service).await;
    }

    fn is_running(&self) -> u64 {
        self.runs.load(Ordering::SeqCst)
    }

    async fn until_running(&self, many: u64) {
        let waits = async {
            while self.is_running() != many {
                sleep(Duration::from_millis(5)).await;
            }
        };
        let came = timeout(WITHIN, waits).await;
        assert!(came.is_ok(), "{} of them run", self.is_running());
    }
}

impl App {
    /// Goes to a home by its link.
    fn goes_through(&self, house: &House) {
        self.tell(Box::new(|homes, now| {
            let (home, by) = (&house.home, house.by_link());
            let known = Known {
                key: *by.link.home_key(),
                client: None,
            };
            let places = Places {
                link: Some(by),
                ..Places::default()
            };
            let enrolled = homes.enroll(home.clone(), places, "one", Some(known));
            enrolled.unwrap();
            homes.connect(home, None, now).unwrap()
        }));
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_home_is_gone_to_by_its_link_and_its_program_ends_with_it() {
    let house = House::behind_a_link(key()).await;
    let gate = Gate::to(&house);
    let app = App::opens_with(Trust::of_the_system(), Arc::new(Shares(gate.clone())));
    app.goes_through(&house);
    house.until("the two agree", |it| it.agreed(1)).await;
    let way = [
        "GET /login",
        "GET /device/websocket",
        "POST /auth/device/complete",
        "GET /sync",
    ];
    assert_eq!(house.lines(), way);
    // The home hears the name it has in the tunnel, and the program what it is
    // to be told and nothing else. One is enough for all of it.
    for asked in house.asked() {
        assert!(house.home.as_str().ends_with(asked.header("host").unwrap()));
    }
    let told: Json = serde_json::from_str(&held(&gate.told)[0]).unwrap();
    let link = house.link.as_ref().unwrap().as_str();
    let says = json!({"key": "1f".repeat(32), "link": link});
    assert_eq!(
        (told, held(&gate.told).len(), gate.is_running()),
        (says, 1, 1)
    );

    // A locked device has no session there, and no program that could open one.
    app.device(DeviceState::Locked);
    gate.until_running(0).await;
    assert!(held(&house.device).open.is_empty(), "the session is locked");
    app.device(DeviceState::Unlocked);
    house.until("the two agree again", |it| it.agreed(2)).await;
    gate.until_running(1).await;
    assert_eq!(held(&gate.told).len(), 2);

    // One that is unlocked at once again waits until the last has ended: by one
    // key no two are there.
    for times in 3..8 {
        app.device(DeviceState::Locked);
        app.device(DeviceState::Unlocked);
        house
            .until("they agree each time", |it| it.agreed(times))
            .await;
    }
    assert_eq!(gate.most.load(Ordering::SeqCst), 1);

    app.tell(Box::new(|homes, now| homes.remove(&house.home, now)));
    gate.until_running(0).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_program_that_ended_by_itself_is_started_again() {
    let house = House::behind_a_link(key()).await;
    let gate = Gate::to(&house);
    let app = App::opens_with(Trust::of_the_system(), Arc::new(Shares(gate.clone())));
    app.goes_through(&house);
    house.until("the two agree", |it| it.agreed(1)).await;
    gate.ends.as_ref().unwrap().send_modify(|it| *it += 1);
    house.until("they do again", |it| it.agreed(2)).await;
    assert_eq!(held(&house.session).1, 1, "the home kept the session");
    gate.until_running(1).await;
}

/// The way there by the gate, with no program around it.
fn through(house: &House, gate: &Arc<Gate>) -> Way {
    let starts = Arc::new(Shares(gate.clone()));
    let (turn, runtime) = (Turn::default(), Handle::current());
    let (home, by) = (&house.home, house.by_link());
    let whose = Whose::of(home, Some(&by));
    let dialer = Dialer::to(home, by, starts, turn, runtime).unwrap();
    let place = Place::through(home, dialer).unwrap();
    Way::to(
        (place, Some(whose)),
        Arc::new(Trust::of_the_system()),
        Handle::current(),
    )
}

#[tokio::test]
async fn who_is_not_met_by_a_link_is_told_by_why() {
    let house = House::behind_a_link(key()).await;
    for (status, why) in [
        (StatusCode::SERVICE_UNAVAILABLE, Unmet::Unrelayed),
        (StatusCode::GATEWAY_TIMEOUT, Unmet::Silent),
    ] {
        let gate = Gate::to(&house);
        *held(&gate.answers) = Some(status);
        let way = through(&house, &gate);
        assert_eq!(directory_of(&way).await, Err(why));
        assert_eq!(gate.is_running(), 1, "the next is asked of the same one");
        drop(way);
        gate.until_running(0).await;
    }
    // A program that leads elsewhere, or by another key than it did, is asked
    // for nothing.
    let by_another = goes_by(house.home.as_str()).replace("5e", "6e");
    for says in [
        goes_by("http://localhost:4000"),
        by_another,
        "{}".to_owned(),
    ] {
        let gate = Gate::to(&house);
        *held(&gate.says) = Some(says);
        let way = through(&house, &gate);
        assert_eq!(directory_of(&way).await, Err(Unmet::Silent));
        gate.until_running(0).await;
    }
    assert!(house.asked().is_empty());
}

/// A home refuses a device that it does not list at its link whatever it asks, for
/// as long as their tunnel stands. That is no other home's answer: it says as little
/// as the silence after it, on a new connection and on one that was kept. Whoever
/// answers by the link and is another is told from it as at any address, and so is
/// whoever forbids it for another reason or for none.
#[tokio::test]
async fn a_home_that_lists_a_device_no_longer_is_silent_by_its_link() {
    let house = House::behind_a_link(key()).await;
    let way = through(&house, &Gate::to(&house));
    way.knows(held(&house.device).home_key());
    let refused = || answer("403 Forbidden", "", r#"{"reason":"link_refused"}"#);
    assert_eq!(directory_of(&way).await, Ok(Ok(directory())));
    let began = held(&house.began).len();
    house.says_next(Says::Bytes(refused()));
    assert_eq!(directory_of(&way).await, Err(Unmet::Silent));
    house.says_next(Says::Bytes(answer("403 Forbidden", "", "Forbidden\n")));
    assert_eq!(directory_of(&way).await, Ok(Err(Unnamed::Missing)));
    assert_eq!(held(&house.began).len(), began, "by the one that was kept");

    for (said, why) in [
        (refused(), Unmet::Silent),
        (answer("403 Forbidden", "", "Forbidden\n"), Unmet::NoHome),
        (
            answer("403 Forbidden", "", r#"{"reason":"in_a_frame"}"#),
            Unmet::NoHome,
        ),
        (
            answer("404 Not Found", "", r#"{"reason":"link_refused"}"#),
            Unmet::NoHome,
        ),
        (answer("421 Misdirected Request", "", "{}"), Unmet::NoHome),
        (answer("200 OK", "", "{}"), Unmet::NoHome),
    ] {
        let asked = house.asked().len();
        way.begins_anew();
        held(&house.shows).push_back(said.clone());
        assert_eq!(directory_of(&way).await, Err(why), "{said}");
        held(&house.shows).push_back(said.clone());
        let opened = Open::over(&way, Line::Device).await;
        assert_eq!(opened.err(), Some(why), "{said}");
        assert_eq!(house.asked().len(), asked, "{said}");
    }
    way.knows(held(&House::opens(key(), None).await.device).home_key());
    assert_eq!(directory_of(&way).await, Err(Unmet::Another));
}

#[tokio::test]
async fn by_which_key_a_link_is_gone_by_is_the_programs_to_say() {
    let house = House::behind_a_link(key()).await;
    let gate = Gate::to(&house);
    let (starts, ByLink { link, key, .. }) = (Shares(gate.clone()), house.by_link());
    assert_eq!(leads(&starts, &link, &key).await, Ok(peer()));
    for (says, why) in [
        (r#"{"refused":"newer"}"#, Unled::Newer),
        (r#"{"refused":"link"}"#, Unled::Broken),
        (r#"{"refused":"relay"}"#, Unled::Relay),
        (r#"{"refused":"key"}"#, Unled::NotStarted),
        (&*goes_by("http://localhost:4000"), Unled::NotStarted),
        ("usage: cyfr-dial", Unled::NotStarted),
        (&*"x".repeat(5_000), Unled::NotStarted),
    ] {
        *held(&gate.says) = Some(says.to_owned());
        assert_eq!(leads(&starts, &link, &key).await, Err(why), "{says}");
    }
    gate.until_running(0).await;
    assert!(house.asked().is_empty(), "nobody is gone to for that");
}

/// Whether the system has a process of this number, by this name.
#[cfg(unix)]
fn is_listed(number: &str, name: &str) -> bool {
    let lists = std::process::Command::new("ps")
        .args(["-p", number])
        .output();
    let listed = String::from_utf8(lists.unwrap().stdout).unwrap();
    listed.contains(name)
}

/// Says by which key its link is gone by, and nothing any more.
#[derive(Default)]
struct Hangs(Arc<AtomicU64>, AtomicU64);

fn linked() -> PlainLink {
    FakeHome::by_link("linked", 4_000, key()).1
}

impl Starts for Hangs {
    fn starts(&self) -> std::io::Result<Running> {
        let (pipe, mut other) = duplex(64 * 1024);
        self.1.fetch_add(1, Ordering::SeqCst);
        self.0.fetch_add(1, Ordering::SeqCst);
        let counts = Counts(self.0.clone());
        let ends = async move {
            let says = goes_by(&linked().home()) + "\n";
            other.write_all(says.as_bytes()).await.unwrap();
            // It has its pipe open, and is ended.
            std::future::pending::<()>().await;
        };
        let hangs = tokio::spawn(ends);
        let ends = async move {
            hangs.abort();
            drop(counts);
        };
        Ok(Running {
            pipe: Box::new(pipe),
            ends: Box::pin(ends),
        })
    }
}

#[tokio::test(start_paused = true)]
async fn a_program_that_hangs_is_ended_and_begun_anew() {
    let (starts, link) = (Arc::new(Hangs::default()), linked());
    let dialer = Dialer::to(
        &Home::parse(&link.home()).unwrap(),
        by_link(&link),
        starts.clone(),
        Turn::default(),
        Handle::current(),
    )
    .unwrap();
    let count = |it: &AtomicU64| it.load(Ordering::SeqCst);
    // Whoever asks gives up before it is missed, and nobody asks it again.
    let asked = timeout(Duration::from_secs(12), dialer.dials()).await;
    assert!(asked.is_err());
    assert_eq!((count(&starts.0), count(&starts.1)), (1, 1));
    sleep(Duration::from_secs(40)).await;
    assert_eq!((count(&starts.0), count(&starts.1)), (0, 1));
    assert!(dialer.dials().await.is_err());
    assert_eq!((count(&starts.0), count(&starts.1)), (1, 2));
}

/// The process itself, by programs that every such system has.
#[cfg(unix)]
#[tokio::test]
async fn a_process_is_started_bare_and_ends_with_its_pipe() {
    static STARTED: AtomicU64 = AtomicU64::new(0);
    fn notes(number: u32) -> std::io::Result<()> {
        STARTED.store(number.into(), Ordering::SeqCst);
        Ok(())
    }
    let by = |program: &str| Dial {
        program: program.into(),
        ties: notes,
    };
    // It says back what it is told, which is no answer to that.
    let ByLink { link, key, .. } = by_link(&linked());
    let came = leads(&by("/bin/cat"), &link, &key).await;
    assert_eq!(came, Err(Unled::NotStarted));
    let ended = STARTED.load(Ordering::SeqCst).to_string();
    assert!(!is_listed(&ended, "cat"));

    // It is told of its environment what it needs, and of no argument.
    let mut running = by("/usr/bin/env").starts().unwrap();
    let mut said = String::new();
    running.pipe.read_to_string(&mut said).await.unwrap();
    let is_proxy = |it: &str| it.to_ascii_lowercase().contains("_proxy=");
    assert!(said.lines().all(is_proxy), "{said}");

    let none = leads(&by("/nowhere/cyfr-dial"), &link, &key).await;
    assert_eq!(none, Err(Unled::NotStarted));
    // One that the system would find on its path is not looked for there.
    STARTED.store(0, Ordering::SeqCst);
    for name in ["env", "./env", ""] {
        assert!(by(name).starts().is_err(), "{name}");
    }
    assert_eq!(STARTED.load(Ordering::SeqCst), 0);
}

#[cfg(unix)]
#[tokio::test]
async fn a_process_has_its_time_to_end_and_no_more() {
    // A shell does what its first line says.
    let shell = Dial {
        program: "/bin/sh".into(),
        ties: |_| Ok(()),
    };
    let left = std::env::temp_dir().join(format!("prism-net-left-{}", std::process::id()));
    let leaves = format!(
        "while read -r it; do :; done; /bin/sleep 0.3; echo left > '{}'\n",
        left.display()
    );
    let Running { mut pipe, ends } = shell.starts().unwrap();
    pipe.write_all(leaves.as_bytes()).await.unwrap();
    drop(pipe);
    ends.await;
    let did = std::fs::read_to_string(&left);
    assert_eq!(did.unwrap(), "left\n", "it ends by itself");
    std::fs::remove_file(left).unwrap();

    // One that stays is made to end.
    let Running { mut pipe, ends } = shell.starts().unwrap();
    let stays = b"echo $$; exec /bin/sleep 60\n";
    pipe.write_all(stays).await.unwrap();
    let mut number = String::new();
    while !number.ends_with('\n') {
        number.push(pipe.read_u8().await.unwrap().into());
    }
    drop(pipe);
    timeout(WITHIN, ends).await.unwrap();
    assert!(!is_listed(number.trim(), "sleep"));
}

#[test]
fn a_place_in_the_clear_is_this_computer_or_none() {
    let place = |home: &str| Place::of(&Home::parse(home).unwrap(), false);
    for home in [
        "https://alice.example",
        "https://alice.example:8443",
        "http://localhost:4000",
        "http://127.0.0.1:4000",
        "http://alice.localhost:4000",
    ] {
        let place = place(home).unwrap();
        assert_eq!(place.origin, home);
        assert_eq!(home.split_once("://").unwrap().1, place.authority);
        assert_eq!(place.is_secure(), home.starts_with("https"));
    }
    for home in [
        "http://alice.example",
        "http://10.0.0.1:4000",
        "http://localhost.example",
        // A home's by its link, which is not on this computer.
        "http://h-hm66mhqsq43xng7g77b4uinxcp.localhost:4000",
    ] {
        assert!(place(home).is_none(), "{home}");
    }
}

/// Nobody is there for a way that the home alone told, where its person's own
/// leads to this computer as well as to any other.
#[tokio::test(flavor = "multi_thread")]
async fn a_way_that_a_home_told_is_not_gone_to_on_this_computer() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let home = Home::parse(&format!("https://127.0.0.1:{port}")).unwrap();
    let app = App::opens();
    let network = app.network.get().unwrap();
    for (is_told, comes) in [(true, false), (false, true)] {
        let route = Route::Address {
            home: home.clone(),
            is_told,
        };
        network.through(&home, &route);
        let way = held(&network.0.homes)[home.as_str()].way.clone();
        let dials = timeout(Duration::from_millis(500), way.place.dials(None));
        let (came, _) = tokio::join!(
            timeout(Duration::from_millis(500), listener.accept()),
            dials
        );
        assert_eq!(came.is_ok(), comes, "told: {is_told}");
    }
}

/// By another way nothing goes on that was open, and where none leads there
/// nothing is left of the one before.
#[tokio::test(flavor = "multi_thread")]
async fn another_way_has_nothing_of_the_one_before() {
    let app = App::opens();
    let network = app.network.get().unwrap();
    let name = Home::parse("https://alice.example").unwrap();
    let to = |home: &str, is_told| Route::Address {
        home: Home::parse(home).unwrap(),
        is_told,
    };
    let way = || {
        held(&network.0.homes)
            .get(name.as_str())
            .map(|it| it.way.clone())
    };
    let first = to("https://alice.example", false);
    network.through(&name, &first);
    let before = way().unwrap();
    network.through(&name, &first);
    assert!(Arc::ptr_eq(&before, &way().unwrap()), "the same goes on");
    let others = [
        to("https://one.example", false),
        to("https://one.example", true),
    ];
    for other in others {
        let before = way().unwrap();
        network.through(&name, &other);
        let now = way().unwrap();
        assert!(!Arc::ptr_eq(&before, &now) && now.place.is_by(&other));
    }
    network.through(&name, &to("http://alice.example", false));
    assert!(way().is_none());
}

/// A home has nobody sent to this computer, to what its cable alone leads to, or
/// to a cloud's own machine, by whichever name it tells. A name may lead into
/// somebody's own house.
#[test]
fn a_name_that_a_home_told_leads_to_no_place_of_this_computers() {
    for (address, goes_there) in [
        ("93.184.215.14", true),
        ("192.168.1.10", true),
        ("2606:2800:21f::1", true),
        ("127.0.0.1", false),
        ("::1", false),
        ("0.0.0.0", false),
        ("169.254.169.254", false),
        ("fe80::1", false),
        ("::ffff:127.0.0.1", false),
    ] {
        assert_eq!(
            is_gone_to(address.parse().unwrap()),
            goes_there,
            "{address}"
        );
    }
}

// ----- The account service.

/// What the account service answers, in its order.
async fn serves(service: &House, answers: &[(&str, String)]) {
    for (status, body) in answers {
        service.says_next(Says::Bytes(answer(status, "", body)));
    }
}

#[tokio::test]
async fn an_accounts_log_is_read_whole_with_its_name() {
    let house = House::opens(key(), None).await;
    let below = Address::parse(&format!("{}/accounts", house.home.as_str())).unwrap();
    let service = Service {
        way: house.way(),
        directory: below,
    };
    let log = FakeLog::new(1);
    let (account, entries) = (log.account(), log.values());
    let last = prism_host::prima::identity::Entry::read(entries.last().unwrap()).unwrap();
    let (head, length) = (last.hash().to_string(), entries.len());
    let page = |from: u64, entries: &[json::Value], next: Json| {
        let entries: Vec<Json> = entries
            .iter()
            .map(|it| serde_json::from_str(&json::write(it)).unwrap())
            .collect();
        let page = json!({"identifier": account.to_string(), "from": from,
            "entries": entries, "next": next, "head": head, "length": length});
        ("200 OK", page.to_string())
    };
    let named = json!({"protocol": "cyfr-handle/v1", "registry": "localhost",
        "directory": directory().as_str(), "identifier": account.to_string(), "handle": "alice"});
    let nameless = json!({"errors": [{"code": "HANDLE_NOT_FOUND", "message": "none"}]});
    let (one, two) = (
        page(0, &entries[..1], 0.into()),
        page(1, &entries[1..], Json::Null),
    );
    let whole = page(0, &entries, Json::Null);
    let read = |handle| Some((entries.clone(), handle));
    let alice = Called::Held("alice".to_owned());
    let name = ("200 OK", named.to_string());
    let gone = r#"{"error":"gone"}"#.to_owned();
    for (answers, came) in [
        (vec![one.clone(), two, name.clone()], read(alice)),
        (
            vec![whole.clone(), ("404 Not Found", nameless.to_string())],
            read(Called::Nothing),
        ),
        // A page that somebody else says is not there is no word of the directory's.
        (vec![("404 Not Found", "{}".to_owned())], None),
        // What is no registry's word is none of its name, and the log is there.
        (
            vec![whole.clone(), ("404 Not Found", "<html>".to_owned())],
            read(Called::Unread),
        ),
        (
            vec![whole.clone(), ("503 Service Unavailable", String::new())],
            read(Called::Unread),
        ),
        // A log that was cut: it says that there is more of it.
        (vec![page(0, &entries[..1], Json::Null)], None),
        // A page of another place, and one after it that is lost.
        (vec![page(1, &entries, Json::Null)], None),
        (
            vec![one, ("500 Internal Server Error", String::new())],
            None,
        ),
        (vec![("302 Found", String::new())], None),
        (vec![("410 Gone", "<html>".to_owned())], None),
    ] {
        serves(&house, &answers).await;
        let read = match service.reads(&account).await {
            Directory::Answered { log, handle } => Some((log, handle)),
            Directory::Closed | Directory::Unknown | Directory::Unreachable => None,
        };
        assert_eq!(read, came, "{answers:?}");
        assert!(held(&house.says).is_empty());
    }
    serves(&house, &[("410 Gone", gone)]).await;
    assert!(matches!(service.reads(&account).await, Directory::Closed));
    let none = r#"{"error":"not_found"}"#.to_owned();
    serves(&house, &[("404 Not Found", none)]).await;
    assert!(matches!(service.reads(&account).await, Directory::Unknown));
    // Each was asked where it is, by nobody that says who they are.
    let asked = house.asked();
    let at = format!("GET /accounts/directory/v1/{account}?after=");
    assert_eq!(asked[0].line, format!("{at}-1"));
    assert_eq!(asked[1].line, format!("{at}0"));
    assert_eq!(
        asked[2].line,
        format!("GET /v1/identities/{account}/handle")
    );
    for asked in asked {
        assert!(asked.header("cookie").is_none() && asked.header("origin").is_none());
    }
}
