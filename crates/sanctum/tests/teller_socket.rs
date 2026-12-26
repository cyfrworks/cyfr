// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The teller's client at a socket, against a teller that holds no key and
//! answers what each test says, frame by frame.

#![expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]

use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};

use arca::Lane;
use prima::dest::{Destination, HostPattern, Method, Scheme};
use prima::digest::Digest;
use prima::teller::{
    ACK_BYTES, Answer, Control, End, Envelope, Exchange, FRAME_HEAD_BYTES, Flow, Frame, FrameKind,
    IntakeKey, Job, MAX_FRAME_BYTES, MAX_IN_FLIGHT_BYTES, Opening, Owed, Placement, RequestHead,
    SendLimits, TellerRefusal, Template, VERSION,
};
use prima::{Activation, Actor, Class, Generation, HomeId, Refusal};
use sanctum::cards::{Allowed, Checked, Line, LineKind, To};
use sanctum::testing::{AllowGate, Parts, people};
use sanctum::{Attach, Custody, Floor, Sanctum};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{UnixListener, UnixStream};
use tokio::time::{Duration, Instant};

/// How many tellers this process has bound: each has a folder of its own.
static BOUND: AtomicUsize = AtomicUsize::new(0);

/// A teller that holds no key, listening at a socket of its own.
struct Teller {
    listener: UnixListener,
    folder: PathBuf,
}

impl Teller {
    /// A teller and the path of its socket, in a folder that goes when the
    /// teller does.
    fn bind() -> (Self, PathBuf) {
        let nth = BOUND.fetch_add(1, Ordering::Relaxed);
        let name = format!("cyfr-teller-{}-{nth}", std::process::id());
        let folder = std::env::temp_dir().join(name);
        std::fs::create_dir(&folder).unwrap();
        let path = folder.join("socket");
        let listener = UnixListener::bind(&path).unwrap();
        (Self { listener, folder }, path)
    }

    /// The next connection, which carries one job.
    async fn accept(&self) -> Connection {
        let (stream, _) = self.listener.accept().await.unwrap();
        Connection {
            stream,
            exchange: Exchange::new(),
            owed: Owed::default(),
        }
    }
}

impl Drop for Teller {
    fn drop(&mut self) {
        // A test that failed is already on its way out.
        let _ = std::fs::remove_dir_all(&self.folder);
    }
}

/// The teller's end of one connection. Every frame passes its exchange, and
/// one the exchange refuses fails the test.
struct Connection {
    stream: UnixStream,
    exchange: Exchange,
    owed: Owed,
}

impl Connection {
    /// The home's next frame, or none once it has hung up.
    async fn read_frame(&mut self) -> Option<Frame> {
        let mut head = [0; FRAME_HEAD_BYTES];
        self.stream.read_exact(&mut head).await.ok()?;
        let (kind, length) = FrameKind::read(head).unwrap();
        let mut payload = vec![0; length];
        self.stream.read_exact(&mut payload).await.unwrap();
        let frame = Frame::read(kind, payload).unwrap();
        self.exchange.pass(End::Home, &frame).unwrap();
        Some(frame)
    }

    async fn write_frame(&mut self, frame: Frame) {
        self.exchange.pass(End::Teller, &frame).unwrap();
        self.write_unchecked(&frame.write().unwrap()).await;
    }

    /// Bytes this end's exchange never saw: what a teller that breaks the
    /// wire sends.
    async fn write_unchecked(&mut self, bytes: &[u8]) {
        self.stream.write_all(bytes).await.unwrap();
    }

    /// The job, which is the home's first frame.
    async fn job(&mut self) -> Job {
        match self.read_frame().await {
            Some(Frame::Control(control)) => match *control {
                Control::Job(job) => job,
                other => panic!("{other:?}"),
            },
            other => panic!("{other:?}"),
        }
    }

    /// The request's body to its end, acknowledged as it is owed.
    async fn request(&mut self) -> Vec<u8> {
        let mut taken = Vec::new();
        loop {
            match self.read_frame().await.expect("the home hung up") {
                Frame::Data(bytes) => {
                    let ack = self.owed.take(bytes.len());
                    taken.extend(bytes);
                    if let Some(ack) = ack {
                        self.write_frame(ack.into()).await;
                    }
                }
                Frame::Control(control) => match *control {
                    Control::Flow(Flow::End) => return taken,
                    Control::Flow(Flow::Ack { .. }) => {}
                    other => panic!("{other:?}"),
                },
            }
        }
    }

    /// One frame of the response's body, once the home has acknowledged
    /// enough for it to be in flight.
    async fn data(&mut self, chunk: &[u8]) {
        while self.exchange.room(End::Teller) < chunk.len() {
            let frame = self.read_frame().await.expect("the home hung up");
            assert!(is_ack(&frame), "{frame:?}");
        }
        self.write_frame(Frame::Data(chunk.to_vec())).await;
    }

    /// The response's body, and its end.
    async fn respond(&mut self, body: &[u8]) {
        for chunk in body.chunks(MAX_FRAME_BYTES) {
            self.data(chunk).await;
        }
        self.write_frame(Flow::End.into()).await;
    }
}

fn is_ack(frame: &Frame) -> bool {
    matches!(frame, Frame::Control(control)
        if matches!(**control, Control::Flow(Flow::Ack { .. })))
}

fn intake() -> IntakeKey {
    IntakeKey {
        kid: "k1".to_owned(),
        public_key: "x".repeat(87),
    }
}

fn head() -> Answer {
    Answer::Head {
        status: 200,
        headers: vec![("content-type".to_owned(), "text/plain".to_owned())],
    }
}

fn sealed() -> Answer {
    Answer::Sealed {
        envelope: Envelope("sealed".to_owned()),
    }
}

/// The bytes of `frame` on the wire.
fn written(frame: impl Into<Frame>) -> Vec<u8> {
    frame.into().write().unwrap()
}

/// A body nobody would mistake for another of the same length.
fn patterned(length: usize) -> Vec<u8> {
    (0..length).map(|at| (at % 251) as u8).collect()
}

fn line(number: u64, kind: LineKind) -> Line {
    Line {
        by: Actor::Person(people().seated[0]),
        number,
        manifest: Digest::of(b"manifest"),
        digest: Digest::of(b"what is about to be done"),
        kind,
        facts: Vec::new(),
    }
}

fn to_example() -> Destination {
    Destination {
        hosts: vec![HostPattern::parse("api.example.com").unwrap()],
        scheme: Scheme::Https,
        port: 443,
        methods: vec![Method::Post],
        paths: Vec::new(),
    }
}

fn request(body: Vec<u8>) -> Attach {
    let template = Template::parse("Bearer {}").unwrap();
    Attach {
        head: RequestHead {
            method: Method::Post,
            url: "https://api.example.com/v1/chat".to_owned(),
            headers: Vec::new(),
        },
        address: "1.1.1.1:443".parse().unwrap(),
        placement: Placement::Header {
            name: "authorization".to_owned(),
            template,
        },
        limits: SendLimits {
            request_bytes: body.len() as u64,
            response_bytes: 4 * MAX_IN_FLIGHT_BYTES as u64,
            timeout_ms: 1_000,
        },
        body,
    }
}

/// A Sanctum whose teller listens at `socket`, and permission to send one
/// credential through it.
async fn allowed(socket: &Path) -> (Sanctum, Allowed) {
    let sanctum = AllowGate::default().sanctum(Parts {
        custody: Custody::new(socket),
        ..Parts::default()
    });
    let kind = LineKind::Credential {
        need: "api_key".to_owned(),
        destination: to_example(),
        to: To {
            method: Method::Post,
            host: "api.example.com".to_owned(),
            path: "/v1/chat".to_owned(),
        },
    };
    let cards = sanctum.cards();
    let decide = move |tx: &arca::WriteTx<'_>| cards.check(tx, line(1, kind));
    let checked: Result<Checked, Refusal> = sanctum.store().write(Lane::Normal, decide).await;
    let Ok(Checked::Allowed(allowed)) = checked else {
        panic!("not allowed")
    };
    (sanctum, allowed)
}

/// What a refusal is to whoever handles it.
fn named(refusal: &Refusal) -> (Class, &str) {
    (refusal.class, refusal.reason.as_str())
}

const BROKEN: (Class, &str) = (Class::Internal, "teller_answer_unknown");
const GONE: (Class, &str) = (Class::Unavailable, "credentials_unavailable");
const UNCERTAIN: (Class, &str) = (Class::Uncertain, "send_uncertain");

#[tokio::test]
async fn a_teller_at_its_socket_is_greeted() {
    let (teller, path) = Teller::bind();
    let home = HomeId::mint([0; 10]);
    let opening = Opening {
        activation: Activation::mint(1, [1; 10]),
        generation: Generation::FIRST,
    };
    let floor = Generation::new(6);
    let served = tokio::spawn(async move {
        let mut connection = teller.accept().await;
        let job = connection.job().await;
        let hello = Answer::Hello {
            v: VERSION.to_owned(),
            floor,
            intake: intake(),
        };
        connection.write_frame(hello.into()).await;
        assert!(connection.exchange.done());
        job
    });

    let greeted = Custody::new(&path).hello(home, Some(opening)).await;
    let job = served.await.unwrap();
    let intake = intake();
    assert_eq!(greeted, Ok(Floor { floor, intake }));
    let v = VERSION.to_owned();
    let opening = Some(opening);
    assert_eq!(job, Job::Hello { v, home, opening });
}

#[tokio::test]
async fn a_greeting_answered_as_no_greeting_is_refused() {
    let (teller, path) = Teller::bind();
    let elsewhere = Answer::Hello {
        v: "other/v9".to_owned(),
        floor: None,
        intake: intake(),
    };
    let answers = [written(elsewhere), written(sealed())];
    let asked = answers.len();
    let served = tokio::spawn(async move {
        for answer in answers {
            let mut connection = teller.accept().await;
            connection.job().await;
            connection.write_unchecked(&answer).await;
            // The home hangs up on a teller that broke the wire.
            assert_eq!(connection.read_frame().await, None);
        }
    });

    let custody = Custody::new(&path);
    for _ in 0..asked {
        let refused = custody.hello(HomeId::mint([0; 10]), None).await;
        assert_eq!(named(&refused.unwrap_err()), BROKEN);
    }
    served.await.unwrap();
}

#[tokio::test]
async fn bodies_longer_than_the_credit_cross_whole_both_ways() {
    let (teller, path) = Teller::bind();
    let body = patterned(3 * MAX_IN_FLIGHT_BYTES + 17);
    let answer = patterned(2 * MAX_IN_FLIGHT_BYTES + MAX_FRAME_BYTES + 5);
    let answered = answer.clone();
    let served = tokio::spawn(async move {
        let mut connection = teller.accept().await;
        let job = connection.job().await;
        let request = connection.request().await;
        connection.write_frame(head().into()).await;
        connection.respond(&answered).await;
        assert!(connection.exchange.done());
        (job, request)
    });

    let (sanctum, allowed) = allowed(&path).await;
    let sent = sanctum.custody().send(allowed, request(body.clone())).await;
    let mut sent = sent.unwrap();
    let mut taken = Vec::new();
    while let Some(chunk) = sent.body.next().await {
        taken.extend(chunk.unwrap());
    }
    assert_eq!(sent.body.next().await, None);
    let (job, request) = served.await.unwrap();

    let head = Answer::Head {
        status: sent.status,
        headers: sent.headers,
    };
    assert_eq!(head, self::head());
    assert!(taken == answer, "an answer of {} bytes", taken.len());
    assert!(request == body, "a request of {} bytes", request.len());
    let Job::Send { binding, head, .. } = job else {
        panic!("{job:?}")
    };
    assert_eq!(binding.destination, to_example());
    assert_eq!(head, self::request(Vec::new()).head);
}

#[tokio::test]
async fn an_answer_may_begin_before_the_request_has_ended() {
    let (teller, path) = Teller::bind();
    let body = patterned(2 * MAX_IN_FLIGHT_BYTES + 1);
    let answer = patterned(ACK_BYTES + MAX_FRAME_BYTES + 9);
    let answered = answer.clone();
    let served = tokio::spawn(async move {
        let mut connection = teller.accept().await;
        connection.job().await;
        connection.write_frame(head().into()).await;
        for chunk in answered.chunks(MAX_FRAME_BYTES) {
            connection.data(chunk).await;
        }
        let request = connection.request().await;
        connection.write_frame(Flow::End.into()).await;
        request
    });

    let (sanctum, allowed) = allowed(&path).await;
    let sent = sanctum.custody().send(allowed, request(body.clone())).await;
    let mut sent = sent.unwrap();
    let mut taken = Vec::new();
    while let Some(chunk) = sent.body.next().await {
        taken.extend(chunk.unwrap());
    }
    let request = served.await.unwrap();
    assert!(taken == answer, "an answer of {} bytes", taken.len());
    assert!(request == body, "a request of {} bytes", request.len());
}

#[tokio::test]
async fn a_refusal_stops_a_request_in_the_middle_of_its_body() {
    let (teller, path) = Teller::bind();
    let served = tokio::spawn(async move {
        let mut connection = teller.accept().await;
        connection.job().await;
        let first = connection.read_frame().await;
        assert!(matches!(first, Some(Frame::Data(_))), "{first:?}");
        let why = TellerRefusal::DestinationMismatch;
        let sent = false;
        connection
            .write_frame(Answer::Refused { why, sent }.into())
            .await;
        assert!(connection.exchange.done());
    });

    let (sanctum, allowed) = allowed(&path).await;
    let body = patterned(3 * MAX_IN_FLIGHT_BYTES);
    let refused = sanctum.custody().send(allowed, request(body)).await;
    served.await.unwrap();
    assert_eq!(
        named(&refused.map(drop).unwrap_err()),
        (Class::Forbidden, "destination_mismatch")
    );
}

#[tokio::test]
async fn a_frame_out_of_its_place_ends_the_connection() {
    let (teller, path) = Teller::bind();
    let broken = [
        // An answer to another job, and a body before its head.
        written(sealed()),
        written(Frame::Data(b"body".to_vec())),
        // A kind the wire has none of, a frame longer than any, and a
        // control frame that says nothing.
        vec![0, 0, 0, 1, b'x', 0],
        vec![0xff, 0xff, 0xff, 0xff, b'd'],
        vec![0, 0, 0, 2, b'c', b'{', b'}'],
    ];
    let asked = broken.len();
    let served = tokio::spawn(async move {
        for bytes in broken {
            let mut connection = teller.accept().await;
            connection.job().await;
            assert!(connection.request().await.is_empty());
            connection.write_unchecked(&bytes).await;
            assert_eq!(connection.read_frame().await, None);
        }
    });

    for _ in 0..asked {
        let (sanctum, allowed) = allowed(&path).await;
        let refused = sanctum.custody().send(allowed, request(Vec::new())).await;
        assert_eq!(named(&refused.map(drop).unwrap_err()), BROKEN);
    }
    served.await.unwrap();
}

#[tokio::test]
async fn a_request_and_its_response_cross_at_once_past_the_credit_of_both() {
    let (teller, path) = Teller::bind();
    let body = patterned(3 * MAX_IN_FLIGHT_BYTES + 17);
    let served = tokio::spawn(async move {
        let mut connection = teller.accept().await;
        connection.job().await;
        connection.write_frame(head().into()).await;
        // The other side of the request says back what it is sent as it
        // is sent it. A piece of the request is taken, and acknowledged,
        // only once it has gone back: neither body moves unless the other
        // does.
        let mut held = VecDeque::new();
        let mut whole = false;
        loop {
            while let Some(chunk) = held.pop_front() {
                if connection.exchange.room(End::Teller) < Vec::len(&chunk) {
                    held.push_front(chunk);
                    break;
                }
                let ack = connection.owed.take(chunk.len());
                connection.write_frame(Frame::Data(chunk)).await;
                if let Some(ack) = ack {
                    connection.write_frame(ack.into()).await;
                }
            }
            if whole && held.is_empty() {
                connection.write_frame(Flow::End.into()).await;
                break;
            }
            match connection.read_frame().await.expect("the home hung up") {
                Frame::Data(bytes) => held.push_back(bytes),
                Frame::Control(control) => match *control {
                    Control::Flow(Flow::End) => whole = true,
                    Control::Flow(Flow::Ack { .. }) => {}
                    other => panic!("{other:?}"),
                },
            }
        }
    });

    let (sanctum, allowed) = allowed(&path).await;
    let sent = sanctum.custody().send(allowed, request(body.clone()));
    let mut sent = sent.await.unwrap();
    let mut back = Vec::new();
    while let Some(chunk) = sent.body.next().await {
        back.extend(chunk.unwrap());
    }
    assert!(back == body, "what came back is what went out");
    served.await.unwrap();
}

/// How long a job may go on with nothing crossing the socket.
const QUIET_FOR: Duration = Duration::from_secs(10);

#[tokio::test(start_paused = true)]
async fn a_teller_that_falls_silent_is_waited_for_only_so_long() {
    let (teller, path) = Teller::bind();
    let served = tokio::spawn(async move {
        // It takes each job, and says nothing more for as long as anyone
        // is there: a greeting, a request, and a response it breaks off.
        let mut greeted = teller.accept().await;
        greeted.job().await;
        assert!(greeted.read_frame().await.is_none());
        let mut asked = teller.accept().await;
        asked.job().await;
        while asked.read_frame().await.is_some() {}
        let mut begun = teller.accept().await;
        begun.job().await;
        begun.write_frame(head().into()).await;
        begun.write_frame(Frame::Data(b"some".to_vec())).await;
        while begun.read_frame().await.is_some() {}
    });

    let began = Instant::now();
    let silent = Custody::new(&path).hello(HomeId::mint([0; 10]), None).await;
    assert_eq!(named(&silent.unwrap_err()), GONE);
    assert!(began.elapsed() >= QUIET_FOR && began.elapsed() < 2 * QUIET_FOR);

    // A request is given the time its other side may take, and then what
    // became of it is not known.
    let limit = QUIET_FOR + Duration::from_millis(1_000);
    let (sanctum, allowed) = self::allowed(&path).await;
    let began = Instant::now();
    let silent = sanctum.custody().send(allowed, request(patterned(9)));
    assert_eq!(named(&silent.await.map(drop).unwrap_err()), UNCERTAIN);
    assert!(began.elapsed() >= limit && began.elapsed() < 2 * limit);

    let (sanctum, allowed) = self::allowed(&path).await;
    let mut begun = sanctum
        .custody()
        .send(allowed, request(patterned(9)))
        .await
        .unwrap();
    assert_eq!(begun.body.next().await, Some(Ok(b"some".to_vec())));
    let began = Instant::now();
    let broken = begun.body.next().await.unwrap().unwrap_err();
    assert_eq!(named(&broken), UNCERTAIN);
    assert!(began.elapsed() >= limit && began.elapsed() < 2 * limit);
    assert_eq!(begun.body.next().await, None);
    drop(begun);
    served.await.unwrap();
}

/// How long a job is asked again while its teller is not there.
const RETRY_FOR: Duration = Duration::from_secs(5);

#[tokio::test(start_paused = true)]
async fn a_teller_that_is_not_there_is_asked_again_for_a_while_and_no_longer() {
    let (teller, path) = Teller::bind();
    let home = HomeId::mint([0; 10]);
    // A socket nobody listens at, and then none at all.
    let left = path.with_file_name("left");
    drop(std::os::unix::net::UnixListener::bind(&left).unwrap());
    for path in [left, path.with_file_name("none")] {
        let began = Instant::now();
        let refused = Custody::new(&path).hello(home, None).await;
        assert_eq!(named(&refused.unwrap_err()), GONE);
        let waited = began.elapsed();
        assert!(waited >= RETRY_FOR && waited < 2 * RETRY_FOR, "{waited:?}");
    }

    // A teller that goes away as it is greeted, as one does that exits
    // idle, and is there again a moment later.
    let served = tokio::spawn(async move {
        for _ in 0..3 {
            teller.accept().await.job().await;
        }
        let mut back = teller.accept().await;
        back.job().await;
        let hello = Answer::Hello {
            v: VERSION.to_owned(),
            floor: None,
            intake: intake(),
        };
        back.write_frame(hello.into()).await;
    });
    let began = Instant::now();
    let floor = Custody::new(&path).hello(home, None).await.unwrap();
    assert_eq!(floor.floor, None);
    assert!(began.elapsed() < RETRY_FOR);
    served.await.unwrap();
}

#[tokio::test(start_paused = true)]
async fn a_teller_that_goes_away_unanswering_leaves_a_send_uncertain_and_is_not_asked_again() {
    let (teller, path) = Teller::bind();
    let served = tokio::spawn(async move {
        // A request may have gone out once its job is read: with none of
        // its body, with some of it, and with it whole.
        teller.accept().await.job().await;
        let mut begun = teller.accept().await;
        begun.job().await;
        let first = begun.read_frame().await;
        assert!(matches!(first, Some(Frame::Data(_))), "{first:?}");
        drop(begun);
        let mut whole = teller.accept().await;
        whole.job().await;
        whole.request().await;
        drop(whole);
        // Nobody comes back to ask any of them a second time.
        let again = tokio::time::timeout(2 * RETRY_FOR, teller.accept()).await;
        assert!(again.is_err(), "a request was sent again");
    });

    for length in [3 * MAX_IN_FLIGHT_BYTES, 3 * MAX_IN_FLIGHT_BYTES, 9] {
        let (sanctum, allowed) = allowed(&path).await;
        let lost = sanctum.custody().send(allowed, request(patterned(length)));
        assert_eq!(named(&lost.await.map(drop).unwrap_err()), UNCERTAIN);
    }
    served.await.unwrap();
}

/// Whatever the rule was, a request that may have gone out is one nobody
/// can say the end of. One that did not is refused by its rule, and so is
/// one that was the provider's to refuse: that is its answer.
#[tokio::test]
async fn a_send_given_up_once_it_may_have_gone_out_is_uncertain() {
    const NOT_GRANTED: (Class, &str) = (Class::Internal, "teller_refused");
    let (teller, path) = Teller::bind();
    let cases = [
        (
            TellerRefusal::Unmaskable,
            UNCERTAIN,
            (Class::Internal, "unmaskable"),
        ),
        (
            TellerRefusal::TooLarge,
            UNCERTAIN,
            (Class::InvalidArgument, "too_large"),
        ),
        (
            TellerRefusal::Timeout,
            UNCERTAIN,
            (Class::Timeout, "send_timeout"),
        ),
        (TellerRefusal::GrantFailed, UNCERTAIN, NOT_GRANTED),
        (TellerRefusal::GrantRefused, NOT_GRANTED, NOT_GRANTED),
    ];
    let served = tokio::spawn(async move {
        for (why, ..) in cases {
            for sent in [true, false] {
                let mut connection = teller.accept().await;
                connection.job().await;
                assert!(connection.request().await.is_empty());
                connection
                    .write_frame(Answer::Refused { why, sent }.into())
                    .await;
            }
        }
    });

    for (_, once_sent, by_its_rule) in cases {
        for expected in [once_sent, by_its_rule] {
            let (sanctum, allowed) = allowed(&path).await;
            let refused = sanctum.custody().send(allowed, request(Vec::new())).await;
            assert_eq!(named(&refused.map(drop).unwrap_err()), expected);
        }
    }
    served.await.unwrap();
}

/// What a response's body yields when the teller writes its head, one chunk
/// and `last`, and hangs up: three askings of it.
async fn cut_short(last: Vec<u8>) -> [Option<Result<Vec<u8>, Refusal>>; 3] {
    let (teller, path) = Teller::bind();
    let served = tokio::spawn(async move {
        let mut connection = teller.accept().await;
        connection.job().await;
        assert!(connection.request().await.is_empty());
        connection.write_frame(head().into()).await;
        connection.write_frame(Frame::Data(b"one".to_vec())).await;
        connection.write_unchecked(&last).await;
    });

    let (sanctum, allowed) = allowed(&path).await;
    let sent = sanctum.custody().send(allowed, request(Vec::new())).await;
    let mut body = sent.unwrap().body;
    served.await.unwrap();
    [body.next().await, body.next().await, body.next().await]
}

#[tokio::test]
async fn a_body_that_does_not_reach_its_end_fails_once_and_is_over() {
    let why = TellerRefusal::Timeout;
    let cases = [
        // The teller hangs up, gives it up, and breaks the wire.
        (Vec::new(), UNCERTAIN),
        (written(Answer::Refused { why, sent: true }), UNCERTAIN),
        (written(head()), BROKEN),
    ];
    for (last, failure) in cases {
        let [first, second, third] = cut_short(last).await;
        assert_eq!(first, Some(Ok(b"one".to_vec())));
        let Some(Err(failed)) = second else {
            panic!("{second:?}")
        };
        assert_eq!(named(&failed), failure);
        assert_eq!(third, None);
    }
}
