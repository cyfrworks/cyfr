// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A person's browser, from the turn that needs it first to its end.

use std::time::Duration;

use opus::testkit::locus::backends::{Code, Operation};
use opus::testkit::programs::browser::FakeBrowser;
use opus::{
    Browser, BrowserAct, BrowserAsk, BrowserFailed, BrowserFile, BrowserHears, BrowserLeft,
    BrowserPage, BrowserPerson, BrowserSaid, BrowserTabBy, ProgramUser,
};
use prima::ThreadId;
use prima::json::Members;

use super::*;

pub(super) const COMMAND: &str = "cyfr-browser";

pub(super) fn web() -> Value {
    json!({
        "program": "web", "way": "browser", "command": COMMAND,
        "folder": { "kept": { "megabytes": 64 } },
    })
}

fn thread(n: u8) -> ThreadId {
    ThreadId::mint(1, [n; 10])
}

fn reads() -> BrowserAsk {
    BrowserAsk::Act(BrowserAct::Read, Members::default())
}

fn page(bytes: usize) -> BrowserAsk {
    BrowserAsk::Page(BrowserPage {
        root: "/t/mine/local/counter".to_owned(),
        entry: "index.html".to_owned(),
        files: vec![BrowserFile {
            path: "index.html".to_owned(),
            content_type: "text/html".to_owned(),
            bytes: vec![b'x'; bytes],
        }],
    })
}

impl Home {
    /// One whose browser answers what it is told as `script` says.
    async fn browsing(
        script: impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static,
    ) -> (Self, FakeBrowser) {
        let home = Self::open().await;
        let browser = FakeBrowser::scripted(&home.backends, COMMAND, script);
        home.creates(&web()).await.unwrap();
        (home, browser)
    }

    /// The step `fence` of the turn `n`.
    pub(super) fn step(&self, n: u8, fence: u64) -> ProgramUser {
        let claim = self.turns.begins((n, fence), self.me, None);
        self.opus.programs().of_turn(&claim).unwrap()
    }

    pub(super) async fn browses(
        &self,
        by: &ProgramUser,
    ) -> Result<(Browser, BrowserHears), Refusal> {
        let person = BrowserPerson {
            language: Some("nl-BE".to_owned()),
            time_zone: Some("Europe/Brussels".to_owned()),
        };
        self.opus.programs().browser(by, "web", &person).await
    }
}

impl Home {
    /// Listens until the browser has said all that it had to by now, and
    /// answers that.
    async fn windows(&self, hears: &mut BrowserHears, process: &str) -> Vec<BrowserSaid> {
        let mark = vec!["mark".to_owned()];
        let windows = json!({ "t": "windows", "names": mark });
        FakeBrowser::says(&self.backends, process, &[windows]);
        let mut said = Vec::new();
        loop {
            match hears.next().await.expect("it is not over") {
                BrowserSaid::Windows(names) if names == mark => return said,
                other => said.push(other),
            }
        }
    }
}

async fn answer(hears: &mut BrowserHears) -> (u64, Result<Members, BrowserFailed>) {
    match hears.next().await.unwrap() {
        BrowserSaid::Answered { request, answer } => (request, answer),
        BrowserSaid::Over(over) => panic!("it is over: {over:?}"),
        said => panic!("it answers: {said:?}"),
    }
}

async fn over(hears: &mut BrowserHears) -> (String, BrowserLeft) {
    loop {
        if let BrowserSaid::Over(over) = hears.next().await.unwrap() {
            assert!(hears.next().await.is_none());
            return (over.reason, over.left);
        }
    }
}

#[tokio::test]
async fn a_browser_is_asked_by_each_turn_and_says_what_came_of_it() {
    let (home, web) = Home::browsing(|_| None).await;
    let first = home.step(1, 1);
    let (browser, mut hears) = home.browses(&first).await.unwrap();
    // It is started as its person's own browser reads.
    let argv = &home.backends.running()[0].1.argv;
    assert_eq!(argv[0], "--person");
    assert_eq!(
        read(&argv[1]),
        json!({ "locale": "nl-BE", "time_zone": "Europe/Brussels" })
    );
    let one = browser.ask(&first, thread(1), reads()).await.unwrap();
    let two = browser
        .ask(&home.step(2, 1), thread(2), reads())
        .await
        .unwrap();
    assert_eq!(answer(&mut hears).await, (one, Ok(Members::default())));
    assert_eq!(answer(&mut hears).await, (two, Ok(Members::default())));
    let asked = web.heard("req");
    let windows: Vec<_> = asked.iter().map(|it| it["win"].as_str().unwrap()).collect();
    assert_eq!(windows, [thread(1).to_string(), thread(2).to_string()]);
    // It is one at a time.
    let no = home.browses(&first).await.unwrap_err();
    assert_eq!(no.reason.as_str(), "program_already_open");
    // A step that was started over asks nothing more.
    home.step(1, 2);
    let no = browser.ask(&first, thread(1), reads()).await.unwrap_err();
    assert_eq!((no.class, web.heard("req").len()), (Class::Stale, 2));
}

/// A page goes over in parts, and calls the home from its window alone.
#[tokio::test]
async fn a_page_is_put_whole_and_its_calls_are_answered_once() {
    let (home, web) = Home::browsing(|_| None).await;
    let by = home.step(1, 1);
    let (browser, mut hears) = home.browses(&by).await.unwrap();
    let put = browser
        .ask(&by, thread(1), page(1_048_576 + 10))
        .await
        .unwrap();
    assert_eq!(answer(&mut hears).await.0, put);
    assert_eq!(web.heard("part").len(), 2);
    let too_large = browser.ask(&by, thread(1), page(33_554_433)).await;
    assert_eq!(
        too_large.unwrap_err().reason.as_str(),
        "browser_page_too_large"
    );
    let (process, _) = home.backends.running().remove(0);
    let body = b64::encode(b"{}");
    let call = |id: u64, put: u64| json!({ "t": "call", "id": id, "win": thread(1).to_string(), "put": put, "body": body });
    // The second is of no page that was handed over.
    FakeBrowser::says(&home.backends, &process, &[call(1, put), call(2, put + 9)]);
    let Some(BrowserSaid::Calls {
        call, page, body, ..
    }) = hears.next().await
    else {
        panic!("its page makes a call");
    };
    assert_eq!((call, page, &*body), (1, put, &b"{}"[..]));
    browser.tell(1, "token", Members::default()).await.unwrap();
    browser.respond(1, 200, "{}".to_owned()).await.unwrap();
    let no = browser.respond(1, 200, "{}".to_owned()).await.unwrap_err();
    assert_eq!(no.reason.as_str(), "browser_not_waiting");
    // What nobody is told of is answered by itself.
    FakeBrowser::says(
        &home.backends,
        &process,
        &[json!({ "t": "windows", "names": [] })],
    );
    assert_eq!(hears.next().await, Some(BrowserSaid::Windows(Vec::new())));
    FakeBrowser::says(
        &home.backends,
        &process,
        &[json!({ "t": "windows", "names": [] })],
    );
    hears.next().await;
    let answered = web.heard("answer");
    let answered: Vec<_> = answered
        .iter()
        .map(|it| (&it["id"], &it["status"]))
        .collect();
    assert_eq!(
        answered,
        [(&json!(1), &json!(200)), (&json!(2), &json!(403))]
    );
    assert_eq!(web.heard("event").len(), 1);
}

#[tokio::test]
async fn its_person_sees_the_screen_and_types_there() {
    let (home, web) = Home::browsing(|_| None).await;
    let by = home.step(1, 1);
    let (browser, mut hears) = home.browses(&by).await.unwrap();
    let screen = BrowserAsk::Screen {
        width: 900,
        height: 700,
    };
    let screen = browser.ask(&by, thread(1), screen).await.unwrap();
    answer(&mut hears).await.1.unwrap();
    let (process, _) = home.backends.running().remove(0);
    let drawn = json!({ "t": "screen", "id": screen, "seq": 0, "bytes": b64::encode(b"RFB") });
    FakeBrowser::says(&home.backends, &process, &[drawn]);
    let bytes = b"RFB".to_vec();
    let messages = 1;
    assert_eq!(
        hears.next().await,
        Some(BrowserSaid::DrawnId {
            screen,
            messages,
            bytes
        })
    );
    browser.seen(screen, 1).unwrap();
    for _ in 0..4 {
        browser.send(&by, screen, b"a".to_vec()).await.unwrap();
    }
    let no = browser.send(&by, screen, b"a".to_vec()).await.unwrap_err();
    assert_eq!(no.reason.as_str(), "browser_screen_busy");
    browser.resize(screen, 800, 600).await.unwrap();
    browser.close_screen(screen).await.unwrap();
    // What it is told is written as it is listened to.
    home.windows(&mut hears, &process).await;
    assert_eq!(web.heard("screen").len(), 4);
    assert_eq!(web.heard("screensize")[0]["width"], 800);
    let no = browser.send(&by, screen, b"a".to_vec()).await.unwrap_err();
    assert_eq!(no.reason.as_str(), "browser_not_waiting");
    assert_eq!(web.heard("screenend").len(), 1);
}

/// A turn that is stopped lets go of what it asks wherever that is. Its
/// answer is told to nobody then, and the browser goes on. A person's typing
/// that was let go of may be missing a piece, so the screen is over.
#[tokio::test]
async fn whoever_stops_asking_leaves_nothing_behind() {
    let (home, web) = Home::browsing(|_| None).await;
    let by = home.step(1, 1);
    let (browser, mut hears) = home.browses(&by).await.unwrap();
    let (process, _) = home.backends.running().remove(0);
    for waits in 0.. {
        let asks = browser.ask(&by, thread(1), page(10));
        let asked = dropped::stops(asks, waits).await;
        let said = home.windows(&mut hears, &process).await;
        if let Some(asked) = asked {
            // Its own answer, and none to whoever stopped before.
            let [BrowserSaid::Answered { request, .. }] = &said[..] else {
                panic!("{said:?}");
            };
            assert_eq!(Ok(*request), asked);
            break;
        }
        assert!(said.is_empty(), "{waits}: {said:?}");
    }
    for waits in 0.. {
        let size = BrowserAsk::Screen {
            width: 900,
            height: 700,
        };
        let screen = browser.ask(&by, thread(1), size).await.unwrap();
        home.windows(&mut hears, &process).await;
        let sends = browser.send(&by, screen, b"a".to_vec());
        let is_sent = dropped::stops(sends, waits).await.is_some();
        home.windows(&mut hears, &process).await;
        // It is whole, or it is over.
        let goes_on = browser.send(&by, screen, b"b".to_vec()).await.is_ok();
        if is_sent {
            assert!(goes_on);
            break;
        }
    }
    let mut next = BTreeMap::new();
    for piece in web.heard("screen") {
        let at = next.entry(piece["id"].to_string()).or_insert(0);
        assert_eq!(
            piece["seq"], *at,
            "none is missed, or comes after one that is"
        );
        *at += 1;
    }
}

/// It writes what it holds before it ends, and says its tabs a last time.
#[tokio::test]
async fn a_browser_that_is_ended_says_its_tabs_a_last_time() {
    let (home, _) = Home::browsing(|told| {
        (told["t"] == "end").then(|| {
            let tabs = json!([{ "url": "https://example.com/", "by": "person" }]);
            vec![
                json!({ "t": "tabs", "win": "w", "tabs": tabs, "front": 0 }),
                json!({ "t": "bye" }),
            ]
        })
    })
    .await;
    let _speaks = home.speaks();
    let by = home.step(1, 1);
    let (browser, hears) = home.browses(&by).await.unwrap();
    let said = hears.end().await;
    let [BrowserSaid::Tabs(tabs), BrowserSaid::Over(over)] = &said[..] else {
        panic!("{said:?}");
    };
    assert_eq!(
        tabs.tabs,
        [("https://example.com/".to_owned(), BrowserTabBy::Person)]
    );
    assert_eq!(over.reason, "It was closed.");
    let no = browser.ask(&by, thread(1), reads()).await.unwrap_err();
    assert_eq!(no.reason.as_str(), "session_ended");
    home.backends.until_running(0).await;
    assert!(home.browses(&by).await.is_ok(), "the next one opens");
}

#[tokio::test(start_paused = true)]
async fn a_browser_that_does_not_end_is_ended() {
    let (home, _) = Home::browsing(|told| (told["t"] == "end").then(Vec::new)).await;
    let _speaks = home.speaks();
    let (_, hears) = home.browses(&home.step(1, 1)).await.unwrap();
    let since = tokio::time::Instant::now();
    assert_eq!(hears.end().await.len(), 1);
    assert!(since.elapsed() >= Duration::from_secs(8) && since.elapsed().as_secs() < 30);
    home.backends.until_running(0).await;
}

// --- What a break leaves ---

/// A request a browser that is gone was making may have been done.
#[tokio::test]
async fn what_a_browser_did_not_answer_may_have_been_done() {
    let silent = |told: &Value| (told["t"] == "req").then(Vec::new);
    for breaks in [
        |home: &Home| home.backends.starts_again(),
        |home: &Home| {
            let (process, _) = home.backends.running().remove(0);
            home.backends.has(&process, vec![Does::Dies]);
        },
    ] {
        let (home, _) = Home::browsing(silent).await;
        let by = home.step(1, 1);
        let (browser, mut hears) = home.browses(&by).await.unwrap();
        let request = browser.ask(&by, thread(1), reads()).await.unwrap();
        breaks(&home);
        let (_, left) = over(&mut hears).await;
        assert_eq!(left.requests, [request]);
        let no = browser.ask(&by, thread(1), reads()).await.unwrap_err();
        assert_eq!(no.reason.as_str(), "session_ended");
        // The next is opened as soon as this one is known to be over.
        assert!(home.browses(&by).await.is_ok());
    }
}

#[tokio::test]
async fn a_request_whose_writing_was_not_answered_is_uncertain() {
    let (home, web) = Home::browsing(|_| None).await;
    let by = home.step(1, 1);
    home.backends.loses(Operation::Open);
    let (browser, mut hears) = home.browses(&by).await.unwrap();
    home.backends.loses(Operation::Input);
    let no = browser.ask(&by, thread(1), reads()).await.unwrap_err();
    assert_eq!(no.class, Class::Uncertain);
    assert_eq!(web.heard("req").len(), 1);
    // One the service refused was not made.
    home.backends.refuses(Operation::Input, Code::Unavailable);
    let no = browser.ask(&by, thread(1), reads()).await.unwrap_err();
    assert_eq!(no.class, Class::Unavailable);
    // It goes on, and what it says of the first is told to nobody.
    let third = browser.ask(&by, thread(1), reads()).await.unwrap();
    assert_eq!(answer(&mut hears).await.0, third);
}

#[tokio::test]
async fn a_browser_that_does_not_start_says_why() {
    let (home, _) = Home::browsing(|told| {
        let why = "There is no display. Authorization: Bearer SAMPLE-ONLY";
        (told["t"] == "started")
            .then(|| vec![json!({ "t": "hello", "v": 1, "chunk": 1, "keep_ms": 1, "error": why })])
    })
    .await;
    let by = home.step(1, 1);
    let no = home.browses(&by).await.unwrap_err();
    assert_eq!(no.reason.as_str(), "browser_not_started");
    assert!(no.message.starts_with("There is no display."));
    assert!(!no.message.contains("SAMPLE"), "{}", no.message);
    home.creates(&shell()).await.unwrap();
    let person = BrowserPerson::default();
    let programs = home.opus.programs();
    let no = programs.browser(&by, "shell", &person).await.unwrap_err();
    assert_eq!(no.reason.as_str(), "program_no_browser");
}

/// More was written than the service keeps: what is missing of an answer is
/// asked for again, and never the request.
#[tokio::test]
async fn an_answer_that_was_missed_is_asked_for_by_its_chunks() {
    let (home, web) = Home::browsing(|told| match told["t"].as_str().unwrap() {
        "req" => Some(Vec::new()),
        "again" => Some(vec![FakeBrowser::answers(
            &told["id"],
            &json!({ "ok": {} }),
        )]),
        _ => None,
    })
    .await;
    home.backends.keeps(200_000);
    let by = home.step(1, 1);
    let (browser, mut hears) = home.browses(&by).await.unwrap();
    let request = browser.ask(&by, thread(1), reads()).await.unwrap();
    let (process, _) = home.backends.running().remove(0);
    home.backends
        .has(&process, vec![Does::Writes(vec![b'.'; 300_000])]);
    assert_eq!(answer(&mut hears).await, (request, Ok(Members::default())));
    assert_eq!((web.heard("req").len(), web.heard("again").len()), (1, 1));
    assert_eq!(web.heard("which").len(), 1);
}
