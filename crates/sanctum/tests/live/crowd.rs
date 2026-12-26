// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! As much at once as a home asks of its teller, with nobody there who takes
//! what comes of it: all of it is held in the memory the teller has, and
//! nobody else is held up.

use prima::teller::{
    Control, End, Exchange, FRAME_HEAD_BYTES, Flow, Frame, FrameKind, Job, MAX_DATA_BYTES,
};
use tokio::net::UnixStream;
use tokio::task::JoinHandle;
use tokio::time::timeout;

use super::*;

const SECRET: &str = "sk-canary-0123456789";

/// What two people may ask their home's teller for at once (`opus::places`).
const ASKS: usize = 2 * 64;

/// The most a crowd may have of the 64 MiB the teller is ended past.
const MOST: u64 = 48 * 1024 * 1024;

/// The home's end of a connection that says all it may, and takes nothing.
struct Heedless {
    stream: UnixStream,
    exchange: Exchange,
}

impl Heedless {
    async fn asks(rig: &Rig, job: Job) -> Self {
        let stream = UnixStream::connect(rig.teller.socket()).await.unwrap();
        let exchange = Exchange::new();
        let mut asked = Self { stream, exchange };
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
            }
            let quiet = Duration::from_millis(200);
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

/// Each session there may be writes all it can, and three alone are read. They
/// go on as if they were the only ones.
#[tokio::test]
async fn every_session_may_be_unread_and_those_that_are_read_go_on() {
    let rig = Rig::start(&[]).await;
    let key = disclosable(binding(CredentialKind::ApiKey, 80));
    let held = rig.hold(&key, &format!(r#"{{"value":"{SECRET}"}}"#)).await;
    let mut crowd = Vec::new();
    for nth in 0..MAX_SESSIONS - 3 {
        let mask = Job::Mask {
            generation: OPENING,
            disclosed: vec![held.clone()],
        };
        let mut one = Heedless::asks(&rig, mask).await;
        let masking = Control::Answer(Answer::Masking);
        assert_eq!(one.hear().await, Frame::Control(Box::new(masking)));
        crowd.push(tokio::spawn(one.fill(nth % 2 == 0)));
    }
    let _still = stand_still(crowd).await;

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
    assert!(had < MOST, "it had {had} bytes");
}

/// Two people send as many large requests as they may to somebody who takes
/// none of them, and then ask for as many large answers that nobody reads.
/// Neither keeps the teller from its other jobs.
#[tokio::test]
async fn every_request_may_stand_still_and_the_others_go_on() {
    let upstream = TcpListener::bind((own_address(), 0)).await.unwrap();
    let address = upstream.local_addr().unwrap();
    for length in [1 << 30, 0] {
        let rig = Rig::start(&[]).await;
        let key = binding(CredentialKind::ApiKey, address.port());
        let held = rig.hold(&key, &format!(r#"{{"value":"{SECRET}"}}"#)).await;
        let (mut crowd, mut taken) = (Vec::new(), Vec::new());
        for _ in 0..ASKS {
            let attach = request("http", address.port(), address, "");
            let mut one = Heedless::asks(
                &rig,
                Job::Send {
                    generation: OPENING,
                    binding: held.binding.clone(),
                    envelope: held.envelope.clone(),
                    head: attach.head,
                    address,
                    placement: attach.placement,
                    field: None,
                    limits: SendLimits {
                        request_bytes: length,
                        response_bytes: 1 << 30,
                        timeout_ms: 60_000,
                    },
                },
            )
            .await;
            if length == 0 {
                one.say(Flow::End).await;
            }
            crowd.push(tokio::spawn(async move {
                if length == 0 {
                    one
                } else {
                    one.fill(true).await
                }
            }));
            let came = timeout(Duration::from_secs(5), upstream.accept()).await;
            let (mut stream, _) = came.expect("the teller asks no more").unwrap();
            taken.push(tokio::spawn(async move {
                if length == 0 {
                    let head = "HTTP/1.1 200 OK\r\ncontent-length: 999999999\r\n\r\n";
                    stream.write_all(head.as_bytes()).await.unwrap();
                    while stream.write_all(&[b'x'; 65_536]).await.is_ok() {}
                }
                std::future::pending::<()>().await;
            }));
        }
        let _still = stand_still(crowd).await;
        // It keeps what somebody enters meanwhile.
        rig.hold(&key, r#"{"value":"sk-2"}"#).await;
        let had = rig.teller.had_at_most();
        assert!(had < MOST, "of {length} bytes each: it had {had}");
        taken.iter().for_each(JoinHandle::abort);
    }
}
