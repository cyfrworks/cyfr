// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Both ends of a stream as this end carries it on, and an end that a test
//! writes frame by frame.
#![expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]

use prima::locus::host_api::Callback;
use prima::locus::stream::{AGAIN_AFTER_MS, CONNECTION_CREDIT, GREETED_WITHIN_MS, Nothing};
use prima::task::BoxFuture;
use prima::testkit::{integer, vectors};
use proptest::prelude::*;
use tokio::io::{DuplexStream, ReadHalf, WriteHalf, duplex, split};
use tokio::sync::mpsc;
use tokio::task::JoinHandle;
use tokio::time::Instant;

use super::*;
use crate::testkit::locus::runtime::Pair;

/// Whoever answers in a test, each question in a task of its own.
#[derive(Clone, Default)]
pub(crate) struct Answerers(Arc<Mutex<Vec<JoinHandle<()>>>>);

impl Answerers {
    pub(crate) fn by<F, W>(&self, work: F) -> impl Fn(Asked) + Send + Sync + 'static + use<F, W>
    where
        F: Fn(Asked) -> W + Send + Sync + 'static,
        W: Future<Output = ()> + Send + 'static,
    {
        let all = self.0.clone();
        move |asked| all.lock().unwrap().push(tokio::spawn(work(asked)))
    }

    /// Ready once each is through, and fails where one of them did.
    pub(crate) async fn are_through(self) {
        let all = std::mem::take(&mut *self.0.lock().unwrap());
        for one in all {
            one.await.unwrap();
        }
    }
}

/// Answerers a question with its own bytes, at a status of 200.
async fn echoes(asked: Asked) {
    let mut exchange = asked.exchange;
    let body = exchange.whole(usize::MAX).await.unwrap();
    exchange.answers(200, Some(body.len()));
    exchange.sends(body).await.unwrap();
}

/// Is there until who asked is not.
async fn stays(asked: Asked) {
    asked.exchange.gone.cancelled().await;
}

/// How much is here that nobody took, and how much room that has.
fn unread(line: &Line) -> (usize, usize) {
    let state = line.0.state();
    let of = |of: fn(&Vec<u8>) -> usize| state.its.values().map(|its| of(&its.bytes)).sum();
    (of(Vec::len), of(Vec::capacity))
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
    let (keeps, answers) = (asked.clone(), Answerers::default());
    let pair = Pair::new(
        move |asked| keeps.lock().unwrap().push(asked),
        answers.by(echoes),
    );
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
    asked.into_iter().for_each(answers.by(echoes));
    for (n, asked) in theirs.into_iter().enumerate() {
        assert_eq!(told(asked).await, Some((200, of(n))));
    }
    for (n, asked) in ours.into_iter().enumerate() {
        assert_eq!(told(asked).await, Some((200, of(n + 100))));
    }
    answers.are_through().await;
}

/// As many as may be open stand still, some of them once they were read on for
/// a while, and one more goes on however much it brings.
#[tokio::test]
async fn an_exchange_nobody_reads_on_holds_up_no_other_and_takes_no_more_room() {
    const MANY: usize = 6 * 1024 * 1024;
    let answers = Answerers::default();
    let sends = |asked: Asked| async move {
        let exchange = asked.exchange;
        exchange.answers(200, None);
        if asked.open.op == "quick" {
            exchange.sends(vec![7; MANY]).await.unwrap();
            exchange.ends().await.unwrap();
        } else {
            while exchange.sends(vec![8; MAX_DATA_BYTES]).await.is_ok() {}
        }
    };
    let pair = Pair::new(answers.by(sends), drop);
    let mut slow: Vec<_> = (1..MAX_EXCHANGES)
        .map(|_| pair.locus.opens("slow", None, Vec::new()).unwrap())
        .collect();
    // These were read so far that each may have the most there is.
    for slow in &mut slow[..40] {
        let mut read = 0;
        while read < 4 * EXCHANGE_CREDIT as usize {
            if let Heard::Bytes(bytes) = slow.next().await.unwrap() {
                read += bytes.len();
            }
            let (bytes, room) = unread(&pair.locus);
            assert!(bytes <= CONNECTION_CREDIT as usize, "{bytes}");
            assert!(room <= 2 * CONNECTION_CREDIT as usize, "{room}");
        }
    }
    for _ in 0..3 {
        let mut quick = pair.locus.opens("quick", None, Vec::new()).unwrap();
        let mut read = 0;
        while let Some(heard) = quick.next().await {
            if let Heard::Bytes(bytes) = heard {
                read += bytes.len();
            }
            assert!(unread(&pair.locus).0 <= CONNECTION_CREDIT as usize);
        }
        assert_eq!(read, MANY);
    }
    // What stood still goes on once it is read.
    let last = slow.last_mut().unwrap();
    assert!(matches!(last.next().await, Some(Heard::Answer(_))));
    let mut read = 0;
    while read < 2 * EXCHANGE_CREDIT as usize {
        if let Heard::Bytes(bytes) = last.next().await.unwrap() {
            read += bytes.len();
        }
    }
    drop(slow);
    answers.are_through().await;
}

/// However few bytes each frame has, they take the room of their number.
#[tokio::test]
async fn bytes_that_come_one_by_one_take_no_more_room_than_at_once() {
    let mut raw = Raw::new(drop);
    let asked = raw.home.opens("start", None, Vec::new()).unwrap();
    raw.hears().await;
    let (status, bytes) = (200, None);
    raw.says(1, Control::Answer(Answer { status, bytes })).await;
    for _ in 0..EXCHANGE_FIRST {
        raw.sends(1, 1).await;
    }
    let first = EXCHANGE_FIRST as usize;
    while unread(&raw.home).0 < first {
        tokio::task::yield_now().await;
    }
    assert!(unread(&raw.home).1 <= 2 * first);
    let mut asked = asked;
    assert!(matches!(asked.next().await, Some(Heard::Answer(_))));
    let all = vec![b'x'; first];
    assert_eq!(asked.next().await, Some(Heard::Bytes(all)));
}

/// What is said of an exchange that is over here is late, and nobody's: an
/// answer that came whole is whole still, at the status it had.
#[tokio::test]
async fn what_is_said_late_changes_nothing_of_an_answer_that_came_whole() {
    let late = |bytes| Control::Answer(Answer { status: 503, bytes });
    for says in [Control::CANCEL, late(Some(0)), late(None), Control::END] {
        for read in [false, true] {
            let mut raw = Raw::new(drop);
            let mut asked = raw.home.opens("start", None, Vec::new()).unwrap();
            raw.hears().await;
            let answer = Answer {
                status: 200,
                bytes: Some(5),
            };
            raw.says(1, Control::Answer(answer.clone())).await;
            if read {
                assert_eq!(asked.next().await, Some(Heard::Answer(answer.clone())));
            }
            raw.sends(1, 5).await;
            raw.says(1, says.clone()).await;
            // What comes after it is taken after it: nobody answers this.
            raw.opens(2, 0).await;
            assert_eq!(raw.hears().await, control(2, Control::CANCEL), "{says:?}");
            if !read {
                assert_eq!(asked.next().await, Some(Heard::Answer(answer)), "{says:?}");
            }
            assert_eq!(asked.whole(5).await, Some(vec![b'x'; 5]), "{says:?}");
        }
    }
}

/// Who asks and waits no more is not somebody less at it here: no more work at
/// once than may be open, however fast it is asked for.
#[tokio::test]
async fn no_more_is_done_at_once_than_may_be_open_however_fast_it_is_let_go_of() {
    let at_it = Arc::new(Mutex::new((0, 0)));
    let (counts, (lets, waits)) = (at_it.clone(), tokio::sync::watch::channel(false));
    let answers = Answerers::default();
    let mut raw = Raw::new(answers.by(move |asked| {
        let (counts, mut waits) = (counts.clone(), waits.clone());
        async move {
            {
                let mut at_it = counts.lock().unwrap();
                at_it.0 += 1;
                at_it.1 = at_it.0.max(at_it.1);
            }
            // It is not through as soon as nobody waits for it.
            waits.wait_for(|lets| *lets).await.unwrap();
            asked.exchange.answers(200, Some(0));
            counts.lock().unwrap().0 -= 1;
        }
    }));
    let most = MAX_EXCHANGES as u32;
    for n in 1..=most {
        raw.opens(2 * n, 0).await;
    }
    while at_it.lock().unwrap().0 < MAX_EXCHANGES {
        tokio::task::yield_now().await;
    }
    for n in 1..=most {
        raw.says(2 * n, Control::CANCEL).await;
    }
    for n in most + 1..=5 * most {
        raw.opens(2 * n, 1).await;
        raw.sends(2 * n, 1).await;
        raw.says(2 * n, Control::CANCEL).await;
    }
    let last = 2 * (5 * most + 1);
    raw.opens(last, 0).await;
    while !raw.home.0.state().its.contains_key(&last) {
        tokio::task::yield_now().await;
    }
    // Nothing is left of those that nobody was free for.
    assert_eq!(raw.home.0.state().its.len(), MAX_EXCHANGES + 1);
    assert_eq!(*at_it.lock().unwrap(), (MAX_EXCHANGES, MAX_EXCHANGES));
    // The one that is waited for has its turn.
    lets.send(true).unwrap();
    let answer = Answer {
        status: 200,
        bytes: Some(0),
    };
    assert_eq!(raw.hears().await, control(last, Control::Answer(answer)));
    answers.are_through().await;
    assert_eq!(*at_it.lock().unwrap(), (0, MAX_EXCHANGES));
}

/// A frame is heard when all of it is, and not for as long as it comes.
#[tokio::test(start_paused = true)]
async fn an_end_that_never_ends_a_frame_is_given_up_in_time() {
    let mut raw = Raw::new(drop);
    let began = Instant::now();
    let frame = control(0, Control::PING).write().unwrap();
    for byte in &frame[..frame.len() - 1] {
        // It is given up in the middle of it.
        let _ = raw.to.write_all(&[*byte]).await;
        sleep(Duration::from_secs(1)).await;
    }
    assert_eq!(raw.over.await.unwrap(), Over::Silent);
    assert_eq!(began.elapsed().as_secs(), frame.len() as u64 - 1);
}

/// One that is there and takes nothing is let go of, and what is to be said
/// to it is never more than there is room for.
#[tokio::test(start_paused = true)]
async fn an_end_that_takes_nothing_is_let_go_of() {
    let in_time = Duration::from_secs(15);
    for (each, within) in [(1_000, in_time), (8_000, Duration::ZERO)] {
        let mut raw = Raw::new(drop);
        let began = Instant::now();
        // More than is on its way at once, and once more than may ever wait.
        let header = "h".repeat(each);
        let asks: Vec<_> = (0..MAX_EXCHANGES)
            .map_while(|_| raw.home.opens("start", Some(&header), Vec::new()))
            .collect();
        assert_eq!(asks.len(), MAX_EXCHANGES - KEPT_FOR_KILLS);
        assert!(raw.home.0.state().says.len() <= MAX_SAID);
        let over = loop {
            tokio::select! {
                over = &mut raw.over => break over.unwrap(),
                () = sleep(PING_EVERY) => {
                    let ping = control(0, Control::PING).write().unwrap();
                    let _ = raw.to.write_all(&ping).await;
                }
            }
        };
        assert_eq!((over, began.elapsed()), (Over::Behind, within));
    }
}

#[tokio::test]
async fn what_is_sent_waits_for_credit_and_for_nothing_else() {
    const MANY: usize = EXCHANGE_FIRST as usize + 10;
    let answers = Answerers::default();
    let mut raw = Raw::new(answers.by(|asked| async move {
        asked.exchange.answers(200, Some(MANY));
        asked.exchange.sends(vec![7; MANY]).await.unwrap();
    }));
    raw.opens(2, 0).await;
    let answer = Answer {
        status: 200,
        bytes: Some(MANY as u64),
    };
    assert_eq!(raw.hears().await, control(2, Control::Answer(answer)));
    let first = Frame::Data {
        exchange: 2,
        bytes: vec![7; EXCHANGE_FIRST as usize],
    };
    assert_eq!(raw.hears().await, first);
    let more = timeout(Duration::from_millis(50), raw.hears()).await;
    assert!(more.is_err(), "{more:?}");
    raw.says(2, Control::credit(10)).await;
    let ten = Frame::Data {
        exchange: 2,
        bytes: vec![7; 10],
    };
    assert_eq!(raw.hears().await, ten);
    answers.are_through().await;
}

#[tokio::test]
async fn an_answer_that_said_no_length_is_through_once_its_end_is_said() {
    let answers = Answerers::default();
    let sends = |asked: Asked| async move {
        asked.exchange.answers(200, None);
        assert_eq!(asked.exchange.sends(b"it".to_vec()).await, Ok(()));
        assert_eq!(asked.exchange.ends().await, Ok(()));
        // Nothing comes after it.
        assert_eq!(asked.exchange.ends().await, Err(Over::Lost));
    };
    let pair = Pair::new(answers.by(sends), drop);
    let asked = pair.locus.opens("storage", None, Vec::new()).unwrap();
    assert_eq!(told(asked).await, Some((200, b"it".to_vec())));
    answers.are_through().await;
}

#[tokio::test]
async fn an_end_that_sends_past_its_credit_is_let_go_of() {
    let answers = Answerers::default();
    // It reads none of it.
    let mut raw = Raw::new(answers.by(stays));
    raw.opens(2, 1 << 20).await;
    raw.sends(2, EXCHANGE_FIRST as usize).await;
    raw.sends(2, 1).await;
    assert_eq!(raw.over.await.unwrap(), Over::Broken(Broken::PastCredit));
    answers.are_through().await;
}

#[tokio::test]
async fn an_answer_may_come_before_all_that_was_asked() {
    let answers = Answerers::default();
    let refuses = |asked: Asked| async move {
        asked.exchange.answers(413, Some(3));
        asked.exchange.sends(b"no.".to_vec()).await.unwrap();
    };
    let pair = Pair::new(answers.by(refuses), drop);
    // Far more than may be sent of it before any is read.
    for _ in 0..40 {
        let long = vec![b'x'; 4 * EXCHANGE_CREDIT as usize];
        let asked = pair.locus.opens("storage", None, long).unwrap();
        assert_eq!(told(asked).await, Some((413, b"no.".to_vec())));
    }
    answers.are_through().await;
}

#[tokio::test]
async fn one_that_is_let_go_of_is_told_to_whoever_answers_it() {
    let (tells, mut told_of) = mpsc::unbounded_channel();
    let answers = Answerers::default();
    let tells = move |asked: Asked| {
        let tells = tells.clone();
        async move {
            tells.send((asked.open.op.clone(), Ok(()))).unwrap();
            asked.exchange.gone.cancelled().await;
            let is_over = asked.exchange.sends(b"late".to_vec()).await;
            tells.send((asked.open.op, is_over)).unwrap();
        }
    };
    let pair = Pair::new(answers.by(tells), answers.by(echoes));
    let stays = pair.locus.opens("stays", None, Vec::new()).unwrap();
    let goes = pair.locus.opens("goes", None, Vec::new()).unwrap();
    for (op, is_over) in [("stays", Ok(())), ("goes", Ok(()))] {
        assert_eq!(told_of.recv().await, Some((op.to_owned(), is_over)));
    }
    drop(goes);
    let goes = ("goes".to_owned(), Err(Over::Lost));
    assert_eq!(told_of.recv().await, Some(goes));
    assert!(told_of.try_recv().is_err());
    // The stream goes on, and what stays with it.
    let asked = pair.home.opens("start", None, b"more".to_vec()).unwrap();
    assert_eq!(told(asked).await, Some((200, b"more".to_vec())));
    drop(stays);
    assert!(told_of.recv().await.is_some());
    answers.are_through().await;
}

#[tokio::test]
async fn one_that_nobody_can_answer_is_told_so() {
    // Before a word of it, once it began, and in the middle of it.
    for said in 0..3 {
        let answers = Answerers::default();
        let breaks_off = move |asked: Asked| async move {
            if said > 0 {
                asked.exchange.answers(200, Some(10));
            }
            if said > 1 {
                asked.exchange.sends(b"half.".to_vec()).await.unwrap();
            }
        };
        let pair = Pair::new(answers.by(breaks_off), drop);
        let asked = pair.locus.opens("storage", None, Vec::new()).unwrap();
        assert_eq!(told(asked).await, None, "{said}");
        answers.are_through().await;
    }
}

#[tokio::test]
async fn a_stream_that_is_lost_takes_all_that_is_open_with_it() {
    let (tells, mut told_of) = mpsc::unbounded_channel();
    let answers = Answerers::default();
    let mut raw = Raw::new(answers.by(move |asked| {
        let tells = tells.clone();
        async move {
            asked.exchange.gone.cancelled().await;
            tells.send(asked.open.op).unwrap();
        }
    }));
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
    answers.are_through().await;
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
    let answers = Answerers::default();
    let pair = Pair::new(answers.by(stays), drop);
    let opens = || pair.locus.opens("storage", None, Vec::new());
    let mut open: Vec<_> = (0..MAX_EXCHANGES).map(|_| opens().unwrap()).collect();
    assert!(opens().is_none());
    open.pop();
    assert!(opens().is_some());
    drop(open);
    answers.are_through().await;
}

/// A home whose starts take all they may has some left for its kills.
#[tokio::test]
async fn a_home_asks_to_kill_whatever_else_it_asks() {
    let answers = Answerers::default();
    let answered = |asked: Asked| async move {
        if asked.open.op == "kill" {
            asked.exchange.answers(200, Some(0));
        } else {
            stays(asked).await;
        }
    };
    let pair = Pair::new(drop, answers.by(answered));
    let opens = |op| pair.home.opens(op, None, Vec::new());
    let starts: Vec<_> = std::iter::from_fn(|| opens("start")).collect();
    assert_eq!(starts.len(), MAX_EXCHANGES - KEPT_FOR_KILLS);
    let kills: Vec<_> = std::iter::from_fn(|| opens("kill")).collect();
    assert_eq!(kills.len(), KEPT_FOR_KILLS);
    for kill in kills {
        assert_eq!(told(kill).await, Some((200, Vec::new())));
    }
    drop(starts);
    answers.are_through().await;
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

fn answers_as(all: Vec<Asks>) -> impl Fn(Asked) -> BoxFuture<'static, ()> + Send + Sync + 'static {
    move |asked| {
        let nth: usize = asked.open.op.parse().unwrap();
        let (asks, seed) = (all[nth].clone(), nth as u8);
        Box::pin(async move {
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
        })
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
            let answers = Answerers::default();
            let by = || answers.by(answers_as(all.clone()));
            let pair = Pair::new(by(), by());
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
            answers.are_through().await;
        });
    }
}
