// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Both ends of a stream as this end carries it on, and an end that a test
//! writes frame by frame.
#![expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]

use prima::locus::host_api::Callback;
use prima::locus::stream::{AGAIN_AFTER_MS, ENDS_AFTER_MS, GREETED_WITHIN_MS, Nothing};
use prima::testkit::{integer, vectors};
use proptest::prelude::*;
use tokio::io::{DuplexStream, ReadHalf, WriteHalf, duplex, split};
use tokio::task::JoinHandle;
use tokio::time::Instant;

use super::*;
use crate::testkit::locus::runtime::Pair;

/// Answers each question with its own bytes, at a status of 200.
fn echoes(asked: Asked) {
    tokio::spawn(async move {
        let mut exchange = asked.exchange;
        let body = exchange.whole(usize::MAX).await.unwrap();
        exchange.answers(200, Some(body.len()));
        exchange.sends(body).await.unwrap();
    });
}

/// The status and the bytes of an answer, and none where nobody can say.
async fn told(mut asked: Exchange) -> Option<(u16, Vec<u8>)> {
    let Heard::Answer(answer) = asked.next().await? else {
        panic!("an answer begins with its status")
    };
    Some((answer.status, asked.whole(usize::MAX).await?))
}

/// One end that a test writes and reads itself, of a stream whose other end
/// is the home's.
pub(crate) struct Raw {
    from: ReadHalf<DuplexStream>,
    to: WriteHalf<DuplexStream>,
    home: Line,
    over: JoinHandle<Over>,
}

impl Raw {
    pub(crate) fn new(answers: impl Fn(Asked) + Send + Sync + 'static) -> Self {
        let (here, there) = duplex(1 << 16);
        let home = Line::new(End::Home);
        let line = home.clone();
        let over = tokio::spawn(async move {
            let (from, to) = split(there);
            line.carries(from, to, answers).await
        });
        let (from, to) = split(here);
        Self {
            from,
            to,
            home,
            over,
        }
    }

    pub(crate) async fn says(&mut self, exchange: u32, says: Control) {
        let frame = Frame::Control { exchange, says };
        self.to.write_all(&frame.write().unwrap()).await.unwrap();
    }

    pub(crate) async fn opens(&mut self, exchange: u32, bytes: u64) {
        let op = "storage".to_owned();
        let header = None;
        let open = Open { op, bytes, header };
        self.says(exchange, Control::Open(open)).await;
    }

    pub(crate) async fn sends(&mut self, exchange: u32, bytes: usize) {
        let bytes = vec![b'x'; bytes];
        let frame = Frame::Data { exchange, bytes };
        self.to.write_all(&frame.write().unwrap()).await.unwrap();
    }

    /// The next frame that is no ping.
    pub(crate) async fn hears(&mut self) -> Frame {
        loop {
            let frame = read(&mut self.from).await.unwrap();
            let ping = Control::Ping(Nothing {});
            if !matches!(&frame, Frame::Control { says, .. } if *says == ping) {
                return frame;
            }
        }
    }
}

fn control(exchange: u32, says: Control) -> Frame {
    Frame::Control { exchange, says }
}

#[test]
fn what_is_asked_and_when_is_the_vectors_own() {
    let vectors = vectors("locus_stream");
    vectors.assert_sections(
        &["home_asks", "locus_asks", "timers_ms"],
        // The wire's own, which `prima::locus::stream` reads, and how a Locus
        // holds places back for what its runs are held by.
        &[
            "alpn",
            "bounds",
            "exporter_label",
            "fences",
            "frames",
            "frames_refused",
            "hello",
            "hellos_unverified",
            "label",
            "reserved",
            "streams",
            "version",
            "worker_hex",
        ],
    );
    let asks = vectors.texts("locus_asks");
    assert_eq!(asks.len(), Callback::ALL.len());
    assert!(asks.iter().all(|it| Callback::from_name(it).is_some()));
    let asked = vectors.texts("home_asks");
    for op in ["start", "kill", "pool"] {
        assert!(asked.contains(&op), "{op}");
    }
    let timers = vectors.section("timers_ms");
    for (name, ms) in [
        ("ping_every", PING_EVERY_MS),
        ("silent_for", SILENT_FOR_MS),
        ("ends_after", ENDS_AFTER_MS),
        ("greeted_within", GREETED_WITHIN_MS),
        ("again_after_least", AGAIN_AFTER_MS.0),
        ("again_after_most", AGAIN_AFTER_MS.1),
    ] {
        assert_eq!(integer(&timers[name]), ms, "{name}");
    }
}

#[tokio::test]
async fn an_answer_goes_to_who_asked_for_it_and_to_nobody_else() {
    // The last that is asked is answered first.
    let asked = Arc::new(Mutex::new(Vec::new()));
    let keeps = asked.clone();
    let pair = Pair::new(move |asked| keeps.lock().unwrap().push(asked), echoes);
    let of = |n: usize| format!("{n}:{}", "x".repeat(n * 700)).into_bytes();
    let theirs: Vec<_> = (0..60)
        .map(|n| pair.locus.opens("storage", Some("h"), of(n)).unwrap())
        .collect();
    let ours: Vec<_> = (100..160)
        .map(|n| pair.home.opens("start", None, of(n)).unwrap())
        .collect();
    while asked.lock().unwrap().len() < theirs.len() {
        tokio::task::yield_now().await;
    }
    let mut asked = std::mem::take(&mut *asked.lock().unwrap());
    asked.reverse();
    asked.into_iter().for_each(echoes);
    for (n, asked) in theirs.into_iter().enumerate() {
        assert_eq!(told(asked).await, Some((200, of(n))));
    }
    for (n, asked) in ours.into_iter().enumerate() {
        assert_eq!(told(asked).await, Some((200, of(n + 100))));
    }
}

#[tokio::test]
async fn an_exchange_nobody_reads_on_holds_up_no_other() {
    const MANY: usize = 6 * 1024 * 1024;
    let sent = Arc::new(Mutex::new(0));
    let counts = sent.clone();
    let pair = Pair::new(
        move |asked| {
            let counts = counts.clone();
            tokio::spawn(async move {
                let exchange = asked.exchange;
                exchange.answers(200, None);
                if asked.open.op != "slow" {
                    exchange.sends(vec![7; MANY]).await.unwrap();
                    exchange.ends().await.unwrap();
                    return;
                }
                while exchange.sends(vec![8; MAX_DATA_BYTES]).await.is_ok() {
                    *counts.lock().unwrap() += MAX_DATA_BYTES;
                }
            });
        },
        drop,
    );
    let mut slow: Vec<_> = (0..20)
        .map(|_| pair.locus.opens("slow", None, Vec::new()).unwrap())
        .collect();
    for _ in 0..3 {
        let quick = pair.locus.opens("quick", None, Vec::new()).unwrap();
        let (status, bytes) = told(quick).await.unwrap();
        assert_eq!((status, bytes.len()), (200, MANY));
    }
    // Each sent what it may before anybody read any of it, and no more.
    let most = slow.len() * EXCHANGE_CREDIT as usize;
    while *sent.lock().unwrap() < most {
        tokio::task::yield_now().await;
    }
    for _ in 0..1_000 {
        tokio::task::yield_now().await;
    }
    assert_eq!(*sent.lock().unwrap(), most);
    // The first goes on once its own is read.
    let first = &mut slow[0];
    let mut read = 0;
    while read < 2 * EXCHANGE_CREDIT as usize {
        if let Heard::Bytes(bytes) = first.next().await.unwrap() {
            read += bytes.len();
        }
    }
}

#[tokio::test]
async fn what_is_sent_waits_for_credit_and_for_nothing_else() {
    let mut raw = Raw::new(|asked| {
        tokio::spawn(async move {
            asked.exchange.answers(200, Some(300_000));
            asked.exchange.sends(vec![7; 300_000]).await.unwrap();
        });
    });
    raw.opens(2, 0).await;
    let answer = Answer {
        status: 200,
        bytes: Some(300_000),
    };
    assert_eq!(raw.hears().await, control(2, Control::Answer(answer)));
    let mut came = 0;
    while came < EXCHANGE_CREDIT as usize {
        let Frame::Data { exchange: 2, bytes } = raw.hears().await else {
            panic!("its bytes are next")
        };
        assert!(bytes.len() <= MAX_DATA_BYTES);
        came += bytes.len();
    }
    assert_eq!(came, EXCHANGE_CREDIT as usize);
    let more = timeout(Duration::from_millis(50), raw.hears()).await;
    assert!(more.is_err(), "{more:?}");
    raw.says(2, Control::credit(10)).await;
    let ten = Frame::Data {
        exchange: 2,
        bytes: vec![7; 10],
    };
    assert_eq!(raw.hears().await, ten);
}

#[tokio::test]
async fn an_end_that_sends_past_its_credit_is_let_go_of() {
    let mut raw = Raw::new(|asked| {
        // It reads none of it.
        tokio::spawn(async move { asked.exchange.gone.cancelled().await });
    });
    raw.opens(2, 1 << 20).await;
    for _ in 0..EXCHANGE_CREDIT as usize / MAX_DATA_BYTES {
        raw.sends(2, MAX_DATA_BYTES).await;
    }
    raw.sends(2, 1).await;
    assert_eq!(raw.over.await.unwrap(), Over::Broken(Broken::PastCredit));
}

#[tokio::test]
async fn an_answer_may_come_before_all_that_was_asked() {
    let pair = Pair::new(
        |asked| {
            tokio::spawn(async move {
                asked.exchange.answers(413, Some(3));
                asked.exchange.sends(b"no.".to_vec()).await.unwrap();
            });
        },
        drop,
    );
    // Far more than may be sent of it before any is read.
    for _ in 0..40 {
        let long = vec![b'x'; 4 * EXCHANGE_CREDIT as usize];
        let asked = pair.locus.opens("storage", None, long).unwrap();
        assert_eq!(told(asked).await, Some((413, b"no.".to_vec())));
    }
}

#[tokio::test]
async fn one_that_is_let_go_of_is_told_to_whoever_answers_it() {
    let (tells, mut told_of) = mpsc::unbounded_channel();
    let pair = Pair::new(
        move |asked| {
            let tells = tells.clone();
            tokio::spawn(async move {
                asked.exchange.gone.cancelled().await;
                let is_over = asked.exchange.sends(b"late".to_vec()).await;
                tells.send((asked.open.op, is_over)).unwrap();
            });
        },
        echoes,
    );
    let stays = pair.locus.opens("stays", None, Vec::new()).unwrap();
    drop(pair.locus.opens("goes", None, Vec::new()).unwrap());
    let goes = ("goes".to_owned(), Err(Over::Lost));
    assert_eq!(told_of.recv().await, Some(goes));
    assert!(told_of.try_recv().is_err());
    // The stream goes on, and what stays with it.
    let asked = pair.home.opens("start", None, b"more".to_vec()).unwrap();
    assert_eq!(told(asked).await, Some((200, b"more".to_vec())));
    drop(stays);
    assert!(told_of.recv().await.is_some());
}

#[tokio::test]
async fn one_that_nobody_can_answer_is_told_so() {
    // Before a word of it, once it began, and in the middle of it.
    for said in 0..3 {
        let pair = Pair::new(
            move |asked| {
                tokio::spawn(async move {
                    if said > 0 {
                        asked.exchange.answers(200, Some(10));
                    }
                    if said > 1 {
                        asked.exchange.sends(b"half.".to_vec()).await.unwrap();
                    }
                });
            },
            drop,
        );
        let asked = pair.locus.opens("storage", None, Vec::new()).unwrap();
        assert_eq!(told(asked).await, None, "{said}");
    }
}

#[tokio::test]
async fn a_stream_that_is_lost_takes_all_that_is_open_with_it() {
    let (tells, mut told_of) = mpsc::unbounded_channel();
    let mut raw = Raw::new(move |asked| {
        let tells = tells.clone();
        tokio::spawn(async move {
            asked.exchange.gone.cancelled().await;
            tells.send(asked.open.op).unwrap();
        });
    });
    let asked = raw.home.opens("start", None, b"it".to_vec()).unwrap();
    raw.opens(2, 5).await;
    // It was heard: what was asked is on its way.
    raw.hears().await;
    raw.hears().await;
    let Raw { from, to, .. } = raw;
    drop((from, to));
    assert_eq!(told(asked).await, None);
    assert_eq!(told_of.recv().await.as_deref(), Some("storage"));
    assert_eq!(raw.over.await.unwrap(), Over::Lost);
    assert!(raw.home.opens("start", None, Vec::new()).is_none());
}

#[tokio::test(start_paused = true)]
async fn an_end_that_says_nothing_is_given_up_in_time_and_one_that_does_is_not() {
    let mut raw = Raw::new(drop);
    let began = Instant::now();
    // Every so often it is said that this end is there.
    for nth in 1..=6 {
        let ping = read(&mut raw.from).await.unwrap();
        assert_eq!(ping, control(0, Control::PING));
        assert_eq!(began.elapsed(), PING_EVERY * nth);
        raw.says(0, Control::PING).await;
    }
    let since = Instant::now();
    assert_eq!(raw.over.await.unwrap(), Over::Silent);
    assert_eq!(since.elapsed(), SILENT_FOR);
}

#[tokio::test]
async fn an_end_that_says_what_has_no_place_is_let_go_of() {
    for (frame, why) in [
        (control(1, Control::CANCEL), Broken::OutOfOrder),
        (control(2, Control::END), Broken::OutOfOrder),
        (control(0, Control::credit(1)), Broken::PastCredit),
    ] {
        let mut raw = Raw::new(drop);
        raw.to.write_all(&frame.write().unwrap()).await.unwrap();
        assert_eq!(raw.over.await.unwrap(), Over::Broken(why));
    }
    // What is no frame is none as soon as its head says so.
    for (head, why) in [
        (*b"\x00\x01\x00\x06c\x00\x00\x00\x01", Broken::Length),
        (*b"\x00\x00\x00\x06x\x00\x00\x00\x01", Broken::UnknownKind),
    ] {
        let mut raw = Raw::new(drop);
        raw.to.write_all(&head).await.unwrap();
        assert_eq!(raw.over.await.unwrap(), Over::Broken(why));
    }
}

#[tokio::test]
async fn an_end_opens_as_many_as_it_may_and_one_more_once_one_is_over() {
    let pair = Pair::new(
        |asked| {
            tokio::spawn(async move { asked.exchange.gone.cancelled().await });
        },
        drop,
    );
    let opens = || pair.locus.opens("storage", None, Vec::new());
    let mut open: Vec<_> = (0..MAX_EXCHANGES).map(|_| opens().unwrap()).collect();
    assert!(opens().is_none());
    open.pop();
    assert!(opens().is_some());
}

/// One exchange as a case has it: who asks, how much, and how the answer
/// comes.
#[derive(Debug, Clone)]
struct Asks {
    by_home: bool,
    asks: usize,
    answers: usize,
    /// Whether its length is said first.
    says_length: bool,
    /// In pieces of so much.
    piece: usize,
}

fn asks() -> impl Strategy<Value = Asks> {
    let much = || {
        prop_oneof![
            Just(0),
            1..100usize,
            30_000..40_000usize,
            200_000..600_000usize
        ]
    };
    (
        any::<bool>(),
        much(),
        much(),
        any::<bool>(),
        1_000..70_000usize,
    )
        .prop_map(|(by_home, asks, answers, says_length, piece)| Asks {
            by_home,
            asks,
            answers,
            says_length,
            piece,
        })
}

/// Bytes of which each place says where it is.
fn bytes(of: usize, seed: u8) -> Vec<u8> {
    let at = |at: usize| (at % 251) as u8 ^ seed;
    (0..of).map(at).collect()
}

fn answers_as(all: Vec<Asks>) -> impl Fn(Asked) + Send + Sync + 'static {
    move |asked| {
        let nth: usize = asked.open.op.parse().unwrap();
        let (asks, seed) = (all[nth].clone(), nth as u8);
        tokio::spawn(async move {
            let mut exchange = asked.exchange;
            assert_eq!(asked.open.bytes, asks.asks as u64);
            let body = exchange.whole(asks.asks).await.unwrap();
            assert!(body == bytes(asks.asks, seed), "its own question");
            exchange.answers(200, asks.says_length.then_some(asks.answers));
            for piece in bytes(asks.answers, !seed).chunks(asks.piece) {
                exchange.sends(piece.to_vec()).await.unwrap();
            }
            if !asks.says_length {
                exchange.ends().await.unwrap();
            }
        });
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(24))]

    /// Whatever goes on at once, each question and each answer is whole and
    /// its own.
    #[test]
    fn every_byte_of_every_exchange_comes_to_it(all in proptest::collection::vec(asks(), 1..24)) {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_time()
            .build()
            .unwrap();
        runtime.block_on(async {
            let pair = Pair::new(answers_as(all.clone()), answers_as(all.clone()));
            let going: Vec<_> = all
                .iter()
                .cloned()
                .enumerate()
                .map(|(nth, asks)| {
                    let line = if asks.by_home { &pair.home } else { &pair.locus };
                    let body = bytes(asks.asks, nth as u8);
                    let asked = line.opens(&nth.to_string(), None, body).unwrap();
                    tokio::spawn(async move {
                        let (status, answer) = told(asked).await.unwrap();
                        assert_eq!(status, 200);
                        assert!(answer == bytes(asks.answers, !(nth as u8)), "its own answer");
                    })
                })
                .collect();
            for going in going {
                going.await.unwrap();
            }
        });
    }
}
