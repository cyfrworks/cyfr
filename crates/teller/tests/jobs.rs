// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whole jobs: a home at one end of a real socket and, where one is asked,
//! an upstream of the test's own at the end of a real TLS connection.

#![expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]

#[path = "jobs/canary.rs"]
mod canary;
#[path = "jobs/disclosing.rs"]
mod disclosing;
#[path = "jobs/ending.rs"]
mod ending;
#[path = "jobs/exchange.rs"]
mod exchange;
#[path = "jobs/lagging.rs"]
mod lagging;
#[path = "jobs/rules.rs"]
mod rules;
#[path = "jobs/socket.rs"]
mod socket;
mod support;
#[path = "jobs/verify.rs"]
mod verify;
#[path = "jobs/vouching.rs"]
mod vouching;

use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use prima::placement::Placement;
use prima::teller::{
    Answer, Binding, Control, CredentialKind, End, Envelope, Exchange, FRAME_HEAD_BYTES, Flow,
    Frame, FrameKind, Held, IntakeKey, Job, MAX_DATA_BYTES, MAX_FRAME_BYTES, Opening, Owed, Sealed,
    TellerRefusal, VERSION,
};
use prima::{Activation, Generation, HomeId, Mark};
use tokio::io::{AsyncRead, AsyncReadExt as _, AsyncWrite, AsyncWriteExt as _};
use tokio::net::{TcpListener, UnixStream};
use tokio::sync::oneshot;
use tokio_rustls::TlsAcceptor;

use support::{
    Authority, Locus, Scratch, binding, binding_of, bot, home, opening, seal_as_a_browser, send_job,
};
use teller::testkit::Handed;

const KEY: &str = "sk-canary/0123+456789";
const TOKEN: &str = "123456:AA-canary_token";
const OPENAI: &str = "https://api.openai.com/v1/chat/completions";

/// Runs a test, which ends well before this does.
fn run(test: impl Future<Output = ()>) {
    run_within(Duration::from_secs(30), test);
}

/// Runs a test that moves the clock itself.
fn run_within(within: Duration, test: impl Future<Output = ()>) {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(async {
            tokio::time::timeout(within, test)
                .await
                .expect("the test ends");
        });
}

/// The home's end of one connection.
struct Client {
    stream: UnixStream,
    exchange: Exchange,
    owed: Owed,
    /// The payload of every frame it was sent, one after another.
    heard: Vec<u8>,
    /// Where that is kept once this connection is over.
    all: Kept,
}

/// What each connection was sent, of those that are over.
type Kept = Arc<Mutex<Vec<Vec<u8>>>>;

impl Drop for Client {
    fn drop(&mut self) {
        let heard = std::mem::take(&mut self.heard);
        self.all.lock().unwrap().push(heard);
    }
}

/// How a job ended, as the home has it.
#[derive(Debug, PartialEq, Eq)]
enum Heard {
    Whole,
    /// Before any of the request went out.
    Refused(TellerRefusal),
    /// Once some of it may have.
    GivenUp(TellerRefusal),
    /// The connection ended without a last word.
    Cut,
}

struct Reply {
    head: Option<(u16, Vec<(String, String)>)>,
    body: Vec<u8>,
    end: Heard,
}

impl Client {
    /// The next frame, which is a control frame.
    async fn hear_word(&mut self) -> Control {
        match self.hear().await {
            Some(Frame::Control(control)) => *control,
            other => panic!("{other:?}"),
        }
    }

    /// What the teller refuses the job for, whatever it said before, and
    /// whether some of a request may have gone out by then.
    async fn hear_refusal(&mut self) -> (TellerRefusal, bool) {
        loop {
            match self.hear().await {
                Some(Frame::Control(control)) => {
                    if let Control::Answer(Answer::Refused { why, sent }) = *control {
                        return (why, sent);
                    }
                }
                Some(Frame::Data(_)) => {}
                None => panic!("no refusal"),
            }
        }
    }

    /// Everything until the other body is whole, as far as `hear` goes.
    async fn hear_rest(&mut self) -> Vec<u8> {
        let mut body = Vec::new();
        while !self.exchange.done() {
            match self.hear().await {
                Some(Frame::Data(bytes)) => {
                    body.extend(&bytes);
                    if let Some(ack) = self.owed.take(bytes.len()) {
                        self.say(ack).await;
                    }
                }
                Some(Frame::Control(_)) => {}
                None => panic!("the connection ended first"),
            }
        }
        body
    }

    async fn say(&mut self, frame: impl Into<Frame>) {
        let frame = frame.into();
        self.exchange.pass(End::Home, &frame).unwrap();
        self.stream
            .write_all(&frame.write().unwrap())
            .await
            .unwrap();
    }

    async fn hear(&mut self) -> Option<Frame> {
        let mut head = [0; FRAME_HEAD_BYTES];
        self.stream.read_exact(&mut head).await.ok()?;
        let (kind, length) = FrameKind::read(head).unwrap();
        let mut payload = vec![0; length];
        self.stream.read_exact(&mut payload).await.ok()?;
        self.heard.extend(&payload);
        let frame = Frame::read(kind, payload).unwrap();
        self.exchange.pass(End::Teller, &frame).unwrap();
        Some(frame)
    }

    /// Sends `body` as there is room for it and takes the answer whole.
    async fn send(&mut self, mut body: &[u8]) -> Reply {
        let mut reply = Reply {
            head: None,
            body: Vec::new(),
            end: Heard::Cut,
        };
        let mut ended = false;
        loop {
            while !ended && !self.exchange.done() {
                let (next, rest) = body.split_at(body.len().min(MAX_DATA_BYTES));
                if next.is_empty() {
                    self.say(Flow::End).await;
                    ended = true;
                } else if self.exchange.room(End::Home) >= next.len() {
                    self.say(Frame::Data(next.to_vec())).await;
                    body = rest;
                } else {
                    break;
                }
            }
            match self.hear().await {
                None => return reply,
                Some(Frame::Data(bytes)) => {
                    reply.body.extend(&bytes);
                    if let Some(ack) = self.owed.take(bytes.len()) {
                        self.say(ack).await;
                    }
                }
                Some(Frame::Control(control)) => match *control {
                    Control::Answer(Answer::Head { status, headers }) => {
                        reply.head = Some((status, headers));
                    }
                    Control::Answer(Answer::Refused { why, sent }) => {
                        reply.end = if sent {
                            Heard::GivenUp(why)
                        } else {
                            Heard::Refused(why)
                        };
                        return reply;
                    }
                    Control::Flow(Flow::End) => {
                        reply.end = Heard::Whole;
                        return reply;
                    }
                    Control::Flow(Flow::Ack { .. }) => {}
                    other => panic!("{other:?}"),
                },
            }
        }
    }
}

/// Where the teller of `scratch` reads who its home's Loci are: no file of its
/// own, but one a test keeps beside those.
fn loci_of(scratch: &Scratch) -> PathBuf {
    scratch.path().join("locus.json")
}

/// A teller of the test's own, which trusts one authority.
struct Rig {
    scratch: Scratch,
    /// The home's Locus.
    locus: Locus,
    teller: Handed,
    heard: Kept,
}

impl Rig {
    fn new(upstream: Option<SocketAddr>, trusts: &Authority) -> Self {
        Self::of(Scratch::new(), upstream, trusts)
    }

    /// The teller of what `scratch` holds.
    fn of(scratch: Scratch, upstream: Option<SocketAddr>, trusts: &Authority) -> Self {
        let policy = serde_json::json!({ "certificate_roots": [trusts.pem()] });
        std::fs::write(scratch.path().join("policy.json"), policy.to_string()).unwrap();
        let (locus, loci) = (Locus::new(1), loci_of(&scratch));
        if !loci.exists() {
            std::fs::write(&loci, locus.public()).unwrap();
        }
        let teller = Handed::open(scratch.path(), Some(&loci), upstream).unwrap();
        Self {
            scratch,
            locus,
            teller,
            heard: Kept::default(),
        }
    }

    /// Another process of the same folder's, as a supervisor starts one.
    async fn started_again(self) -> Self {
        let Self {
            scratch,
            locus,
            teller,
            heard,
        } = self;
        let loci = loci_of(&scratch);
        drop(teller);
        // The folder is held until the last connection has ended.
        loop {
            if let Ok(teller) = Handed::open(scratch.path(), Some(&loci), None) {
                return Self {
                    scratch,
                    locus,
                    teller,
                    heard,
                };
            }
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
    }

    fn connect(&self) -> Client {
        let (stream, theirs) = UnixStream::pair().unwrap();
        let teller = self.teller.clone();
        tokio::spawn(async move { teller.serve(theirs).await });
        Client {
            stream,
            exchange: Exchange::new(),
            owed: Owed::default(),
            heard: Vec::new(),
            all: self.heard.clone(),
        }
    }

    async fn ask(&self, job: Job) -> Answer {
        let mut client = self.connect();
        client.say(job).await;
        match client.hear_word().await {
            Control::Answer(answer) => answer,
            other => panic!("{other:?}"),
        }
    }

    async fn open(&self, generation: u64) -> IntakeKey {
        match self.ask(hello(home(), Some(generation))).await {
            Answer::Hello { v, intake, .. } if v == VERSION => intake,
            other => panic!("{other:?}"),
        }
    }

    async fn seal(&self, binding: &Binding, sealed: Sealed) -> Answer {
        self.ask(Job::Seal {
            generation: opening(1),
            binding: Box::new(binding.clone()),
            sealed,
        })
        .await
    }

    /// The same, as a job names it.
    async fn hold(&self, binding: &Binding, document: &str) -> Held {
        Held {
            binding: Box::new(binding.clone()),
            envelope: self.keep(binding, document).await,
        }
    }

    /// Opens the home and puts a secret in its keeping: an account, as its
    /// provider granted it, and anything else as its person typed it.
    async fn keep(&self, binding: &Binding, document: &str) -> Envelope {
        let intake = self.open(1).await;
        if binding.kind == CredentialKind::Oauth {
            return self.teller.granted(binding, document);
        }
        let sealed = seal_as_a_browser(&intake, binding, document.as_bytes());
        match self.seal(binding, sealed).await {
            Answer::Sealed { envelope } => envelope,
            other => panic!("{other:?}"),
        }
    }

    /// A job that sends OpenAI's key where it may go.
    async fn job(&self) -> Job {
        let envelope = self
            .keep(&binding(), &format!("{{\"value\":\"{KEY}\"}}"))
            .await;
        with(send_job(OPENAI, &[("x-note", "mine")]), |job| {
            job.envelope = envelope;
        })
    }

    /// Sends `job` with `body`, whose length it says.
    async fn send(&self, job: Job, body: &[u8]) -> Reply {
        let job = with(job, |job| job.limits.request_bytes = body.len() as u64);
        self.send_as_it_says(job, body).await
    }

    async fn send_as_it_says(&self, job: Job, body: &[u8]) -> Reply {
        let mut client = self.connect();
        client.say(job).await;
        client.send(body).await
    }
}

/// The parts of a `send` a test changes.
struct Parts {
    generation: Generation,
    binding: Box<Binding>,
    envelope: Envelope,
    url: String,
    headers: Vec<(String, String)>,
    address: SocketAddr,
    limits: prima::teller::SendLimits,
}

type Change = fn(&mut Parts);

fn with(job: Job, change: impl FnOnce(&mut Parts)) -> Job {
    let Job::Send {
        generation,
        binding,
        envelope,
        mut head,
        address,
        limits,
    } = job
    else {
        panic!("not a send");
    };
    let mut parts = Parts {
        generation,
        binding,
        envelope,
        url: head.url,
        headers: head.headers,
        address,
        limits,
    };
    change(&mut parts);
    head.url = parts.url;
    head.headers = parts.headers;
    Job::Send {
        generation: parts.generation,
        binding: parts.binding,
        envelope: parts.envelope,
        head,
        address: parts.address,
        limits: parts.limits,
    }
}

fn hello(home: HomeId, generation: Option<u64>) -> Job {
    greeting(
        home,
        generation.map(|generation| Mark::of(opening(generation))),
    )
}

fn greeting(home: HomeId, mark: Option<Mark>) -> Job {
    Job::Hello {
        v: VERSION.to_owned(),
        home,
        opening: mark.map(|mark| Opening {
            activation: Activation::mint(1, [0; 10]),
            generation: mark.generation,
            authority_rev: mark.authority_rev,
        }),
    }
}

trait Stream: AsyncRead + AsyncWrite + Unpin + Send {}
impl<S: AsyncRead + AsyncWrite + Unpin + Send> Stream for S {}

/// Where an upstream is, how many connected to it, and what the first one
/// came to.
struct Upstream<T> {
    address: SocketAddr,
    connected: Arc<AtomicUsize>,
    did: oneshot::Receiver<T>,
}

/// An upstream that is each host `name` spells and does `answer` with each connection.
async fn upstream<T, F>(
    authority: &Authority,
    name: &str,
    answer: impl Fn(Box<dyn Stream>) -> F + Send + 'static,
) -> Upstream<T>
where
    T: Send + 'static,
    F: Future<Output = T> + Send + 'static,
{
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let acceptor = TlsAcceptor::from(Arc::new(authority.server(name)));
    let connected = Arc::new(AtomicUsize::new(0));
    let (tell, did) = oneshot::channel();
    let counted = connected.clone();
    tokio::spawn(async move {
        let mut tell = Some(tell);
        while let Ok((stream, _)) = listener.accept().await {
            counted.fetch_add(1, Ordering::Relaxed);
            if let Ok(stream) = acceptor.accept(stream).await {
                let done = answer(Box::new(stream)).await;
                if let Some(tell) = tell.take() {
                    let _ = tell.send(done);
                }
            } else {
                // Whoever waits to hear of the first is told that it is gone.
                tell = None;
            }
        }
    });
    Upstream {
        address,
        connected,
        did,
    }
}

/// A request as it came: its head, and its body with its framing undone.
struct Request {
    head: String,
    body: Vec<u8>,
}

async fn line(stream: &mut (impl Stream + ?Sized)) -> String {
    let mut line = Vec::new();
    while !line.ends_with(b"\r\n") {
        line.push(stream.read_u8().await.unwrap());
    }
    String::from_utf8(line).unwrap()
}

async fn request(stream: &mut (impl Stream + ?Sized)) -> Request {
    let mut head = String::new();
    while !head.ends_with("\r\n\r\n") {
        head.push_str(&line(stream).await);
    }
    let length = head
        .lines()
        .find_map(|line| line.strip_prefix("content-length: "))
        .map(|length| length.parse().unwrap());
    let mut body = vec![0; length.unwrap_or(0)];
    stream.read_exact(&mut body).await.unwrap();
    while head.contains("transfer-encoding: chunked\r\n") {
        let length = usize::from_str_radix(line(stream).await.trim_end(), 16).unwrap();
        let mut chunk = vec![0; length + 2];
        stream.read_exact(&mut chunk).await.unwrap();
        body.extend(&chunk[..length]);
        if length == 0 {
            break;
        }
    }
    Request { head, body }
}

/// An upstream that answers every request `text` and says what it was.
async fn answering(authority: &Authority, name: &str, text: &str) -> Upstream<Request> {
    let text = text.to_owned();
    upstream(authority, name, move |mut stream| {
        let text = text.clone();
        async move {
            let request = request(&mut *stream).await;
            stream.write_all(text.as_bytes()).await.unwrap();
            stream.shutdown().await.unwrap();
            request
        }
    })
    .await
}

const OK: &str = "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok";

#[test]
fn a_key_goes_out_in_its_header_and_never_comes_back() {
    run(async {
        let authority = Authority::new();
        let server = upstream(&authority, "api.openai.com", |mut stream| async move {
            let request = request(&mut *stream).await;
            let head = format!(
                "HTTP/1.1 201 Created\r\nx-echo: Bearer {KEY}\r\nx-{}: 1\r\n\
                 content-type: text/plain\r\ntransfer-encoding: chunked\r\n\r\n",
                prima::testkit::hex(KEY.as_bytes())
            );
            stream.write_all(head.as_bytes()).await.unwrap();
            // The key, in two pieces and in base64.
            let encoded = prima::b64::encode(KEY.as_bytes());
            for piece in ["you sent ", &KEY[..7], &KEY[7..], " or ", &encoded, "."] {
                let chunk = format!("{:x}\r\n{piece}\r\n", piece.len());
                stream.write_all(chunk.as_bytes()).await.unwrap();
                stream.flush().await.unwrap();
            }
            stream.write_all(b"0\r\n\r\n").await.unwrap();
            request
        })
        .await;
        let rig = Rig::new(Some(server.address), &authority);
        let reply = rig.send(rig.job().await, b"{\"model\":\"m\"}").await;

        assert_eq!(reply.end, Heard::Whole);
        let (status, headers) = reply.head.unwrap();
        assert_eq!(status, 201);
        // Neither the header the key was in the name of, nor the one that
        // framed the body.
        let header = |name: &str, value: &str| (name.to_owned(), value.to_owned());
        assert_eq!(
            headers,
            [
                header("x-echo", "Bearer [REDACTED]"),
                header("content-type", "text/plain")
            ]
        );
        assert_eq!(reply.body, b"you sent [REDACTED] or [REDACTED].");

        let sent = server.did.await.unwrap();
        assert!(
            sent.head
                .starts_with("POST /v1/chat/completions HTTP/1.1\r\n")
        );
        for line in [
            &format!("authorization: Bearer {KEY}"),
            "host: api.openai.com",
            "x-note: mine",
            "accept-encoding: identity",
            "content-length: 13",
        ] {
            assert!(sent.head.contains(&format!("\r\n{line}\r\n")), "{line}");
        }
        assert_eq!(sent.body, b"{\"model\":\"m\"}");
    });
}

/// A key whose own text runs into its hexadecimal: `abc6` and then
/// `61626336`, sharing the `6`. In the head and in the body all that either
/// covers is one mask, and no piece of the key or of its hexadecimal stands
/// beside it.
#[test]
fn a_key_that_overlaps_its_own_encoding_is_masked_alike_in_the_head_and_the_body() {
    run(async {
        let authority = Authority::new();
        let said = "abc61626336";
        let text = format!(
            "HTTP/1.1 200 OK\r\nx-echo: {said}\r\ncontent-length: {}\r\n\r\n{said}",
            said.len()
        );
        let server = answering(&authority, "api.openai.com", &text).await;
        let rig = Rig::new(Some(server.address), &authority);
        let envelope = rig.keep(&binding(), "{\"value\":\"abc6\"}").await;
        let job = with(send_job(OPENAI, &[]), |job| job.envelope = envelope);
        let reply = rig.send(job, b"{}").await;
        assert_eq!(reply.end, Heard::Whole);
        let (_, headers) = reply.head.unwrap();
        assert_eq!(headers, [("x-echo".to_owned(), "[REDACTED]".to_owned())]);
        assert_eq!(reply.body, b"[REDACTED]");
    });
}

#[test]
fn a_bot_token_goes_out_in_the_path() {
    run(async {
        let authority = Authority::new();
        let said = format!("no /bot{TOKEN}/x");
        let text = format!(
            "HTTP/1.1 404 Not Found\r\ncontent-length: {}\r\n\r\n{said}",
            said.len()
        );
        let server = answering(&authority, "api.telegram.org", &text).await;
        let rig = Rig::new(Some(server.address), &authority);
        let envelope = rig
            .keep(&bot(), &format!("{{\"value\":\"{TOKEN}\"}}"))
            .await;
        let job = with(
            send_job("https://api.telegram.org/sendMessage", &[]),
            |job| {
                *job.binding = bot();
                job.envelope = envelope;
            },
        );
        let reply = rig.send(job, b"{}").await;
        assert_eq!(reply.end, Heard::Whole);
        assert_eq!(reply.body, b"no /bot[REDACTED]/x");
        let sent = server.did.await.unwrap();
        let first = format!("POST /bot{TOKEN}/sendMessage HTTP/1.1\r\n");
        assert!(sent.head.starts_with(&first), "{}", sent.head);
    });
}

/// The home is told of a head as long as a frame may be, in that frame, and
/// what framed the body is not of it. One that is longer cannot be told.
#[test]
fn a_head_is_told_that_is_as_long_as_a_frame() {
    run(async {
        let head = |length: usize| Answer::Head {
            status: 200,
            headers: vec![("x-long".to_owned(), "a".repeat(length))],
        };
        let of_none = Frame::from(head(0)).write().unwrap().len() - FRAME_HEAD_BYTES;
        let most = MAX_FRAME_BYTES - of_none;
        for (length, is_told) in [(35_000, true), (most, true), (most + 1, false)] {
            let authority = Authority::new();
            let long = "a".repeat(length);
            let text = format!(
                "HTTP/1.1 200 OK\r\nx-long: {long}\r\nconnection: close\r\n\
                 keep-alive: timeout=5, max=1000\r\ntransfer-encoding: chunked\r\n\r\n\
                 2\r\nok\r\n0\r\n\r\n"
            );
            let server = answering(&authority, "api.openai.com", &text).await;
            let rig = Rig::new(Some(server.address), &authority);
            let reply = rig.send(rig.job().await, b"{}").await;
            if is_told {
                assert_eq!(reply.end, Heard::Whole, "{length}");
                let Answer::Head { status, headers } = head(length) else {
                    unreachable!()
                };
                assert!(reply.head == Some((status, headers)), "{length}");
                assert_eq!(reply.body, b"ok");
            } else {
                assert_eq!(reply.end, Heard::GivenUp(TellerRefusal::TooLarge));
                assert_eq!(reply.head, None);
            }
        }
    });
}

/// None of these reaches the upstream.
#[test]
fn what_is_refused_is_never_sent() {
    run(async {
        let authority = Authority::new();
        let server = answering(&authority, "api.openai.com", OK).await;
        let rig = Rig::new(Some(server.address), &authority);
        let job = rig.job().await;
        // One that is sealed for what a path begins with, and one for no place.
        let mut nowhere = Vec::new();
        for placement in [Some(Placement::declared("/bot{}")), None] {
            let binding = Binding {
                placement,
                ..binding()
            };
            nowhere.push(rig.hold(&binding, "{\"value\":\"sk-1\"}").await);
        }
        rig.open(3).await;
        let job = with(job, |job| job.generation = opening(3));

        let cases: [(TellerRefusal, Change); 9] = [
            (TellerRefusal::StaleGeneration, |job| {
                job.generation = opening(2);
            }),
            (TellerRefusal::OtherHome, |job| {
                job.binding.home = HomeId::parse("ponmlkjihgfedcba").unwrap();
            }),
            (TellerRefusal::BindingMismatch, |job| {
                job.binding.revision = 2;
            }),
            (TellerRefusal::BindingMismatch, |job| {
                job.binding.destination.hosts =
                    vec![prima::dest::HostPattern::parse("evil.example").unwrap()];
                job.url = "https://evil.example/v1".to_owned();
            }),
            (TellerRefusal::BindingMismatch, |job| {
                job.envelope.0.replace_range(0..2, "BA");
            }),
            (TellerRefusal::DestinationMismatch, |job| {
                job.url = "https://api.openai.com/v2".to_owned();
            }),
            (TellerRefusal::AddressRefused, |job| {
                job.address = "169.254.169.254:443".parse().unwrap();
            }),
            // Said in a place the service would show it in.
            (TellerRefusal::BindingMismatch, |job| {
                job.binding.placement = Some(Placement::declared("x-note: {}"));
            }),
            (TellerRefusal::BindingMismatch, |job| {
                job.binding.placement = Some(Placement::declared("?note={}"));
            }),
        ];
        for (at, (why, change)) in cases.into_iter().enumerate() {
            let reply = rig.send(with(job.clone(), change), b"body").await;
            assert_eq!(reply.end, Heard::Refused(why), "case {at}");
            assert!(reply.head.is_none() && reply.body.is_empty());
        }
        // No key is placed in a path, and none that was sealed for no place in
        // any.
        for held in nowhere {
            let job = with(job.clone(), |job| {
                job.binding = held.binding;
                job.envelope = held.envelope;
            });
            let end = rig.send(job, b"body").await.end;
            assert_eq!(end, Heard::Refused(TellerRefusal::KindRefused));
        }
        // Longer than it says it is, by the first of it.
        let short = with(job.clone(), |job| job.limits.request_bytes = 3);
        let reply = rig.send_as_it_says(short, b"body").await;
        assert_eq!(reply.end, Heard::Refused(TellerRefusal::TooLarge));
        assert_eq!(server.connected.load(Ordering::Relaxed), 0);
        assert_eq!(rig.send(job, b"body").await.end, Heard::Whole);
        assert_eq!(server.connected.load(Ordering::Relaxed), 1);
    });
}

#[test]
fn only_a_secret_sealed_for_this_binding_is_kept() {
    run(async {
        let rig = Rig::new(None, &Authority::new());
        let intake = rig.open(1).await;
        let sealed = |document: &str| seal_as_a_browser(&intake, &binding(), document.as_bytes());
        let refused = |why| Answer::Refused { why, sent: false };

        let good = sealed("{\"value\":\"sk-1\"}");
        assert!(matches!(
            rig.seal(&binding(), good.clone()).await,
            Answer::Sealed { .. }
        ));
        let mut wider = binding();
        wider.destination.paths = vec![];
        assert_eq!(
            rig.seal(&wider, good).await,
            refused(TellerRefusal::BindingMismatch)
        );
        for document in ["{\"other\":\"1\"}", "sk-1", "{\"value\":\"\"}"] {
            assert_eq!(
                rig.seal(&binding(), sealed(document)).await,
                refused(TellerRefusal::KindRefused),
                "{document}"
            );
        }
        // A field's name is a bundle's own to choose.
        let bundle = binding_of(CredentialKind::Bundle, "api.example.com", true);
        let sealed = seal_as_a_browser(&intake, &bundle, b"{\"code_verifier\":\"sample\"}");
        let answer = rig.seal(&bundle, sealed).await;
        assert!(matches!(answer, Answer::Sealed { .. }), "{answer:?}");
        // An account is what the teller redeemed, whoever says which.
        for (kind, document) in [
            (CredentialKind::Oauth, "{\"access_token\":\"a\"}"),
            (
                CredentialKind::Oauth,
                "{\"access_token\":\"a\",\"refresh_token\":\"b\"}",
            ),
        ] {
            let mut account = binding_of(kind, "www.example.com", false);
            for oauth in [account.oauth.clone(), None] {
                account.oauth = oauth;
                let sealed = seal_as_a_browser(&intake, &account, document.as_bytes());
                assert_eq!(
                    rig.seal(&account, sealed).await,
                    refused(TellerRefusal::KindRefused),
                    "{document}"
                );
            }
        }
        // A verifier is the teller's own to draw.
        let client = binding_of(CredentialKind::OauthClient, "oauth2.example.com", false);
        for (document, is_kept) in [
            ("{\"client_secret\":\"s\"}", true),
            ("{\"code_verifier\":\"s\"}", false),
        ] {
            let sealed = seal_as_a_browser(&intake, &client, document.as_bytes());
            let answer = rig.seal(&client, sealed).await;
            assert_eq!(
                matches!(answer, Answer::Sealed { .. }),
                is_kept,
                "{document}"
            );
        }
    });
}

#[test]
fn a_greeting_raises_the_floor_and_a_probe_does_not() {
    run(async {
        let rig = Rig::new(None, &Authority::new());
        let floor = async |mark| match rig.ask(greeting(home(), mark)).await {
            Answer::Hello { floor, .. } => Ok(floor),
            Answer::Refused { why, sent: false } => Err(why),
            other => panic!("{other:?}"),
        };
        assert!(!rig.teller.is_warm());
        assert_eq!(floor(None).await, Ok(None));
        assert!(rig.teller.is_warm());
        assert!(!rig.scratch.path().join("floor").exists());
        let at = |generation, authority_rev| Mark {
            generation: opening(generation),
            authority_rev,
        };
        assert_eq!(floor(Some(at(7, 0))).await, Ok(None));
        assert_eq!(floor(None).await, Ok(Some(at(7, 0))));
        let stale = floor(Some(at(6, 9))).await;
        assert_eq!(stale, Err(TellerRefusal::StaleGeneration));
        // An opening says it again after each reduction, and what it says is on
        // the disk before it is answered.
        assert_eq!(floor(Some(at(7, 4))).await, Ok(Some(at(7, 0))));
        let kept = std::fs::read_to_string(rig.scratch.path().join("floor")).unwrap();
        assert!(
            kept.ends_with(r#""generation":7,"authority_rev":4}"#),
            "{kept}"
        );
        assert_eq!(floor(Some(at(7, 3))).await, Ok(Some(at(7, 4))));
        assert_eq!(floor(Some(at(8, 0))).await, Ok(Some(at(7, 4))));
        assert_eq!(floor(None).await, Ok(Some(at(8, 4))));
    });
}

#[test]
fn a_server_that_is_not_the_host_gets_nothing() {
    run(async {
        // Another host's certificate, and one nobody vouches for.
        for (name, trusted) in [("evil.example", true), ("api.openai.com", false)] {
            let authority = Authority::new();
            let server = answering(&authority, name, OK).await;
            let trusts = if trusted { authority } else { Authority::new() };
            let rig = Rig::new(Some(server.address), &trusts);
            let reply = rig.send(rig.job().await, b"").await;
            assert_eq!(
                reply.end,
                Heard::Refused(TellerRefusal::TlsFailed),
                "{name}"
            );
        }
        let closed = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = closed.local_addr().unwrap();
        drop(closed);
        let rig = Rig::new(Some(address), &Authority::new());
        let reply = rig.send(rig.job().await, b"").await;
        assert_eq!(reply.end, Heard::Refused(TellerRefusal::ConnectFailed));
    });
}

#[test]
fn a_redirect_is_an_answer_and_is_not_followed() {
    run(async {
        let authority = Authority::new();
        let text = "HTTP/1.1 307 Temporary Redirect\r\n\
                    location: https://evil.example/\r\ncontent-length: 0\r\n\r\n";
        let server = answering(&authority, "api.openai.com", text).await;
        let rig = Rig::new(Some(server.address), &authority);
        let reply = rig.send(rig.job().await, b"").await;
        assert_eq!(reply.end, Heard::Whole);
        let (status, headers) = reply.head.unwrap();
        assert_eq!(status, 307);
        assert_eq!(headers[0].1, "https://evil.example/");
        assert_eq!(server.connected.load(Ordering::Relaxed), 1);
    });
}

#[test]
fn an_upgrade_nobody_asked_for_ends_the_answer() {
    run(async {
        let authority = Authority::new();
        let text = "HTTP/1.1 101 Switching Protocols\r\n\
                    connection: upgrade\r\nupgrade: x\r\n\r\nraw bytes";
        let server = answering(&authority, "api.openai.com", text).await;
        let rig = Rig::new(Some(server.address), &authority);
        let reply = rig.send(rig.job().await, b"").await;
        assert_eq!(reply.end, Heard::Whole);
        assert_eq!((reply.head.unwrap().0, reply.body.len()), (101, 0));
    });
}

#[test]
fn an_encoded_answer_is_refused() {
    run(async {
        for header in ["content-encoding: gzip", "transfer-encoding: gzip, chunked"] {
            let authority = Authority::new();
            let text = format!("HTTP/1.1 200 OK\r\n{header}\r\n\r\n0\r\n\r\n");
            let server = answering(&authority, "api.openai.com", &text).await;
            let rig = Rig::new(Some(server.address), &authority);
            let reply = rig.send(rig.job().await, b"").await;
            assert_eq!(reply.end, Heard::GivenUp(TellerRefusal::Unmaskable));
            assert!(reply.head.is_none(), "{header}");
        }
    });
}

/// An upstream that shows the credential in slices, none of which has it: they
/// are not passed on, asked for or not, and are not asked for.
#[test]
fn an_answer_in_parts_is_refused() {
    run(async {
        let (first, second) = KEY.split_at(KEY.len() / 2);
        for (head, slice) in [
            ("206 Partial Content\r\ncontent-range: bytes 0-9/20", first),
            ("206 Partial Content\r\nx-any: 1", second),
            ("200 OK\r\nContent-Range: bytes 10-19/20", second),
            (
                "101 Switching Protocols\r\nconnection: upgrade\r\n\
                 upgrade: websocket\r\ncontent-range: bytes 0-9/20",
                first,
            ),
        ] {
            let authority = Authority::new();
            let length = slice.len();
            let text = format!("HTTP/1.1 {head}\r\ncontent-length: {length}\r\n\r\n{slice}");
            let server = answering(&authority, "api.openai.com", &text).await;
            let rig = Rig::new(Some(server.address), &authority);
            let job = rig.job().await;
            let reply = rig.send(job.clone(), b"").await;
            assert_eq!(reply.end, Heard::GivenUp(TellerRefusal::Unmaskable));
            assert!(reply.head.is_none() && reply.body.is_empty(), "{head}");
            for name in ["Range", "if-range", "request-range"] {
                let part = with(job.clone(), |job| {
                    job.headers = vec![(name.to_owned(), "bytes=0-9".to_owned())];
                });
                let end = rig.send(part, b"").await.end;
                assert_eq!(end, Heard::Refused(TellerRefusal::HeaderRefused), "{name}");
            }
            assert_eq!(server.connected.load(Ordering::Relaxed), 1);
        }
    });
}

/// Longer than either side may have in flight, both ways at once: the
/// upstream answers each piece as it takes it.
#[test]
fn long_bodies_cross_whole_in_both_directions() {
    run(async {
        let authority = Authority::new();
        const LENGTH: usize = 5_000_000;
        let server = upstream(&authority, "api.openai.com", |stream| async move {
            let (mut from, mut to) = tokio::io::split(stream);
            let mut head = Vec::new();
            while !head.ends_with(b"\r\n\r\n") {
                head.push(from.read_u8().await.unwrap());
            }
            let answer = format!("HTTP/1.1 200 OK\r\ncontent-length: {LENGTH}\r\n\r\n");
            to.write_all(answer.as_bytes()).await.unwrap();
            let mut left = LENGTH;
            let mut piece = vec![0; 100_000];
            while left > 0 {
                let read = from.read(&mut piece).await.unwrap();
                assert!((1..=left).contains(&read));
                to.write_all(&piece[..read]).await.unwrap();
                to.flush().await.unwrap();
                left -= read;
            }
            String::from_utf8(head).unwrap()
        })
        .await;
        let rig = Rig::new(Some(server.address), &authority);
        let body: Vec<u8> = (0..LENGTH).map(|at| (at % 251) as u8).collect();
        let reply = rig.send(rig.job().await, &body).await;
        assert_eq!(reply.end, Heard::Whole);
        assert!(reply.body == body);
        // It was told how long that is before most of it was there.
        let head = server.did.await.unwrap();
        assert!(
            head.contains(&format!("\r\ncontent-length: {LENGTH}\r\n")),
            "{head}"
        );
    });
}

#[test]
fn a_limit_ends_an_answer_where_it_is_met() {
    run(async {
        let authority = Authority::new();
        let text = "HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\n12345";
        let server = answering(&authority, "api.openai.com", text).await;
        let rig = Rig::new(Some(server.address), &authority);
        let job = rig.job().await;
        let limited = with(job.clone(), |job| job.limits.response_bytes = 4);
        let reply = rig.send(limited, b"").await;
        assert_eq!(reply.end, Heard::GivenUp(TellerRefusal::TooLarge));
        let exact = with(job, |job| job.limits.response_bytes = 5);
        assert_eq!(rig.send(exact, b"").await.end, Heard::Whole);
    });
}

#[test]
fn an_upstream_that_never_ends_is_ended_by_the_clock() {
    run(async {
        let authority = Authority::new();
        let server = upstream(&authority, "api.openai.com", |mut stream| async move {
            request(&mut *stream).await;
            // Until the teller hangs up.
            stream.read_u8().await.is_err()
        })
        .await;
        let rig = Rig::new(Some(server.address), &authority);
        let job = with(rig.job().await, |job| job.limits.timeout_ms = 300);
        let reply = rig.send(job, b"").await;
        assert_eq!(reply.end, Heard::GivenUp(TellerRefusal::Timeout));
        assert!(server.did.await.unwrap());
    });
}

/// The clock runs out before the request goes out: while its body is
/// waited for, and while a server takes its time to say who it is.
#[test]
fn a_request_the_clock_ends_before_it_goes_out_was_not_sent() {
    run(async {
        let silent = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = silent.local_addr().unwrap();
        let rig = Rig::new(Some(address), &Authority::new());
        let job = with(rig.job().await, |job| job.limits.timeout_ms = 200);
        let mut client = rig.connect();
        client.say(job.clone()).await;
        assert_eq!(client.hear_refusal().await, (TellerRefusal::Timeout, false));
        let reply = rig.send(job, b"x").await;
        assert_eq!(reply.end, Heard::Refused(TellerRefusal::Timeout));
        silent.accept().await.unwrap();
    });
}

/// Past what it may span with some of it on its way already.
#[test]
fn a_request_that_grows_too_large_as_it_goes_out_may_have_been_sent() {
    run(async {
        let authority = Authority::new();
        let server = upstream(&authority, "api.openai.com", |mut stream| async move {
            // Until the teller hangs up.
            while stream.read_u8().await.is_ok() {}
        })
        .await;
        let rig = Rig::new(Some(server.address), &authority);
        let most = 3 * 1024 * 1024;
        let job = with(rig.job().await, |job| job.limits.request_bytes = most);
        let body = vec![b'x'; 4 * 1024 * 1024];
        let reply = rig.send_as_it_says(job, &body).await;
        assert_eq!(reply.end, Heard::GivenUp(TellerRefusal::TooLarge));
        server.did.await.unwrap();
    });
}

/// One that ends before it is as long as its job said is no request: the
/// upstream never has all of it, and the home is told nothing.
#[test]
fn a_request_that_ends_too_soon_is_hung_up_on() {
    run(async {
        let authority = Authority::new();
        let server = upstream(&authority, "api.openai.com", |mut stream| async move {
            let mut came = Vec::new();
            // Until the teller hangs up.
            let _ = stream.read_to_end(&mut came).await;
            came
        })
        .await;
        let rig = Rig::new(Some(server.address), &authority);
        let job = with(rig.job().await, |job| job.limits.request_bytes = 5);
        let reply = rig.send_as_it_says(job, b"body").await;
        assert_eq!(reply.end, Heard::Cut);
        // It is reset, and an upstream may lose by that what it had not read.
        let came = String::from_utf8(server.did.await.unwrap_or_default()).unwrap();
        assert!(
            came.is_empty() || came.contains("\r\ncontent-length: 5\r\n"),
            "{came}"
        );
    });
}

/// The home is told nothing it could take for an answer, or for a request
/// that was never made.
#[test]
fn an_upstream_that_breaks_off_leaves_no_answer() {
    run(async {
        for (text, head) in [
            ("", false),
            ("HTTP/1.1 200 OK\r\ncontent-length: 9\r\n\r\nhalf", true),
        ] {
            let authority = Authority::new();
            let server = answering(&authority, "api.openai.com", text).await;
            let rig = Rig::new(Some(server.address), &authority);
            let reply = rig.send(rig.job().await, b"x").await;
            assert_eq!(reply.end, Heard::Cut, "{text:?}");
            assert_eq!(reply.head.is_some(), head, "{text:?}");
        }
    });
}

#[test]
fn a_home_that_leaves_takes_its_request_with_it() {
    run(async {
        let authority = Authority::new();
        let (tell, asked) = oneshot::channel();
        let tell = std::sync::Mutex::new(Some(tell));
        let server = upstream(&authority, "api.openai.com", move |mut stream| {
            let tell = tell.lock().unwrap().take();
            async move {
                request(&mut *stream).await;
                let _ = tell.unwrap().send(());
                stream.read_u8().await.is_err()
            }
        })
        .await;
        let rig = Rig::new(Some(server.address), &authority);
        let job = rig.job().await;
        let mut client = rig.connect();
        client.say(job).await;
        client.say(Flow::End).await;
        asked.await.unwrap();
        drop(client);
        assert!(server.did.await.unwrap());
    });
}

/// The home was opened again before the first of a request's body had come.
#[test]
fn a_request_of_an_opening_that_ended_is_not_sent() {
    run(async {
        let authority = Authority::new();
        let server = upstream(&authority, "api.openai.com", |mut stream| async move {
            stream.read_u8().await.is_err()
        })
        .await;
        let rig = Rig::new(Some(server.address), &authority);
        let job = with(rig.job().await, |job| job.limits.request_bytes = 1);
        let mut client = rig.connect();
        client.say(job).await;
        rig.open(2).await;
        let reply = client.send(b"x").await;
        assert_eq!(reply.end, Heard::Refused(TellerRefusal::StaleGeneration));
        // It is reset, which may be before the upstream has shaken hands too.
        assert_ne!(server.did.await, Ok(false), "a byte of it was sent");
    });
}

/// The first words of a connection, and what they may be.
#[test]
fn a_frame_this_wire_has_no_place_for_ends_the_connection() {
    run(async {
        let rig = Rig::new(None, &Authority::new());
        let end = Frame::from(Flow::End).write().unwrap();
        for bytes in [
            b"\0\0\0\x01x{".as_slice(),
            b"\xff\xff\xff\xffc",
            b"\0\0\0\x02c{}",
            b"GET / HTTP/1.1\r\n\r\n",
            &end,
        ] {
            let mut client = rig.connect();
            client.stream.write_all(bytes).await.unwrap();
            assert!(client.hear().await.is_none(), "{bytes:?}");
        }
        assert!(!rig.teller.is_warm(), "no key was read for any of them");
    });
}
