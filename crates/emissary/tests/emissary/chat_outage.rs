// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A platform that is away, slow or gone again at once: what of a home waits
//! for it, how much and how long. And what is on its way to one as the right
//! to it ends.

use std::sync::Arc;
use std::time::Duration;

use opus::testkit::Scripted;
use prima::chat::{
    BridgeCx, BridgeError, ChatBridge, Delivered, InboundSink, Outbound, Platform, Pushed, RawPush,
    Transport,
};
use prima::task::BoxFuture;
use prima::teller::{Answer, Job};
use prima::{Refusal, RestoreId, StandingId};
use sanctum::Sanctum;
use sanctum::testing::{FakeCustody, beneath, stop};
use serde_json::json;
use tokio::sync::mpsc;
use tokio::time::{Instant, timeout};

use crate::chat::{BOT, Chats, carries, credential, posts, sealed, wrote};
use crate::support::{House, WITHIN};

const AT: &str = "https://149.154.167.220/";
/// The most of either kind that goes on beside what a bot reads.
const MAX_ASIDES: usize = 16;

/// How long a platform may take over what nobody waits for.
const TOLD_WITHIN: Duration = Duration::from_secs(10);

fn whole() -> Result<Answer, Refusal> {
    Ok(Answer::Head {
        status: 200,
        headers: Vec::new(),
    })
}

/// Every way the right to speak in a chat ends in a home that goes on.
const ENDS: [&str; 3] = ["revoked", "paused", "restored"];

async fn ends(sanctum: &Sanctum, channel: StandingId, how: &str) {
    match how {
        "revoked" => stop(sanctum, channel, true).await,
        "paused" => stop(sanctum, channel, false).await,
        _ => {
            let restore = RestoreId::mint(3, [7; 10]);
            arca::testkit::declare_restore(sanctum.store(), restore);
            beneath(sanctum).restore(restore).await.unwrap();
        }
    }
}

/// What was asked of the teller to be sent.
fn sends(custody: &FakeCustody) -> usize {
    let asked = custody.asked();
    let sends = asked
        .iter()
        .filter(|(job, _)| matches!(job, Job::Send { .. }));
    sends.count()
}

/// Waits until `is` so.
async fn until(what: &str, is: impl Fn() -> bool) {
    let waits = async {
        while !is() {
            tokio::time::sleep(Duration::from_millis(2)).await;
        }
    };
    let waited = timeout(WITHIN, waits).await;
    waited.unwrap_or_else(|_| panic!("{what}"));
}

/// How much of what the home started goes on once nothing of it is about to
/// end.
async fn goes_on(house: &House) -> usize {
    let (mut last, mut same) = (house.working(), 0);
    while same < 20 {
        tokio::time::sleep(Duration::from_millis(5)).await;
        let now = house.working();
        same = if now == last { same + 1 } else { 0 };
        last = now;
    }
    last
}

/// The gateway goes on throughout. What is on its way as a chat is revoked or
/// paused, or the home restored, is let go of then, whatever its bridge does.
#[tokio::test]
async fn what_is_on_its_way_is_let_go_of_as_its_right_ends() {
    for how in ENDS {
        let mut chats = Chats::new().await;
        let idle = goes_on(&chats.house).await;
        let channel = chats.paired().await;
        assert_eq!(chats.writes("77", "Hi").await, Ok(()));
        let mut let_go = chats.never_answers();
        chats.house.thread.aqua_says("Hello.");
        assert_eq!(chats.hears().await.1, "Hello.");
        assert!(
            let_go
                .try_recv()
                .is_err_and(|why| { why == tokio::sync::oneshot::error::TryRecvError::Empty })
        );

        ends(&chats.house.sanctum, channel, how).await;
        let ended = timeout(WITHIN, let_go).await;
        assert!(ended.expect(how).is_err(), "{how}");
        // Nothing takes its place, and nothing of the chat goes on.
        chats.house.thread.aqua_says("Too late.");
        chats.hears_nothing().await;
        assert_eq!(goes_on(&chats.house).await, idle, "{how}");
    }
}

/// The same of the request itself, which the teller has by then: it is told
/// that nobody waits for it, and sends nothing of it that is not gone.
#[tokio::test]
async fn the_teller_is_let_go_of_with_what_it_was_to_send() {
    for how in ENDS {
        let mut let_go = None;
        let mut chats = Chats::with(Some(AT), false, |custody| {
            let (custody, ended) = custody
                .answers_with(whole(), vec![b"whole".to_vec()])
                .stalls(None);
            let_go = Some(ended);
            custody.answers_with(whole(), vec![b"whole".to_vec()])
        })
        .await;
        let let_go = let_go.unwrap();
        let channel = chats.paired().await;
        assert_eq!(chats.writes("77", "Hi").await, Ok(()));
        chats.house.thread.aqua_says("Hello.");
        until("it is sent", || sends(&chats.house.custody) == 2).await;
        assert!(!let_go.is_cancelled());

        ends(&chats.house.sanctum, channel, how).await;
        timeout(WITHIN, let_go.cancelled()).await.expect(how);
        chats.hears_nothing().await;
        assert_eq!(sends(&chats.house.custody), 2, "{how}");
    }
}

/// While its platform is away its person goes on writing, and each message
/// has a reply that does not go out. So many wait at most, for so long.
#[tokio::test]
async fn an_outage_piles_up_no_replies() {
    let mut chats = Chats::new().await;
    chats.paired().await;
    assert_eq!(chats.writes("77", "Hi").await, Ok(()));
    let before = goes_on(&chats.house).await;
    chats.refuses(std::iter::repeat_n(BridgeError::Unavailable, 10_000));
    for _ in 0..10 * MAX_ASIDES {
        assert_eq!(chats.writes("77", "/new").await, Ok(()));
    }
    assert_eq!(chats.house.working() - before, MAX_ASIDES);
    // What is written is heard as ever, whatever becomes of its replies.
    assert_eq!(chats.writes("77", "Are you there?").await, Ok(()));
    assert_eq!(chats.sent(), ["Hi", "Are you there?"]);

    // Nobody waits for them any more by the time they are given up.
    tokio::time::pause();
    tokio::time::sleep(Duration::from_secs(11 * 60)).await;
    tokio::time::resume();
    assert_eq!(goes_on(&chats.house).await, before);
    chats.takes_all();
    chats.hears_nothing().await;
    assert_eq!(chats.writes("77", "/new").await, Ok(()));
    assert_eq!(chats.hears().await.1, "Open CYFR for that.");
}

/// What a bridge does: it tells its platform `tells` things nobody waits for,
/// and says once it has.
struct Tells {
    tells: usize,
    done: mpsc::UnboundedSender<()>,
}

impl ChatBridge for Tells {
    fn platform(&self) -> Platform {
        Platform::Telegram
    }

    fn transport(&self) -> Transport {
        Transport::Socket
    }

    fn run<'a>(
        &'a self,
        cx: &'a BridgeCx,
        _: InboundSink,
    ) -> BoxFuture<'a, Result<(), BridgeError>> {
        Box::pin(async move {
            for _ in 0..self.tells {
                cx.tells(posts(AT, "answerCallbackQuery", Vec::new()));
            }
            self.done.send(()).unwrap();
            std::future::pending().await
        })
    }

    fn parse_push(&self, _: &RawPush) -> Result<Vec<Pushed>, BridgeError> {
        Err(BridgeError::Malformed)
    }

    fn send<'a>(
        &'a self,
        _: &'a BridgeCx,
        _: Outbound,
    ) -> BoxFuture<'a, Result<Delivered, BridgeError>> {
        Box::pin(async { Err(BridgeError::Malformed) })
    }
}

/// Alice's home with one bot whose bridge is `bridge`, and a chat that waits
/// to be paired through it. The gateway is not run yet.
async fn waits_for(
    bridge: impl ChatBridge + 'static,
    host: &str,
    custody: FakeCustody,
) -> (House, StandingId) {
    let house = House::with(Scripted::default(), custody, vec![Box::new(bridge)]);
    let alice = house.alice().await;
    let args = credential(BOT, "chat", host);
    house.signed(&alice, "vault.put", &args).await;
    let args = json!({ "platform": "telegram", "bot": BOT });
    let paired = house.signed(&alice, "channel.pair", &args).await;
    let channel = paired["unpaired"]["channel"].as_str().unwrap();
    let channel = StandingId::parse(channel).unwrap();
    (house, channel)
}

/// A platform that is slow to take what it is told holds up nothing its
/// bridge does: the reader of a socket goes on, and so does its beat. So much
/// is on its way at most, and all of it ends with the chat's right.
#[tokio::test]
async fn what_nobody_waits_for_holds_up_no_bridge() {
    let (done, mut is_done) = mpsc::unbounded_channel();
    let mut let_go = Vec::new();
    let custody = FakeCustody::default().answers(sealed());
    let custody = (0..3 * MAX_ASIDES).fold(custody, |custody, _| {
        let (custody, ended) = custody.stalls(None);
        let_go.push(ended);
        custody
    });
    let tells = 3 * MAX_ASIDES;
    let bridge = Tells { tells, done };
    let (house, channel) = waits_for(bridge, "149.154.167.220", custody).await;
    let _carries = carries(&house.emissary);
    timeout(WITHIN, is_done.recv()).await.unwrap().unwrap();
    until("they are sent", || sends(&house.custody) == MAX_ASIDES).await;
    tokio::time::sleep(Duration::from_millis(80)).await;
    assert_eq!(sends(&house.custody), MAX_ASIDES);
    let (sent, unsent) = let_go.split_at(MAX_ASIDES);
    assert!(!sent.iter().any(prima::task::Token::is_cancelled));

    stop(&house.sanctum, channel, true).await;
    // By that, and long before their platform has had its time.
    let all = async {
        for ended in sent {
            ended.cancelled().await;
        }
    };
    timeout(TOLD_WITHIN / 2, all).await.expect("let go of");
    assert_eq!(sends(&house.custody), MAX_ASIDES);
    // The others were never begun, and nobody made up for them.
    assert!(!unsent.iter().any(prima::task::Token::is_cancelled));
}

/// One run of a bridge: whether a message comes in it, and how long it lasts.
type Run = (bool, Duration);

/// Begins a session each time it is run, which goes as `goes` says of the
/// how many-th it is.
struct Flaps {
    goes: fn(usize) -> Run,
    began: mpsc::UnboundedSender<Instant>,
    runs: Arc<std::sync::atomic::AtomicUsize>,
}

impl ChatBridge for Flaps {
    fn platform(&self) -> Platform {
        Platform::Telegram
    }

    fn transport(&self) -> Transport {
        Transport::Socket
    }

    fn run<'a>(
        &'a self,
        _: &'a BridgeCx,
        sink: InboundSink,
    ) -> BoxFuture<'a, Result<(), BridgeError>> {
        Box::pin(async move {
            let run = self.runs.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            self.began.send(Instant::now()).unwrap();
            // A new session has a place of its own, whatever comes of it.
            sink.keeps(format!("session {run}")).await?;
            let (takes, lasts) = (self.goes)(run);
            if takes {
                sink.take(wrote("1", &run.to_string(), "Hello?"), None)
                    .await?;
            }
            tokio::time::sleep(lasts).await;
            Err(BridgeError::Unavailable)
        })
    }

    fn parse_push(&self, _: &RawPush) -> Result<Vec<Pushed>, BridgeError> {
        Err(BridgeError::Malformed)
    }

    fn send<'a>(
        &'a self,
        _: &'a BridgeCx,
        _: Outbound,
    ) -> BoxFuture<'a, Result<Delivered, BridgeError>> {
        Box::pin(async { Err(BridgeError::Malformed) })
    }
}

/// How long after the one before each of the next `runs` runs began. The time
/// is none that passes: whoever waits has it go on.
async fn waits_between(goes: fn(usize) -> Run, runs: usize) -> Vec<Duration> {
    let (began, mut begins) = mpsc::unbounded_channel();
    let bridge = Flaps {
        goes,
        began,
        runs: Arc::default(),
    };
    let custody = FakeCustody::default().answers(sealed());
    let (house, _) = waits_for(bridge, "api.telegram.org", custody).await;
    tokio::time::pause();
    let _carries = carries(&house.emissary);
    let mut last = begins.recv().await.unwrap();
    let mut waits = Vec::new();
    while waits.len() < runs {
        let next = begins.recv().await.unwrap();
        waits.push(next - last);
        last = next;
    }
    tokio::time::resume();
    waits
}

/// Discord takes a bot's token away that signs in more than a thousand times
/// a day. A session that is begun and ends at once is no success: each is
/// waited for longer, up to what a whole day of them allows.
#[tokio::test]
async fn sessions_that_end_at_once_are_begun_ever_more_rarely() {
    let waits = waits_between(|_| (false, Duration::ZERO), 1_000).await;
    for (n, wait) in waits.iter().enumerate() {
        let least = if n < 7 { 1 << n } else { 120 };
        assert!(*wait >= Duration::from_secs(least), "{n}: {wait:?}");
    }
    assert!(waits.iter().sum::<Duration>() > Duration::from_secs(24 * 60 * 60));
}

/// One that took a message, or lasted, was of use: the wait after it is the
/// first one again.
#[tokio::test]
async fn a_session_that_was_of_use_is_begun_again_soon() {
    for goes in [
        (|run| (run == 7, Duration::ZERO)) as fn(usize) -> Run,
        |run| {
            (
                false,
                Duration::from_secs(if run == 7 { 5 * 60 } else { 0 }),
            )
        },
    ] {
        let waits = waits_between(goes, 9).await;
        let lasted = goes(7).1;
        assert!(waits[6] >= Duration::from_secs(64), "{waits:?}");
        assert!(waits[7] - lasted < Duration::from_secs(60), "{waits:?}");
    }
    // One that lasted a little less was not.
    let short = |run| {
        (
            false,
            Duration::from_secs(if run == 7 { 4 * 60 } else { 0 }),
        )
    };
    let waits = waits_between(short, 9).await;
    assert!(waits[7] >= Duration::from_secs((4 + 2) * 60), "{waits:?}");
}
