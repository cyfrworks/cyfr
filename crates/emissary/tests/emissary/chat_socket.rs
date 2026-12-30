// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A socket to a chat platform: over a connection of the home's own to an
//! address the platform made, and over the teller's where a token goes in it.

use prima::StandingId;
use prima::b64;
use prima::chat::{
    Base, BridgeCx, BridgeError, Came, ChatBridge, Delivered, InboundSink, Need, Outbound,
    Platform, Pushed, RawPush, SocketRequest, Transport,
};
use prima::dest::Method;
use prima::task::BoxFuture;
use prima::teller::{Answer, Envelope, Flow, Frame, Job, Template};
use sanctum::testing::{FakeCustody, stop};
use serde_json::json;
use sha1::{Digest as _, Sha1};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _, DuplexStream};
use tokio::sync::mpsc;
use tokio::time::timeout;

use crate::support::{House, WITHIN};

const BOT: &str = "ent_01a09fee-045b-770b-b745-a62792bb8798";
const OPENER: &str = "ent_01a09fee-045b-770b-b745-a62792bb8801";

/// Opens the one socket it is told to, says back whatever comes over it, and
/// tells the test of each thing.
struct Sockets {
    platform: Platform,
    request: SocketRequest,
    came: mpsc::UnboundedSender<Result<Came, BridgeError>>,
}

impl ChatBridge for Sockets {
    fn platform(&self) -> Platform {
        self.platform
    }

    fn transport(&self) -> Transport {
        Transport::Socket
    }

    fn needs(&self) -> Vec<Need> {
        Vec::new()
    }

    fn run<'a>(
        &'a self,
        cx: &'a BridgeCx,
        _sink: InboundSink,
    ) -> BoxFuture<'a, Result<(), BridgeError>> {
        Box::pin(async move {
            let opened = cx.open(self.request.clone()).await;
            let mut socket = opened.inspect_err(|why| drop(self.came.send(Err(*why))))?;
            if matches!(self.request, SocketRequest::WithToken { .. }) {
                socket.say("before".to_owned()).await?;
                socket.identifies().await?;
            }
            loop {
                let came = socket.next().await;
                self.came.send(came.clone()).unwrap();
                match came? {
                    Came::Text(text) => socket.say(format!("heard {text}")).await?,
                    Came::Beat => {}
                    Came::Closed(_) => return Err(BridgeError::Unavailable),
                }
            }
        })
    }

    fn parse_push(&self, _raw: &RawPush) -> Result<Vec<Pushed>, BridgeError> {
        Err(BridgeError::Malformed)
    }

    fn send<'a>(
        &'a self,
        _cx: &'a BridgeCx,
        _out: Outbound,
    ) -> BoxFuture<'a, Result<Delivered, BridgeError>> {
        Box::pin(async { Err(BridgeError::Malformed) })
    }
}

/// A house whose bridge opens `request`, once a chat waits to be paired.
struct Opens {
    house: House,
    cookie: String,
    /// What a chat is paired with there.
    pairing: serde_json::Value,
    channel: StandingId,
    came: mpsc::UnboundedReceiver<Result<Came, BridgeError>>,
}

impl Opens {
    async fn new(
        platform: Platform,
        request: SocketRequest,
        script: impl FnOnce(FakeCustody) -> FakeCustody,
    ) -> Self {
        let (reports, came) = mpsc::unbounded_channel();
        let bridge = Sockets {
            platform,
            request,
            came: reports,
        };
        let sealed = || {
            Ok(Answer::Sealed {
                envelope: Envelope("sealed-by-the-teller".to_owned()),
            })
        };
        let custody = FakeCustody::default().answers(sealed()).answers(sealed());
        let house = House::with(script(custody), vec![Box::new(bridge)]);
        let cookie = house.alice().await;
        for entry in [BOT, OPENER] {
            let args = json!({
                "entry": entry, "revision": 1, "name": entry, "kind": "chat",
                "destination": {
                    "hosts": ["slack.test", "slack.com"], "scheme": "https", "port": 443,
                    "methods": ["GET", "POST"], "paths": [],
                },
                "placement": "authorization: Bearer {}", "disclosable": false,
                "sealed": {
                    "kid": "intake-1", "enc": "e".repeat(87), "ciphertext": "c".repeat(40),
                },
            });
            house.signed(&cookie, "vault.put", &args).await;
        }
        let mut args = json!({ "platform": platform.word(), "bot": BOT });
        if platform == Platform::Slack {
            args["opened_with"] = OPENER.into();
        }
        let emissary = house.emissary.clone();
        tokio::spawn(async move { emissary.run_chat().await });
        let mut opens = Self {
            house,
            cookie,
            pairing: args,
            channel: StandingId::mint(1, [9; 10]),
            came,
        };
        opens.pairs().await;
        opens
    }

    /// Asks for a pairing, which ends the one that waited before it.
    async fn pairs(&mut self) {
        let (cookie, args) = (&self.cookie, &self.pairing);
        let paired = self.house.signed(cookie, "channel.pair", args).await;
        let channel = paired["unpaired"]["channel"].as_str().unwrap();
        self.channel = StandingId::parse(channel).unwrap();
    }

    async fn came(&mut self) -> Result<Came, BridgeError> {
        let came = timeout(WITHIN, self.came.recv()).await;
        came.expect("something comes").unwrap()
    }
}

fn alone(url: &str) -> SocketRequest {
    SocketRequest::Alone {
        url: url.to_owned(),
        near: Base::parse("https://slack.test/".to_owned()).unwrap(),
    }
}

fn accept_of(key: &str) -> String {
    let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
    b64::encode(&Sha1::digest(format!("{key}{guid}")))
}

/// The head of the request that asks for a socket, as whoever is dialed
/// reads it.
async fn asked(stream: &mut DuplexStream) -> String {
    let mut head = Vec::new();
    while !head.ends_with(b"\r\n\r\n") {
        head.push(timeout(WITHIN, stream.read_u8()).await.unwrap().unwrap());
    }
    String::from_utf8(head).unwrap()
}

fn key_in(head: &str) -> &str {
    let key = head
        .lines()
        .find_map(|line| line.strip_prefix("sec-websocket-key: "));
    key.unwrap_or_else(|| panic!("{head}"))
}

/// A frame of a server's, no longer than its head's first two bytes say.
fn frame(first: u8, payload: &[u8]) -> Vec<u8> {
    [&[first, payload.len().try_into().unwrap()], payload].concat()
}

/// The next frame of the home's: its first byte, and what is in it.
async fn heard(stream: &mut DuplexStream) -> (u8, Vec<u8>) {
    let read = async {
        let first = stream.read_u8().await?;
        let length = stream.read_u8().await?;
        assert!(length & 0x80 != 0, "a client masks all it sends");
        let mut mask = [0; 4];
        stream.read_exact(&mut mask).await?;
        let mut payload = vec![0; usize::from(length & 0x7f)];
        stream.read_exact(&mut payload).await?;
        for (byte, mask) in payload.iter_mut().zip(mask.iter().cycle()) {
            *byte ^= mask;
        }
        Ok::<_, std::io::Error>((first, payload))
    };
    timeout(WITHIN, read).await.unwrap().unwrap()
}

/// The address says who is dialed and what they are asked. It is dialed where
/// the home's own rule found it, with no token anywhere, and closed as soon
/// as its channel has ended.
#[tokio::test]
async fn a_socket_goes_to_the_address_the_platform_made() {
    let url = "wss://wss-primary.slack.test/link/?ticket=t-1&app_id=2";
    let mut opens = Opens::new(Platform::Slack, alone(url), |custody| custody).await;
    let (host, address, mut stream) = opens.house.dialed.next().await;
    assert_eq!(host, "wss-primary.slack.test");
    assert_eq!(address.to_string(), "192.0.2.7:443");
    let head = asked(&mut stream).await;
    let mut lines = head.trim_end().lines();
    assert_eq!(
        lines.next(),
        Some("GET /link/?ticket=t-1&app_id=2 HTTP/1.1")
    );
    let names: std::collections::BTreeSet<_> =
        lines.map(|line| line.split(": ").next().unwrap()).collect();
    let own = [
        "connection",
        "host",
        "sec-websocket-key",
        "sec-websocket-version",
        "upgrade",
    ];
    assert_eq!(names, own.into(), "{head}");
    assert!(head.contains("host: wss-primary.slack.test\r\n"), "{head}");
    // What comes with the answer is no less heard than what comes after.
    let switches = format!(
        "HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nconnection: Upgrade\r\n\
         sec-websocket-accept: {}\r\n\r\n",
        accept_of(key_in(&head))
    );
    let early = [switches.as_bytes(), &frame(0x81, b"early")].concat();
    stream.write_all(&early).await.unwrap();
    assert_eq!(opens.came().await, Ok(Came::Text("early".to_owned())));
    assert_eq!(heard(&mut stream).await, (0x81, b"heard early".to_vec()));
    // A ping is answered, and is nothing of the bridge's.
    stream.write_all(&frame(0x89, b"there?")).await.unwrap();
    assert_eq!(heard(&mut stream).await, (0x8a, b"there?".to_vec()));
    stream.write_all(&frame(0x81, b"again")).await.unwrap();
    assert_eq!(opens.came().await, Ok(Came::Text("again".to_owned())));
    assert_eq!(heard(&mut stream).await, (0x81, b"heard again".to_vec()));

    // No teller was asked anything of it.
    let jobs = opens.house.custody.asked();
    assert!(
        !jobs
            .iter()
            .any(|(job, _)| matches!(job, Job::Socket { .. }))
    );
    stop(&opens.house.sanctum, opens.channel, true).await;
    let mut rest = Vec::new();
    let ends = timeout(WITHIN, stream.read_to_end(&mut rest)).await;
    ends.expect("it is closed").unwrap();
}

/// A socket is held by the right of the channel it was opened by. When that
/// ends it is closed, though the bot has another: that opens its own.
#[tokio::test]
async fn a_socket_ends_with_the_channel_that_opened_it() {
    let url = "wss://wss.slack.test/link/";
    let mut opens = Opens::new(Platform::Slack, alone(url), |custody| custody).await;
    let (_, _, mut first) = opens.house.dialed.next().await;
    let head = asked(&mut first).await;
    let switches = format!(
        "HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nconnection: Upgrade\r\n\
         sec-websocket-accept: {}\r\n\r\n",
        accept_of(key_in(&head))
    );
    let greets = [switches.as_bytes(), &frame(0x81, b"hello")].concat();
    first.write_all(&greets).await.unwrap();
    assert_eq!(opens.came().await, Ok(Came::Text("hello".to_owned())));
    assert_eq!(heard(&mut first).await, (0x81, b"heard hello".to_vec()));

    opens.pairs().await;
    let mut rest = Vec::new();
    let ends = timeout(WITHIN, first.read_to_end(&mut rest)).await;
    ends.expect("it is closed").unwrap();
    let (host, _, mut second) = opens.house.dialed.next().await;
    assert_eq!(host, "wss.slack.test");
    asked(&mut second).await;
}

/// An address that is not the platform's own is dialed by nobody, and not
/// even looked up.
#[tokio::test]
async fn no_other_address_is_dialed() {
    let url = "wss://slack.test.evil.example/link/";
    let mut opens = Opens::new(Platform::Slack, alone(url), |custody| custody).await;
    assert_eq!(opens.came().await, Err(BridgeError::Malformed));
    assert!(opens.house.dialed.is_quiet().await);
    assert!(opens.house.pinned.asked().is_empty());
}

/// Nobody is followed to where they say.
#[tokio::test]
async fn a_platform_that_sends_elsewhere_is_not_followed() {
    let url = "wss://wss.slack.test/link/";
    let mut opens = Opens::new(Platform::Slack, alone(url), |custody| custody).await;
    let (_, _, mut stream) = opens.house.dialed.next().await;
    asked(&mut stream).await;
    let elsewhere = "HTTP/1.1 302 Found\r\nlocation: wss://wss.slack.test/x\r\n\
                     content-length: 0\r\n\r\n";
    stream.write_all(elsewhere.as_bytes()).await.unwrap();
    assert_eq!(opens.came().await, Err(BridgeError::Unavailable));
    assert!(opens.house.dialed.is_quiet().await);
}

/// A socket a token goes in is the teller's to open. What the home says of it
/// is where, and in which words the token's place is.
#[tokio::test]
async fn a_token_goes_in_by_the_teller_alone_and_where_the_bridge_says() {
    let request = SocketRequest::WithToken {
        url: "wss://slack.test/?v=10&encoding=json".to_owned(),
        message: Template::parse(r#"{"op":2,"d":{"token":"{}"}}"#).unwrap(),
    };
    let opened = |job: &Job| {
        let Job::Socket { head, .. } = job else {
            panic!("a socket is asked for")
        };
        let of = |name: &str| {
            let mut named = head.headers.iter().filter(|(given, _)| given == name);
            named.next().map(|(_, value)| value.clone())
        };
        let accept = accept_of(&of("sec-websocket-key").unwrap());
        Answer::Head {
            status: 101,
            // The teller keeps what frames a request to itself, `upgrade` too.
            headers: vec![("sec-websocket-accept".to_owned(), accept)],
        }
    };
    // A message in two pieces, cut where nobody would.
    let hello = frame(0x81, b"hello");
    let pieces = vec![hello[..3].to_vec(), hello[3..].to_vec()];
    let script = |custody: FakeCustody| custody.goes_by(opened, pieces);
    let mut opens = Opens::new(Platform::Discord, request, script).await;
    assert_eq!(opens.came().await, Ok(Came::Text("hello".to_owned())));
    let jobs = opens.house.custody.asked();
    let sockets = jobs.iter().filter_map(|(job, _)| match job {
        Job::Socket {
            head,
            address,
            message,
            binding,
            ..
        } => Some((head, address, message, binding)),
        _ => None,
    });
    let [(head, address, message, binding)] = sockets.collect::<Vec<_>>()[..] else {
        panic!("{jobs:?}")
    };
    assert_eq!(head.method, Method::Get);
    assert_eq!(head.url, "https://slack.test/?v=10&encoding=json");
    let names: Vec<_> = head.headers.iter().map(|(name, _)| &**name).collect();
    assert_eq!(names, ["sec-websocket-key", "sec-websocket-version"]);
    assert_eq!(address.to_string(), "192.0.2.7:443");
    assert_eq!(message.halves(), (r#"{"op":2,"d":{"token":""#, r#""}}"#));
    assert_eq!(binding.entry.to_string(), BOT);
    assert!(opens.house.dialed.is_quiet().await, "the home dials nobody");

    // The platform has hung up by now, and what was said is all there.
    assert_eq!(opens.came().await, Ok(Came::Closed(None)));
    let said: Vec<_> = opens.house.custody.heard();
    let at = |wanted: &dyn Fn(&Frame) -> bool| said.iter().position(wanted);
    let injected = at(&|it| *it == Flow::Inject.into()).expect("the token goes in");
    let first = at(&|it| matches!(it, Frame::Data(_))).expect("something is said");
    assert!(injected < first, "nothing goes before the token");
    let Frame::Data(first) = &said[first] else {
        unreachable!()
    };
    assert_eq!(first.len(), frame(0x81, b"before").len() + 4, "it waited");
}
