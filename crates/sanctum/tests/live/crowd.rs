// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! As much at once as a home asks of its teller, with nobody there who takes
//! what comes of it: all of it is held in the memory the teller has, and
//! nobody else is held up.

use prima::teller::{
    Control, End, Exchange, FRAME_HEAD_BYTES, Flow, Frame, FrameKind, Job, MAX_DATA_BYTES,
};
use tokio::net::UnixStream;
use tokio::sync::Mutex;
use tokio::task::JoinHandle;
use tokio::time::timeout;

use super::*;

const SECRET: &str = "sk-canary-0123456789";

/// How many requests a home sends at once, and how many of its sessions are
/// masked (`opus::places`).
const ASKS: usize = 200;
const SESSIONS: usize = 200;

/// The most each crowd may have by itself, and the most all of them may, of the
/// 128 MiB the teller is ended past (`deploy/v2/docker-compose.yml`).
const MOST_OF_SESSIONS: u64 = 48 * MIB;
const MOST_OF_ASKS: u64 = 80 * MIB;
const MOST: u64 = 112 * MIB;
const MIB: u64 = 1024 * 1024;

/// One crowd is measured at a time.
static ALONE: Mutex<()> = Mutex::const_new(());

/// The home's end of a connection that says all it may, and takes nothing.
struct Heedless {
    stream: UnixStream,
    exchange: Exchange,
    /// How many bytes of data it said.
    said: usize,
}

impl Heedless {
    async fn asks(rig: &Rig, job: Job) -> Self {
        let stream = UnixStream::connect(rig.teller.socket()).await.unwrap();
        let mut asked = Self {
            stream,
            exchange: Exchange::new(),
            said: 0,
        };
        asked.say(job).await;
        asked
    }

    async fn say(&mut self, frame: impl Into<Frame>) {
        let frame = frame.into();
        self.exchange.pass(End::Home, &frame).unwrap();
        let bytes = frame.write().unwrap();
        self.stream.write_all(&bytes).await.unwrap();
    }

    async fn hear(&mut self) -> Frame {
        let mut head = [0; FRAME_HEAD_BYTES];
        self.stream.read_exact(&mut head).await.unwrap();
        let (kind, length) = FrameKind::read(head).unwrap();
        let mut payload = vec![0; length];
        self.stream.read_exact(&mut payload).await.unwrap();
        let frame = Frame::read(kind, payload).unwrap();
        self.exchange.pass(End::Teller, &frame).unwrap();
        frame
    }

    /// Says as much as there is credit for. One that `hears` whether there is
    /// more says that, too, and never that it took anything itself.
    async fn fill(mut self, hears: bool) -> Self {
        loop {
            while self.exchange.room(End::Home) >= MAX_DATA_BYTES {
                self.say(Frame::Data(vec![b'x'; MAX_DATA_BYTES])).await;
                self.said += MAX_DATA_BYTES;
            }
            let quiet = Duration::from_secs(1);
            if !hears || timeout(quiet, self.hear()).await.is_err() {
                return self;
            }
        }
    }
}

/// All of `crowd` once none of them can say any more, for as long as they are
/// kept.
async fn stand_still(crowd: Vec<JoinHandle<Heedless>>) -> Vec<Heedless> {
    let mut still = Vec::new();
    for one in crowd {
        still.push(one.await.unwrap());
    }
    // What was said last is taken by now.
    tokio::time::sleep(Duration::from_millis(200)).await;
    still
}

/// So many sessions of what `held` is disclosed to, each of which writes all it
/// can.
async fn writes(rig: &Rig, held: &Held, many: usize) -> Vec<JoinHandle<Heedless>> {
    let mut crowd = Vec::new();
    for nth in 0..many {
        let mask = Job::Mask {
            generation: OPENING,
            disclosed: vec![held.clone()],
        };
        let mut one = Heedless::asks(rig, mask).await;
        let masking = Control::Answer(Answer::Masking);
        assert_eq!(one.hear().await, Frame::Control(Box::new(masking)));
        crowd.push(tokio::spawn(one.fill(nth % 2 == 0)));
    }
    crowd
}

/// One request to `address` with a body of so many `bytes`.
async fn sends(rig: &Rig, held: &Held, address: SocketAddr, bytes: u64) -> Heedless {
    let scheme = match held.binding.destination.scheme {
        Scheme::Https => "https",
        Scheme::Http => "http",
    };
    let Attach {
        head, placement, ..
    } = request(scheme, address.port(), address, "");
    let send = Job::Send {
        generation: OPENING,
        binding: held.binding.clone(),
        envelope: held.envelope.clone(),
        head,
        address,
        placement,
        field: None,
        limits: SendLimits {
            request_bytes: bytes,
            response_bytes: 1 << 30,
            timeout_ms: 60_000,
        },
    };
    Heedless::asks(rig, send).await
}

/// Each session there may be writes all it can, and three alone are read. They
/// go on as if they were the only ones.
#[tokio::test]
async fn every_session_may_be_unread_and_those_that_are_read_go_on() {
    let _alone = ALONE.lock().await;
    let rig = Rig::start(&[]).await;
    let key = disclosable(binding(CredentialKind::ApiKey, 80));
    let held = rig.hold(&key, &format!(r#"{{"value":"{SECRET}"}}"#)).await;
    let _still = stand_still(writes(&rig, &held, MAX_SESSIONS - 3).await).await;

    let custody = rig.keeping(FakeKept {
        disclosed: vec![held],
        ..FakeKept::default()
    });
    let line = format!("{}{SECRET}\n", "y".repeat(1_000));
    let read = async || {
        let lines = std::iter::repeat_n(Raw::Data(line.clone().into_bytes()), 1_000);
        let mut out = custody.mask(reader(), pieces(lines)).await.unwrap();
        read(&mut out.masked).await
    };
    let masked = line.replace(SECRET, "[REDACTED]").repeat(1_000);
    let all = async { tokio::join!(read(), read(), read()) };
    let (one, other, third) = timeout(Duration::from_secs(20), all).await.unwrap();
    assert!([one, other, third].iter().all(|it| *it == masked));
    let had = rig.teller.had_at_most();
    assert!(had < MOST_OF_SESSIONS, "it had {had} bytes");
}

/// A home sends as many large requests as it may, over TLS, to somebody who
/// takes none of them. Then all of its sessions are unread, too.
#[tokio::test]
async fn every_upload_may_stand_still_and_every_session_beside_them() {
    let _alone = ALONE.lock().await;
    let authority = Authority::new();
    let rig = Rig::start(&[&authority.root()]).await;
    let (address, at) = free_address().await;
    let _upstream = authority.stalls(at);
    let mut key = disclosable(binding(CredentialKind::ApiKey, address.port()));
    key.destination.scheme = Scheme::Https;
    let held = rig.hold(&key, &format!(r#"{{"value":"{SECRET}"}}"#)).await;
    let mut crowd = Vec::new();
    for _ in 0..ASKS {
        let one = sends(&rig, &held, address, 1 << 30).await;
        crowd.push(tokio::spawn(one.fill(true)));
    }
    let uploads = stand_still(crowd).await;
    // Each went out as far as it could, past what the teller itself holds.
    let least = uploads.iter().map(|one| one.said).min().unwrap();
    assert!(least > 4 * MAX_IN_FLIGHT_BYTES, "one said {least} bytes");
    let had = rig.teller.had_at_most();
    assert!(had < MOST_OF_ASKS, "of the uploads it had {had} bytes");

    let _sessions = stand_still(writes(&rig, &held, SESSIONS).await).await;
    // It keeps what somebody enters meanwhile.
    rig.hold(&key, r#"{"value":"sk-2"}"#).await;
    let had = rig.teller.had_at_most();
    assert!(had < MOST, "of both it had {had} bytes");
}

/// As many large answers as a home may ask for come at once, and nobody reads
/// them.
#[tokio::test]
async fn every_answer_may_be_unread() {
    let _alone = ALONE.lock().await;
    let upstream = TcpListener::bind((own_address(), 0)).await.unwrap();
    let address = upstream.local_addr().unwrap();
    let rig = Rig::start(&[]).await;
    let key = binding(CredentialKind::ApiKey, address.port());
    let held = rig.hold(&key, &format!(r#"{{"value":"{SECRET}"}}"#)).await;
    let (mut asked, mut answers) = (Vec::new(), Vec::new());
    for _ in 0..ASKS {
        let mut one = sends(&rig, &held, address, 0).await;
        one.say(Flow::End).await;
        asked.push(one);
        let came = timeout(Duration::from_secs(5), upstream.accept()).await;
        let (mut stream, _) = came.expect("the teller asks no more").unwrap();
        answers.push(tokio::spawn(async move {
            let head = "HTTP/1.1 200 OK\r\ncontent-length: 999999999\r\n\r\n";
            stream.write_all(head.as_bytes()).await.unwrap();
            while stream.write_all(&[b'x'; 65_536]).await.is_ok() {}
        }));
    }
    tokio::time::sleep(Duration::from_secs(1)).await;
    rig.hold(&key, r#"{"value":"sk-2"}"#).await;
    let had = rig.teller.had_at_most();
    assert!(had < MOST_OF_ASKS, "it had {had} bytes");
    answers.iter().for_each(JoinHandle::abort);
}
