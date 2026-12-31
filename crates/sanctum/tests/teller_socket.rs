// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The teller's client at a socket, against a teller that holds no key and
//! answers what each test says, frame by frame. `live` has the same client
//! at the socket of a real one.

#![expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]

#[cfg(target_os = "linux")]
mod live;

use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use arca::Lane;
use prima::dest::{Destination, HostPattern, Method, Scheme};
use prima::digest::Digest;
use prima::locus::host_api::CallFields;
use prima::locus::recipient::{Disclosed, Vouched};
use prima::locus::worker::Attempt;
use prima::placement::Placement;
use prima::teller::{
    ACK_BYTES, Answer, Control, Disclosing, End, Envelope, Exchange, FRAME_HEAD_BYTES, Flow, Frame,
    FrameKind, Grant, GrantCode, Held, IntakeKey, Job, MAX_DATA_BYTES, MAX_IN_FLIGHT_BYTES,
    Opening, Owed, RequestHead, Sealed, SendLimits, SessionOwner, TellerRefusal, Template, VERSION,
    Variable,
};
use prima::{
    Activation, Actor, Class, EntryId, Generation, HomeId, Mark, Refusal, RunId, StandingId,
};
use sanctum::cards::{Allowed, Checked, Code, Line, LineKind, To};
use sanctum::testing::{AllowGate, FakeCustody, FakeKept, Parts, custody as jobs, people};
use sanctum::{
    Attach, Custody, Floor, GrantStep, MacScheme, Masked, PresentedMac, Raw, Reader, Recipient,
    Relayed, Sanctum, Source, Upgrade,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::mpsc;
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
        for chunk in body.chunks(MAX_DATA_BYTES) {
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
        fence: Generation::FIRST,
        number,
        code: Code::whole(Digest::of(b"manifest")),
        entry: None,
        digest: Digest::of(b"what is about to be done"),
        kind,
        facts: Vec::new(),
        until: None,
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
    Attach {
        line: Digest::of(b"the leave says which"),
        head: RequestHead {
            method: Method::Post,
            url: "https://api.example.com/v1/chat".to_owned(),
            headers: Vec::new(),
        },
        address: "1.1.1.1:443".parse().unwrap(),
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
        placement: Placement::declared("authorization: Bearer {}"),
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

/// A leave is for one line. Whoever sends another request under it is
/// refused before the teller is asked anything.
#[tokio::test]
async fn a_leave_is_used_for_the_request_it_was_given_for_and_no_other() {
    let nobody = Custody::new(Path::new("/nowhere"));
    let held = FakeKept::default().signing;
    let allowed = jobs::allowed(Generation::FIRST, &held);
    let another = Attach {
        line: prima::digest::Digest::of(b"another request"),
        ..request(Vec::new())
    };
    let refused = nobody.send(allowed, another).await.map(drop).unwrap_err();
    assert_eq!(named(&refused), (Class::Forbidden, "allowed_for_another"));
}

const TOO_LARGE: (Class, &str) = (Class::Uncertain, "send_answer_too_large");
const UNMASKABLE: (Class, &str) = (Class::Uncertain, "send_answer_unmaskable");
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
        authority_rev: 3,
    };
    let floor = Generation::new(6).map(Mark::of);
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
    let answer = patterned(2 * MAX_IN_FLIGHT_BYTES + MAX_DATA_BYTES + 5);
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
    let sent = jobs::sends(sanctum.custody(), allowed, request(body.clone())).await;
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

/// The teller is told how long a request is, whatever it might have been. One
/// past its limit is asked of nobody.
#[tokio::test]
async fn a_request_says_how_long_it_is_and_is_no_longer_than_its_limit() {
    let (teller, path) = Teller::bind();
    let served = tokio::spawn(async move {
        let mut connection = teller.accept().await;
        let Job::Send { limits, .. } = connection.job().await else {
            panic!("not a send")
        };
        let request = connection.request().await;
        connection.write_frame(head().into()).await;
        connection.respond(b"").await;
        let again = tokio::time::timeout(2 * RETRY_FOR, teller.accept()).await;
        assert!(again.is_err(), "the other was asked, too");
        (limits.request_bytes, request)
    });
    for (length, is_asked) in [(9, true), (11, false)] {
        let (sanctum, allowed) = allowed(&path).await;
        let mut request = request(patterned(length));
        request.limits.request_bytes = 10;
        let sent = jobs::sends(sanctum.custody(), allowed, request).await;
        let too_large = (Class::InvalidArgument, "too_large");
        match sent {
            Ok(_) => assert!(is_asked),
            Err(why) => assert_eq!((is_asked, named(&why)), (false, too_large)),
        }
    }
    assert_eq!(served.await.unwrap(), (9, patterned(9)));
}

#[tokio::test]
async fn an_answer_may_begin_before_the_request_has_ended() {
    let (teller, path) = Teller::bind();
    let body = patterned(2 * MAX_IN_FLIGHT_BYTES + 1);
    let answer = patterned(ACK_BYTES + 9);
    let answered = answer.clone();
    let served = tokio::spawn(async move {
        let mut connection = teller.accept().await;
        connection.job().await;
        connection.write_frame(head().into()).await;
        for chunk in answered.chunks(MAX_DATA_BYTES) {
            connection.data(chunk).await;
        }
        let request = connection.request().await;
        connection.write_frame(Flow::End.into()).await;
        request
    });

    let (sanctum, allowed) = allowed(&path).await;
    let sent = jobs::sends(sanctum.custody(), allowed, request(body.clone())).await;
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
    let refused = jobs::sends(sanctum.custody(), allowed, request(body)).await;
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
        let refused = jobs::sends(sanctum.custody(), allowed, request(Vec::new())).await;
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
    let sent = jobs::sends(sanctum.custody(), allowed, request(body.clone()));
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
    let silent = jobs::sends(sanctum.custody(), allowed, request(patterned(9)));
    assert_eq!(named(&silent.await.map(drop).unwrap_err()), UNCERTAIN);
    assert!(began.elapsed() >= limit && began.elapsed() < 2 * limit);

    let (sanctum, allowed) = self::allowed(&path).await;
    let mut begun = jobs::sends(sanctum.custody(), allowed, request(patterned(9)))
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
    // idle, and is there again a moment later. The clock runs from here on:
    // one that stands still is moved on whenever both ends wait for the
    // socket, past the time the teller is asked again for.
    tokio::time::resume();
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
        let lost = jobs::sends(sanctum.custody(), allowed, request(patterned(length)));
        assert_eq!(named(&lost.await.map(drop).unwrap_err()), UNCERTAIN);
    }
    served.await.unwrap();
}

/// Whatever the rule was, a request that may have gone out is one nobody
/// can say the end of. One that did not is refused by its rule, and so is
/// one that was the provider's to refuse: that is its answer. Of an answer
/// that is not passed on that much is said, though not what it says came of
/// the request.
#[tokio::test]
async fn a_send_given_up_once_it_may_have_gone_out_is_uncertain() {
    const REFUSED: (Class, &str) = (Class::SetupRequired, "grant_refused");
    let (teller, path) = Teller::bind();
    let cases = [
        (
            TellerRefusal::Unmaskable,
            UNMASKABLE,
            (Class::Internal, "unmaskable"),
        ),
        (
            TellerRefusal::TooLarge,
            TOO_LARGE,
            (Class::InvalidArgument, "too_large"),
        ),
        (
            TellerRefusal::Timeout,
            UNCERTAIN,
            (Class::Timeout, "send_timeout"),
        ),
        (
            TellerRefusal::GrantFailed,
            UNCERTAIN,
            (Class::Unavailable, "grant_failed"),
        ),
        (TellerRefusal::GrantRefused, REFUSED, REFUSED),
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
            let refused = jobs::sends(sanctum.custody(), allowed, request(Vec::new())).await;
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
    let sent = jobs::sends(sanctum.custody(), allowed, request(Vec::new())).await;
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
        // What came was more than was asked for, which is said.
        (
            written(Answer::Refused {
                why: TellerRefusal::TooLarge,
                sent: true,
            }),
            TOO_LARGE,
        ),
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

// Every other job, each asked over a socket of its own.

/// Has a teller take one job, answer it so, and say what it was asked. The
/// job has no body behind it.
fn answering(answer: Answer) -> (PathBuf, tokio::task::JoinHandle<Job>) {
    let (teller, path) = Teller::bind();
    let served = tokio::spawn(async move {
        let mut connection = teller.accept().await;
        let job = connection.job().await;
        connection.write_frame(answer.into()).await;
        assert!(connection.exchange.done());
        job
    });
    (path, served)
}

/// A client whose home's rows say what `FakeKept` has them say.
fn keeping(path: &Path) -> (Custody, FakeKept) {
    let (custody, kept) = (Custody::new(path), FakeKept::default());
    jobs::keeps(&custody, kept.clone());
    (custody, kept)
}

fn entry() -> EntryId {
    EntryId::mint(1, [9; 10])
}

fn reader() -> Reader {
    Reader::Attempt {
        run: RunId::mint(1, [1; 10]),
        attempt: Generation::FIRST,
    }
}

#[tokio::test]
async fn a_secret_is_sealed_and_sealed_again_for_less() {
    let kept = FakeKept::default().account;
    let sealing = Sealed {
        kid: "k1".to_owned(),
        enc: "enc".to_owned(),
        ciphertext: "text".to_owned(),
    };
    let (path, served) = answering(sealed());
    let (custody, generation) = (Custody::new(&path), Generation::FIRST);
    let envelope = jobs::seal(
        &custody,
        generation,
        (*kept.binding).clone(),
        sealing.clone(),
    );
    assert_eq!(envelope.await, Ok(Envelope("sealed".to_owned())));
    let asked = Job::Seal {
        generation,
        binding: kept.binding.clone(),
        sealed: sealing,
    };
    assert_eq!(served.await.unwrap(), asked);

    let mut narrower = (*kept.binding).clone();
    narrower.revision += 1;
    let (path, served) = answering(sealed());
    let custody = Custody::new(&path);
    let envelope = jobs::rewrap(&custody, generation, kept.clone(), narrower.clone());
    assert_eq!(envelope.await, Ok(Envelope("sealed".to_owned())));
    let asked = Job::Rewrap {
        generation,
        binding: kept.binding.clone(),
        envelope: kept.envelope.clone(),
        narrower: Box::new(narrower.clone()),
    };
    assert_eq!(served.await.unwrap(), asked);

    let why = TellerRefusal::BindingWidened;
    let (path, _served) = answering(Answer::Refused { why, sent: false });
    let custody = Custody::new(&path);
    let refused = jobs::rewrap(&custody, generation, kept, narrower).await;
    assert_eq!(
        named(&refused.unwrap_err()),
        (Class::Forbidden, "binding_widened")
    );
}

/// A key, and a Locus's word for it. Neither is read here.
fn key() -> Vouched {
    Vouched {
        public_key: "its key".to_owned(),
        signature: "its Locus's word".to_owned(),
    }
}

/// A session's environment, sealed to whoever `owner` is.
fn to_session(owner: SessionOwner) -> Recipient {
    Recipient::Session {
        key: key(),
        service: "loc_1".to_owned(),
        owner,
        programs: [(
            "fetch".to_owned(),
            [("KEY".to_owned(), Variable::Value(0))].into(),
        )]
        .into(),
    }
}

/// The answer to a call of the run `execution`'s attempt at `fence`.
fn to_runner(execution: &str, fence: u64) -> Recipient {
    Recipient::Runner {
        key: key(),
        call: Box::new(CallFields {
            attempt: Attempt {
                athanor_id: format!("{}/{}", home(), owner().athanor),
                execution_id: execution.to_owned(),
                attempt: "att_1".to_owned(),
                fence,
                generation: 7,
                service: "wrk_1".to_owned(),
            },
            boot: "boot_1".to_owned(),
            runner: "run_1".to_owned(),
            member: "cyfr@10.0.0.1".to_owned(),
            ts: 1,
            nonce: "n_1".to_owned(),
        }),
    }
}

/// The home whose credentials a test's are.
fn home() -> HomeId {
    FakeKept::default().disclosed[0].binding.home
}

/// The run of `reader`, as Locus is told it.
fn execution() -> String {
    format!("{}/{}", home(), RunId::mint(1, [1; 10]))
}

#[tokio::test]
async fn values_are_disclosed_together_to_the_one_that_reads_them() {
    let kept = FakeKept::default();
    let held = &kept.disclosed[0];
    for (reader, to) in [
        (Reader::Session(owner()), to_session(owner())),
        (reader(), to_runner(&execution(), 1)),
    ] {
        let sealed = Disclosed {
            enc: "to the reader".to_owned(),
            ciphertext: "for the reader".to_owned(),
        };
        let (path, served) = answering(Answer::Disclosed(sealed.clone()));
        let value = |field: &str| jobs::disclosing(Generation::FIRST, held, field, &reader);
        let values = vec![value("id"), value("key")];
        let custody = Custody::new(&path);
        let disclosed = custody.disclose(values, to.clone()).await;
        assert_eq!(disclosed.unwrap(), sealed);
        let value = |field: &str| Disclosing {
            binding: held.binding.clone(),
            envelope: held.envelope.clone(),
            field: field.to_owned(),
        };
        let asked = Job::Disclose {
            generation: Generation::FIRST,
            values: vec![value("id"), value("key")],
            to,
        };
        assert_eq!(served.await.unwrap(), asked);
    }
}

/// What one reader was allowed is sealed to no other: not to another run or
/// attempt, nor to another session or lifetime of one. The teller, which
/// could not tell, is not asked.
#[tokio::test]
async fn nothing_is_sealed_to_another_than_its_reader() {
    let kept = FakeKept::default();
    let held = &kept.disclosed[0];
    let nobody = Custody::new(Path::new("/nowhere"));
    let another_run = format!("{}/{}", home(), RunId::mint(1, [2; 10]));
    let (another_home, itself) = (HomeId::mint([9; 10]), RunId::mint(1, [1; 10]));
    let elsewhere = format!("{another_home}/{itself}");
    let homeless = itself.to_string();
    let restarted = SessionOwner {
        boot: "bb_2".to_owned(),
        ..owner()
    };
    let attach = || jobs::allowed(Generation::FIRST, held);
    let shows = |reader: &Reader| jobs::disclosing(Generation::FIRST, held, "id", reader);
    let session = Reader::Session(owner());
    for (what, values, to) in [
        ("nothing", vec![], to_runner(&execution(), 1)),
        (
            "a leave to attach",
            vec![attach()],
            to_runner(&execution(), 1),
        ),
        (
            "another run",
            vec![shows(&reader())],
            to_runner(&another_run, 1),
        ),
        (
            "another attempt",
            vec![shows(&reader())],
            to_runner(&execution(), 2),
        ),
        (
            "no attempt",
            vec![shows(&reader())],
            to_runner(&execution(), 0),
        ),
        (
            "no run",
            vec![shows(&reader())],
            to_runner(&format!("{}/exec_1", home()), 1),
        ),
        (
            "a run of the same name in another home",
            vec![shows(&reader())],
            to_runner(&elsewhere, 1),
        ),
        (
            "a run of no home",
            vec![shows(&reader())],
            to_runner(&homeless, 1),
        ),
        ("a session", vec![shows(&reader())], to_session(owner())),
        ("a run", vec![shows(&session)], to_runner(&execution(), 1)),
        (
            "another lifetime",
            vec![shows(&session)],
            to_session(restarted),
        ),
        (
            "one of the two",
            vec![shows(&session), shows(&reader())],
            to_session(owner()),
        ),
    ] {
        let refused = nobody.disclose(values, to).await.unwrap_err();
        let expected = (Class::Internal, "no_disclosure_allowed");
        assert_eq!(named(&refused), expected, "{what}");
    }
}

fn owner() -> SessionOwner {
    SessionOwner {
        athanor: FakeKept::default().account.binding.athanor,
        server: "mcp_1".to_owned(),
        generation: 3,
        epoch: 7,
        boot: "bb_1".to_owned(),
    }
}

#[tokio::test]
async fn a_body_is_verified_whole_under_its_standings_secret() {
    let (teller, path) = Teller::bind();
    let body = patterned(2 * MAX_IN_FLIGHT_BYTES + 5);
    let served = tokio::spawn(async move {
        let mut asked = Vec::new();
        for valid in [true, false] {
            let mut connection = teller.accept().await;
            let job = connection.job().await;
            let signed = connection.request().await;
            let verified = Answer::Verified { valid };
            connection.write_frame(verified.into()).await;
            asked.push((job, signed));
        }
        // One that cannot be asked is no signature that is wrong.
        let mut lost = teller.accept().await;
        lost.job().await;
        let why = TellerRefusal::Internal;
        lost.write_frame(Answer::Refused { why, sent: false }.into())
            .await;
        asked
    });

    let (custody, kept) = keeping(&path);
    let standing = StandingId::mint(1, [3; 10]);
    let given = PresentedMac::new(vec![1, 2, 0xff]);
    let verify = || custody.verify(standing, MacScheme::HmacSha256, &body, &given);
    let verified = verify().await.unwrap();
    assert_eq!(verified.standing(), standing);
    assert_eq!(verified.digest(), Digest::of(&body));
    let refused = (Class::Unauthenticated, "signature_refused");
    assert_eq!(named(&verify().await.unwrap_err()), refused);
    let lost = (Class::Internal, "teller_failed");
    assert_eq!(named(&verify().await.unwrap_err()), lost);

    for (job, signed) in served.await.unwrap() {
        assert!(signed == body, "{} bytes", signed.len());
        let Job::Verify {
            binding,
            signature,
            scheme,
            ..
        } = job
        else {
            panic!("{job:?}")
        };
        assert_eq!(binding, kept.signing.binding);
        assert_eq!(
            (signature.as_str(), scheme),
            ("AQL_", MacScheme::HmacSha256)
        );
    }
}

#[tokio::test]
async fn a_client_no_home_has_bound_its_rows_to_asks_nothing_of_them() {
    let custody = Custody::new(Path::new("/nowhere"));
    let unbound = (Class::Internal, "credentials_not_kept");
    let given = PresentedMac::new(vec![1]);
    let standing = StandingId::mint(1, [3; 10]);
    let verified = custody.verify(standing, MacScheme::HmacSha256, b"", &given);
    assert_eq!(named(&verified.await.unwrap_err()), unbound);
    let masked = custody.mask(reader(), pieces([])).await;
    assert_eq!(named(&masked.map(drop).unwrap_err()), unbound);
    let begin = GrantStep::Begin;
    let begun = jobs::exchange(&custody, entry(), begin).await;
    assert_eq!(named(&begun.unwrap_err()), unbound);

    // A copy of it that was there before is bound with it.
    let copy = custody.clone();
    let nothing = FakeKept {
        disclosed: Vec::new(),
        ..FakeKept::default()
    };
    jobs::keeps(&custody, nothing);
    let masked = copy.mask(reader(), pieces([])).await;
    assert_eq!(
        named(&masked.map(drop).unwrap_err()),
        (Class::Internal, "nothing_disclosed")
    );
}

#[tokio::test]
async fn an_accounts_grant_is_begun_and_traded_and_renewed() {
    let step = async |step: GrantStep, answer: Answer| {
        let (path, served) = answering(answer);
        let (custody, _) = keeping(&path);
        let came_to = jobs::exchange(&custody, entry(), step).await;
        (came_to, served.await.unwrap())
    };
    let kept = FakeKept::default();
    let address = "104.18.6.192:443".parse().unwrap();

    let begun = Answer::Begun {
        attempt: Envelope("an attempt".to_owned()),
        challenge: "a challenge".to_owned(),
    };
    let (came_to, job) = step(GrantStep::Begin, begun.clone()).await;
    assert_eq!(came_to, Ok((begun, None)));
    let Job::Exchange { client, grant, .. } = job else {
        panic!("{job:?}")
    };
    assert_eq!((client, grant), (kept.client.clone(), Grant::Begin));

    let granted = Answer::Granted {
        envelope: Envelope("the tokens".to_owned()),
        expires_at: Some(17),
        scopes: Some(vec!["mail.read".to_owned()]),
    };
    let (path, served) = answering(granted.clone());
    let (custody, _) = keeping(&path);
    let code = GrantCode("4/0A".to_owned());
    let came_to = jobs::trade(&custody, &kept, code, address).await;
    let job = served.await.unwrap();
    let account = *kept.account.binding.clone();
    assert_eq!(came_to, Ok((granted.clone(), Some(account.clone()))));
    let Job::Exchange { grant, .. } = job else {
        panic!("{job:?}")
    };
    let asked = Grant::Code {
        code: GrantCode("4/0A".to_owned()),
        attempt: kept.attempt,
        redirect_uri: kept.redirect_uri,
        account: Box::new(account.clone()),
        address,
    };
    assert_eq!(grant, asked);

    // New tokens are the account's next revision.
    let revision = account.revision;
    let refresh = || GrantStep::Refresh { revision, address };
    let (came_to, job) = step(refresh(), granted.clone()).await;
    let next = prima::teller::Binding {
        revision: revision + 1,
        ..account
    };
    assert_eq!(came_to, Ok((granted, Some(next))));
    let Job::Exchange { grant, .. } = job else {
        panic!("{job:?}")
    };
    let account = kept.account;
    assert_eq!(grant, Grant::Refresh { account, address });

    let (why, sent) = (TellerRefusal::GrantRefused, true);
    let refused = step(refresh(), Answer::Refused { why, sent }).await;
    let refused = refused.0.unwrap_err();
    assert_eq!(named(&refused), (Class::SetupRequired, "grant_refused"));
}

/// These pieces, and then the end.
fn pieces<const N: usize>(pieces: [Raw; N]) -> Source<Raw> {
    Source::new(sanctum::testing::Listed(pieces.into()))
}

/// What is written as a test writes it, and ends when its sender is dropped.
struct Written(mpsc::Receiver<Raw>);

impl sanctum::Items<Raw> for Written {
    fn next(&mut self) -> prima::task::BoxFuture<'_, Option<Raw>> {
        Box::pin(self.0.recv())
    }
}

fn written_by_hand() -> (mpsc::Sender<Raw>, Source<Raw>) {
    let (write, written) = mpsc::channel(1);
    (write, Source::new(Written(written)))
}

/// All that is left of `body`, whole.
async fn read(body: &mut Source<Result<Vec<u8>, Refusal>>) -> Vec<u8> {
    let mut read = Vec::new();
    while let Some(piece) = body.next().await {
        read.extend(piece.unwrap());
    }
    read
}

impl Connection {
    /// Takes the job of a mask and says that it is ready.
    async fn masks(&mut self) -> Job {
        let job = self.job().await;
        self.write_frame(Answer::Masking.into()).await;
        job
    }

    /// Sends back what it is sent until that ends, and answers with what.
    /// A piece is acknowledged only once it has gone back.
    async fn echo(&mut self) -> Flow {
        let mut held = VecDeque::new();
        let mut over = None;
        loop {
            while let Some(chunk) = held.pop_front() {
                if self.exchange.room(End::Teller) < Vec::len(&chunk) {
                    held.push_front(chunk);
                    break;
                }
                let ack = self.owed.take(chunk.len());
                self.write_frame(Frame::Data(chunk)).await;
                if let Some(ack) = ack {
                    self.write_frame(ack.into()).await;
                }
            }
            if let Some(over) = over
                && held.is_empty()
            {
                return over;
            }
            match self.read_frame().await.expect("the home hung up") {
                Frame::Data(bytes) => held.push_back(bytes),
                Frame::Control(control) => match *control {
                    Control::Flow(flow @ (Flow::End | Flow::Cut)) => over = Some(flow),
                    Control::Flow(Flow::Ack { .. }) => {}
                    other => panic!("{other:?}"),
                },
            }
        }
    }
}

#[tokio::test]
async fn what_is_written_is_masked_as_it_comes_and_ends_as_it_ended() {
    for (last, over) in [(None, Flow::End), (Some(Raw::Cut), Flow::Cut)] {
        let (teller, path) = Teller::bind();
        let served = tokio::spawn(async move {
            let mut connection = teller.accept().await;
            let job = connection.masks().await;
            let over = connection.echo().await;
            connection.write_frame(Frame::Data(b"tail".to_vec())).await;
            connection.write_frame(Flow::End.into()).await;
            (job, over)
        });
        let (custody, kept) = keeping(&path);
        let (write, raw) = written_by_hand();
        let Masked { mut masked } = custody.mask(reader(), raw).await.unwrap();
        // Each piece is there before the next is written.
        for piece in [b"one".to_vec(), b"two".to_vec()] {
            write.send(Raw::Data(piece.clone())).await.unwrap();
            assert_eq!(masked.next().await, Some(Ok(piece)));
        }
        // One with nothing in it is none.
        write.send(Raw::Data(Vec::new())).await.unwrap();
        let ends = async {
            if let Some(last) = last {
                write.send(last).await.unwrap();
            }
            drop(write);
        };
        let ((), rest) = tokio::join!(ends, read(&mut masked));
        assert_eq!(rest, b"tail");
        assert_eq!(masked.next().await, None);
        let (job, ended) = served.await.unwrap();
        assert_eq!(ended, over);
        let asked = Job::Mask {
            generation: Generation::FIRST,
            disclosed: kept.disclosed,
        };
        assert_eq!(job, asked);
    }
}

/// How often it was asked for more, and the same piece each time.
struct Counted {
    asked: Arc<AtomicUsize>,
    left: usize,
}

impl sanctum::Items<Raw> for Counted {
    fn next(&mut self) -> prima::task::BoxFuture<'_, Option<Raw>> {
        Box::pin(async {
            if self.left == 0 {
                return None;
            }
            self.left -= 1;
            self.asked.fetch_add(1, Ordering::Relaxed);
            Some(Raw::Data(patterned(MAX_DATA_BYTES)))
        })
    }
}

#[tokio::test]
async fn a_long_mask_is_written_no_faster_than_it_is_read() {
    const PIECES: usize = 80;
    let credit = MAX_IN_FLIGHT_BYTES / MAX_DATA_BYTES;
    assert!(PIECES > 4 * credit);
    let (teller, path) = Teller::bind();
    let (took, mut taken) = mpsc::unbounded_channel();
    let served = tokio::spawn(async move {
        let mut connection = teller.accept().await;
        connection.masks().await;
        // As much as the home may send before any of it is acknowledged,
        // and no more comes.
        let mut held = 0;
        while held < MAX_IN_FLIGHT_BYTES {
            let frame = connection.read_frame().await;
            let Some(Frame::Data(bytes)) = frame else {
                panic!("{frame:?}")
            };
            held += bytes.len();
        }
        let more = tokio::time::timeout(Duration::from_millis(50), connection.read_frame()).await;
        assert!(more.is_err(), "{more:?}");
        took.send(()).unwrap();
        let ack = Flow::Ack { bytes: held as u64 };
        connection.write_frame(ack.into()).await;
        for _ in 0..credit {
            connection.data(&patterned(MAX_DATA_BYTES)).await;
        }
        let over = connection.echo().await;
        connection.write_frame(Flow::End.into()).await;
        over
    });

    let asked = Arc::new(AtomicUsize::new(0));
    let raw = Source::new(Counted {
        asked: asked.clone(),
        left: PIECES,
    });
    let (custody, _) = keeping(&path);
    let Masked { mut masked } = custody.mask(reader(), raw).await.unwrap();
    // Nothing is asked for until somebody reads.
    assert_eq!(asked.load(Ordering::Relaxed), 0);
    // Whoever reads stops waiting often, and nothing is lost by it.
    let first = loop {
        tokio::select! {
            piece = masked.next() => break piece,
            _ = tokio::time::sleep(Duration::from_millis(1)) => {
                // One more than is on its way is held for when there is room.
                assert!(asked.load(Ordering::Relaxed) <= credit + 1 || taken.try_recv().is_ok());
            }
        }
    };
    let mut read_back = first.unwrap().unwrap();
    read_back.extend(read(&mut masked).await);
    assert_eq!(served.await.unwrap(), Flow::End);
    assert_eq!(asked.load(Ordering::Relaxed), PIECES);
    let whole = patterned(MAX_DATA_BYTES).repeat(PIECES);
    assert!(read_back == whole, "{} bytes", read_back.len());
}

/// Far longer than a teller may be silent before it has answered.
const HOURS: Duration = Duration::from_secs(5 * 60 * 60);

#[tokio::test(start_paused = true)]
async fn a_mask_and_a_socket_outlive_any_silence_once_they_are_open() {
    let (teller, path) = Teller::bind();
    let served = tokio::spawn(async move {
        let mut mask = teller.accept().await;
        mask.masks().await;
        assert_eq!(mask.echo().await, Flow::End);
        mask.write_frame(Flow::End.into()).await;
        let mut socket = teller.accept().await;
        socket.signs_in().await;
        tokio::time::sleep(HOURS).await;
        socket.write_frame(Frame::Data(b"late".to_vec())).await;
        assert_eq!(
            socket.read_frame().await,
            Some(Frame::Data(b"later".to_vec()))
        );
        socket.write_frame(Flow::End.into()).await;
    });

    let (custody, _) = keeping(&path);
    let (write, raw) = written_by_hand();
    let Masked { mut masked } = custody.mask(reader(), raw).await.unwrap();
    let began = Instant::now();
    let later = async {
        tokio::time::sleep(HOURS).await;
        write.send(Raw::Data(b"at last".to_vec())).await.unwrap();
        drop(write);
    };
    let ((), read) = tokio::join!(later, read(&mut masked));
    assert_eq!(read, b"at last");
    assert!(began.elapsed() >= HOURS);

    let mut socket = signed_in(&path).await;
    let began = Instant::now();
    assert_eq!(socket.next().await, Some(Ok(b"late".to_vec())));
    assert!(began.elapsed() >= HOURS);
    tokio::time::sleep(HOURS).await;
    socket.send(b"later".to_vec()).await.unwrap();
    assert_eq!(socket.next().await, None);
    served.await.unwrap();
}

#[tokio::test(start_paused = true)]
async fn a_mask_and_a_socket_that_are_never_answered_are_given_up() {
    let (teller, path) = Teller::bind();
    let served = tokio::spawn(async move {
        for _ in 0..2 {
            let mut silent = teller.accept().await;
            silent.job().await;
            assert_eq!(silent.read_frame().await, None);
        }
        // Neither is asked a second time.
        let again = tokio::time::timeout(2 * RETRY_FOR, teller.accept()).await;
        assert!(again.is_err());
    });

    let (custody, _) = keeping(&path);
    let asked = Arc::new(AtomicUsize::new(0));
    let raw = Source::new(Counted {
        asked: asked.clone(),
        left: 1,
    });
    let began = Instant::now();
    let silent = custody.mask(reader(), raw).await;
    assert_eq!(named(&silent.map(drop).unwrap_err()), GONE);
    assert!(began.elapsed() >= QUIET_FOR && began.elapsed() < 2 * QUIET_FOR);
    // What was written was not asked for by a teller that was not ready.
    assert_eq!(asked.load(Ordering::Relaxed), 0);

    // A platform is given its own time on top, and may have been asked.
    let limit = QUIET_FOR + Duration::from_millis(upgrade().timeout_ms);
    let began = Instant::now();
    let silent = custody.socket(bots(), upgrade()).await;
    assert_eq!(named(&silent.map(drop).unwrap_err()), UNCERTAIN);
    assert!(began.elapsed() >= limit && began.elapsed() < 2 * limit);
    served.await.unwrap();
}

#[tokio::test(start_paused = true)]
async fn a_mask_whose_teller_comes_back_is_asked_again_with_nothing_lost() {
    let (teller, path) = Teller::bind();
    let served = tokio::spawn(async move {
        teller.accept().await.job().await;
        let mut back = teller.accept().await;
        back.masks().await;
        assert_eq!(back.echo().await, Flow::End);
        back.write_frame(Flow::End.into()).await;
    });
    let (custody, _) = keeping(&path);
    let raw = pieces([Raw::Data(b"all of it".to_vec())]);
    let Masked { mut masked } = custody.mask(reader(), raw).await.unwrap();
    assert_eq!(read(&mut masked).await, b"all of it");
    served.await.unwrap();
}

#[tokio::test]
async fn a_mask_ends_from_either_side_and_never_as_if_it_were_whole() {
    let (teller, path) = Teller::bind();
    let served = tokio::spawn(async move {
        // It goes away, refuses, and says that it is over before it was
        // sent all: each in the middle of what is written.
        let why = TellerRefusal::Internal;
        for last in [
            Vec::new(),
            written(Answer::Refused { why, sent: false }),
            written(Flow::End),
        ] {
            let mut connection = teller.accept().await;
            connection.masks().await;
            connection.read_frame().await;
            connection.write_unchecked(&last).await;
        }
        // Whoever reads lets go of it, and it is hung up on.
        let mut left = teller.accept().await;
        left.masks().await;
        assert_eq!(left.read_frame().await, None);
        // Refused before it is ready.
        let mut busy = teller.accept().await;
        busy.job().await;
        let why = TellerRefusal::Busy;
        busy.write_frame(Answer::Refused { why, sent: false }.into())
            .await;
    });

    let (custody, _) = keeping(&path);
    for failure in [GONE, (Class::Internal, "teller_failed"), BROKEN] {
        let (write, raw) = written_by_hand();
        let Masked { mut masked } = custody.mask(reader(), raw).await.unwrap();
        write.send(Raw::Data(b"some".to_vec())).await.unwrap();
        let failed = masked.next().await.unwrap().unwrap_err();
        assert_eq!(named(&failed), failure);
        assert_eq!(masked.next().await, None);
        // What was to be masked is let go of with it.
        assert!(write.is_closed());
    }
    let (write, raw) = written_by_hand();
    let masked = custody.mask(reader(), raw).await.unwrap();
    drop(masked);
    assert!(write.is_closed());
    let busy = custody.mask(reader(), pieces([])).await;
    assert_eq!(
        named(&busy.map(drop).unwrap_err()),
        (Class::RateLimited, "teller_busy")
    );
    served.await.unwrap();
}

// A socket.

fn upgrade() -> Upgrade {
    Upgrade {
        head: RequestHead {
            method: Method::Get,
            url: "https://gateway.example.com/?v=10".to_owned(),
            headers: vec![("sec-websocket-version".to_owned(), "13".to_owned())],
        },
        address: "162.159.135.234:443".parse().unwrap(),
        message: Template::parse(r#"{"d":{"token":"{}"}}"#).unwrap(),
        timeout_ms: 3_000,
    }
}

/// Permission to use a bot's token.
fn bots() -> Allowed {
    jobs::allowed(Generation::FIRST, &FakeKept::default().signing)
}

fn upgraded(status: u16) -> Answer {
    Answer::Head {
        status,
        headers: vec![("sec-websocket-accept".to_owned(), "yes".to_owned())],
    }
}

async fn opened(path: &Path) -> Relayed {
    let relayed = Custody::new(path).socket(bots(), upgrade()).await.unwrap();
    assert_eq!(relayed.status, 101);
    relayed
}

/// The same, once its message is asked for: from there on it takes the home's
/// own.
async fn signed_in(path: &Path) -> Relayed {
    let mut relayed = opened(path).await;
    relayed.inject().await.unwrap();
    relayed
}

impl Connection {
    /// Takes the job of a socket and says that it is open.
    async fn opens(&mut self) -> Job {
        let job = self.job().await;
        self.write_frame(upgraded(101).into()).await;
        job
    }

    /// The same, and hears that its message is asked for.
    async fn signs_in(&mut self) {
        self.opens().await;
        assert!(is(&self.read_frame().await, Flow::Inject));
    }
}

fn is(frame: &Option<Frame>, flow: Flow) -> bool {
    matches!(frame, Some(Frame::Control(control)) if **control == Control::Flow(flow))
}

#[tokio::test]
async fn a_socket_passes_bytes_both_ways_once_its_message_went() {
    let (teller, path) = Teller::bind();
    let served = tokio::spawn(async move {
        let mut connection = teller.accept().await;
        let job = connection.opens().await;
        connection.write_frame(Frame::Data(b"hello".to_vec())).await;
        let mut said = Vec::new();
        loop {
            let frame = connection.read_frame().await;
            let is_over = is(&frame, Flow::End);
            said.push(frame.expect("the home hung up"));
            if is_over {
                break;
            }
        }
        // The platform says why it hangs up after the home has ended.
        connection.write_frame(Frame::Data(b"bye".to_vec())).await;
        connection.write_frame(Flow::End.into()).await;
        (job, said)
    });

    let mut socket = opened(&path).await;
    assert_eq!(socket.headers[0].1, "yes");
    assert_eq!(socket.next().await, Some(Ok(b"hello".to_vec())));
    // Nothing goes before its message, which is none the worse for being
    // tried.
    let first = (Class::Conflict, "message_first");
    let early = socket.send(b"before".to_vec()).await.unwrap_err();
    assert_eq!(named(&early), first);
    assert_eq!(named(&socket.end().await.unwrap_err()), first);
    socket.inject().await.unwrap();
    // It goes once, and the socket is none the worse for being asked again.
    let spent = socket.inject().await.unwrap_err();
    assert_eq!(named(&spent), (Class::Conflict, "message_spent"));
    socket.send(b"after".to_vec()).await.unwrap();
    socket.end().await.unwrap();
    let over = (Class::Unavailable, "connection_over");
    assert_eq!(
        named(&socket.send(b"more".to_vec()).await.unwrap_err()),
        over
    );
    assert_eq!(socket.next().await, Some(Ok(b"bye".to_vec())));
    assert_eq!(socket.next().await, None);
    assert_eq!(named(&socket.end().await.unwrap_err()), over);

    let (job, said) = served.await.unwrap();
    let data = |bytes: &[u8]| Frame::Data(bytes.to_vec());
    let expected = [Flow::Inject.into(), data(b"after"), Flow::End.into()];
    assert_eq!(said, expected);
    let Held { binding, envelope } = FakeKept::default().signing;
    let Upgrade {
        head,
        address,
        message,
        timeout_ms,
    } = upgrade();
    let asked = Job::Socket {
        generation: Generation::FIRST,
        binding,
        envelope,
        head,
        address,
        message,
        timeout_ms,
    };
    assert_eq!(job, asked);
}

#[tokio::test]
async fn a_socket_holds_both_ends_to_their_credit() {
    let (teller, path) = Teller::bind();
    let (up, down) = (
        patterned(3 * MAX_IN_FLIGHT_BYTES + 11),
        patterned(2 * MAX_IN_FLIGHT_BYTES + 7),
    );
    let (sent, answered) = (up.clone(), down.clone());
    let served = tokio::spawn(async move {
        let mut connection = teller.accept().await;
        connection.signs_in().await;
        // All it may say before the home has read any, while the home waits
        // for room to say more itself.
        let (now, later) = answered.split_at(MAX_IN_FLIGHT_BYTES);
        for chunk in now.chunks(MAX_DATA_BYTES) {
            connection.write_frame(Frame::Data(chunk.to_vec())).await;
        }
        let request = connection.request().await;
        connection.respond(later).await;
        request
    });

    let mut socket = signed_in(&path).await;
    // It is waited for while there is no room, and what comes is kept.
    socket.send(up).await.unwrap();
    socket.end().await.unwrap();
    let mut read = Vec::new();
    while let Some(piece) = socket.next().await {
        read.extend(piece.unwrap());
    }
    assert!(read == down, "{} bytes", read.len());
    assert!(served.await.unwrap() == sent);
}

#[tokio::test]
async fn what_was_to_be_said_goes_out_though_nobody_waits_for_it() {
    let (teller, path) = Teller::bind();
    let body = patterned(MAX_IN_FLIGHT_BYTES + 3);
    let expected = body.clone();
    let (go, gone) = tokio::sync::oneshot::channel::<()>();
    let served = tokio::spawn(async move {
        let mut connection = teller.accept().await;
        connection.signs_in().await;
        gone.await.unwrap();
        let mut taken = Vec::new();
        while taken.len() < body.len() {
            let Some(Frame::Data(bytes)) = connection.read_frame().await else {
                panic!("the home hung up")
            };
            let ack = connection.owed.take(bytes.len());
            taken.extend(bytes);
            if let Some(ack) = ack {
                connection.write_frame(ack.into()).await;
            }
        }
        connection.write_frame(Flow::End.into()).await;
        taken
    });
    let mut socket = signed_in(&path).await;
    let saying = socket.send(expected.clone());
    let left = tokio::time::timeout(Duration::from_millis(20), saying).await;
    assert!(left.is_err(), "nobody has taken it");
    go.send(()).unwrap();
    assert_eq!(socket.next().await, None);
    assert!(served.await.unwrap() == expected);
}

#[tokio::test]
async fn a_socket_ends_from_either_side_and_is_told_of_once() {
    let (teller, path) = Teller::bind();
    let served = tokio::spawn(async move {
        // The platform did not open it.
        let mut refused = teller.accept().await;
        refused.job().await;
        refused.write_frame(upgraded(403).into()).await;
        refused.write_frame(Flow::End.into()).await;
        // The teller refuses it before and after it was open.
        let mut never = teller.accept().await;
        never.job().await;
        let why = TellerRefusal::AddressRefused;
        never
            .write_frame(Answer::Refused { why, sent: false }.into())
            .await;
        let mut echoed = teller.accept().await;
        echoed.opens().await;
        echoed.write_frame(Frame::Data(b"some".to_vec())).await;
        let why = TellerRefusal::CredentialEchoed;
        echoed
            .write_frame(Answer::Refused { why, sent: false }.into())
            .await;
        // It goes away with the socket open.
        let mut gone = teller.accept().await;
        gone.opens().await;
        gone.write_frame(Frame::Data(b"some".to_vec())).await;
        drop(gone);
        // It breaks the wire, and stays.
        let mut broken = teller.accept().await;
        broken.opens().await;
        broken.write_unchecked(&written(head())).await;
        while broken.read_frame().await.is_some() {}
        // The home lets go of it.
        let mut left = teller.accept().await;
        left.opens().await;
        assert_eq!(left.read_frame().await, None);
    });

    let custody = Custody::new(&path);
    let mut closed = custody.socket(bots(), upgrade()).await.unwrap();
    assert_eq!(closed.status, 403);
    let over = (Class::Unavailable, "connection_over");
    assert_eq!(named(&closed.send(b"?".to_vec()).await.unwrap_err()), over);
    assert_eq!(closed.next().await, None);

    let never = custody.socket(bots(), upgrade()).await;
    assert_eq!(
        named(&never.map(drop).unwrap_err()),
        (Class::Forbidden, "address_refused")
    );

    // What came before is read, and then why it ended.
    let mut echoed = opened(&path).await;
    assert_eq!(echoed.next().await, Some(Ok(b"some".to_vec())));
    let why = echoed.next().await.unwrap().unwrap_err();
    assert_eq!(named(&why), (Class::Internal, "credential_echoed"));
    assert_eq!(echoed.next().await, None);

    // Whoever is saying something is told, and so is whoever reads.
    for (before, failure) in [(Some(b"some".to_vec()), UNCERTAIN), (None, BROKEN)] {
        let mut socket = opened(&path).await;
        let mut said = socket.inject().await;
        let why = loop {
            if let Err(why) = said {
                break why;
            }
            said = socket.send(patterned(MAX_DATA_BYTES)).await;
        };
        assert_eq!(named(&why), failure);
        let late = socket.send(b"late".to_vec()).await.unwrap_err();
        assert_eq!(named(&late), over);
        if let Some(before) = before {
            assert_eq!(socket.next().await, Some(Ok(before)));
        }
        assert_eq!(named(&socket.next().await.unwrap().unwrap_err()), failure);
        assert_eq!(socket.next().await, None);
    }

    drop(opened(&path).await);
    served.await.unwrap();
}

#[tokio::test(start_paused = true)]
async fn a_provider_that_may_have_been_asked_is_not_asked_again() {
    let (teller, path) = Teller::bind();
    let served = tokio::spawn(async move {
        // An attempt that is drawn asks nobody, and is drawn again.
        teller.accept().await.job().await;
        let mut begun = teller.accept().await;
        begun.job().await;
        let answer = Answer::Begun {
            attempt: Envelope("an attempt".to_owned()),
            challenge: "a challenge".to_owned(),
        };
        begun.write_frame(answer.into()).await;
        // A refresh may have spent the token it was asked with.
        teller.accept().await.job().await;
        let again = tokio::time::timeout(2 * RETRY_FOR, teller.accept()).await;
        assert!(again.is_err(), "a grant was asked for again");
    });
    let (custody, _) = keeping(&path);
    let begin = GrantStep::Begin;
    assert!(jobs::exchange(&custody, entry(), begin).await.is_ok());
    let address = "104.18.6.192:443".parse().unwrap();
    let refresh = GrantStep::Refresh {
        revision: 1,
        address,
    };
    let lost = jobs::exchange(&custody, entry(), refresh).await;
    assert_eq!(named(&lost.unwrap_err()), UNCERTAIN);
    served.await.unwrap();
}

/// Another crate's test has a script in the place of a socket, and what
/// goes on behind an answer goes on there too.
#[tokio::test]
async fn a_script_masks_and_relays_as_a_teller_does() {
    let (silent, let_go) = FakeCustody::default()
        .answers_with(Ok(Answer::Masking), vec![b"[REDACTED]".to_vec()])
        .answers_with(Ok(upgraded(101)), vec![b"hello".to_vec()])
        .stalls(Some((Answer::Masking, Vec::new())));
    let custody = silent.custody();
    let data = |bytes: &[u8]| Frame::Data(bytes.to_vec());

    let raw = pieces([Raw::Data(b"s3cr3t".to_vec()), Raw::Cut]);
    let Masked { mut masked } = custody.mask(reader(), raw).await.unwrap();
    assert_eq!(read(&mut masked).await, b"[REDACTED]");
    assert_eq!(silent.heard(), [data(b"s3cr3t"), Flow::Cut.into()]);

    let mut socket = custody.socket(bots(), upgrade()).await.unwrap();
    assert_eq!(socket.next().await, Some(Ok(b"hello".to_vec())));
    socket.inject().await.unwrap();
    socket.send(b"beat".to_vec()).await.unwrap();
    assert_eq!(silent.heard()[2..], [Flow::Inject.into(), data(b"beat")]);
    assert_eq!(socket.next().await, None);
    let over = socket.send(b"late".to_vec()).await.unwrap_err();
    assert_eq!(named(&over), (Class::Unavailable, "connection_over"));

    let masked = custody.mask(reader(), pieces([])).await.unwrap();
    assert!(!let_go.is_cancelled());
    drop(masked);
    assert!(let_go.is_cancelled());
    let asked = silent.asked();
    assert!(matches!(asked[1].0, Job::Socket { .. }), "{asked:?}");
}
