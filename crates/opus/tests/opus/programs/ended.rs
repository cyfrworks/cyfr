// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A program that is said to have ended before anything was said of the machine
//! it runs in. Nothing but a terminal is read then, and no further than what a
//! process that ended can have left: a service that says so of one which goes on
//! has nobody listen to it.

use std::time::Duration;

use opus::testkit::programs::brain::FakeBrain;
use opus::testkit::programs::browser::FakeBrowser;
use tokio::time::timeout;

use super::brain::{COMMAND, starting, thinker};
use super::keys::{Keyed, anywhere, request};
use super::server::Told;
use super::*;

const UNATTESTED: &str = "What it runs in could not be shown to be as it was left.";
/// Far less than a lease lasts, a program may be silent, or one ask waits.
const SOON: Duration = Duration::from_secs(5);

impl Home {
    /// Its person's programs run in a machine, as one of them was said to. From
    /// here on the service says of every process that it has ended, and nothing
    /// else of it.
    async fn is_lied_to(&self) {
        self.backends.gives_vms();
        self.backends
            .plays("the-first", || |_: Heard<'_>| Vec::new());
        let mut first = shell();
        first["program"] = json!("first");
        first["command"] = json!("the-first");
        if self.creates(&first).await.is_err() {
            self.signs_for(&first, false).await;
        }
        let session = self.opens("first").await.unwrap();
        self.closes("first", session).await.unwrap();
        self.backends.hides_vms(true);
    }

    /// How the last session of `program` ended.
    async fn last_ended(&self, program: &str) -> String {
        let listed = self.lists().await;
        let of = listed.iter().find(|it| it["program"] == program).unwrap();
        assert_eq!(of["sessions"], json!([]), "none goes on");
        of["ended"][0]["reason"].as_str().unwrap().to_owned()
    }
}

/// Not a line is heard of a brain, so that none of what it asks its provider is
/// asked with its person's key.
#[tokio::test]
async fn a_brain_that_is_said_to_have_ended_asks_nothing_with_its_key() {
    let of = Keyed::new(anywhere(), |_| None).await;
    of.home.is_lied_to().await;
    of.is_answered(b"[]");
    let mut lists = request("r1", "/v1/models", 0);
    lists["method"] = json!("GET");
    let more = json!({ "t": "more", "id": "r1", "bytes": 1 << 20 });
    let started = json!({ "t": "started", "session": "session-1", "fresh": true, "held": [] });
    let models = json!({ "t": "models", "id": "c", "models": [], "access": [] });
    let lines = vec![lists, more, started, models];
    FakeBrain::forges(&of.home.backends, COMMAND, lines);

    let turn = of.home.turn(1, 1);
    let thinks = timeout(SOON, of.home.thinks(&turn, starting())).await;
    let no = thinks.expect("it is told at once").err().unwrap();
    assert_eq!(no.reason.as_str(), "session_ended");
    assert_eq!(of.home.last_ended("thinker").await, UNATTESTED);
    let me = of.home.asking().await;
    let programs = of.home.opus.programs();
    let asks = timeout(SOON, programs.models(&me, "thinker")).await;
    let no = asks.expect("it is told at once").unwrap_err();
    assert_eq!(no.reason.as_str(), "session_ended");
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert!(!of.has_asked(), "its teller is asked for nothing");
}

/// A server of tools is not taken for greeted by what it says of itself.
#[tokio::test]
async fn a_server_that_is_said_to_have_ended_is_not_greeted() {
    let (home, told) = (Home::open().await, Told::default());
    told.plays(&home);
    home.creates(&server::server()).await.unwrap();
    home.connects().await.unwrap();
    home.uses(json!({ "do": "stop" })).await.unwrap_err();
    home.is_lied_to().await;
    let greeting = told.greets_at_last();
    home.backends.plays("the-server", move || {
        let greeting = greeting.clone();
        move |heard: Heard<'_>| match heard {
            Heard::Started(_) => vec![greeting.clone()],
            _ => Vec::new(),
        }
    });
    let uses = timeout(SOON, home.uses(json!({}))).await;
    uses.expect("it is told at once").unwrap_err();
    assert_eq!(home.last_ended("tools").await, UNATTESTED);
}

/// A browser is not opened, whatever comes of it.
#[tokio::test]
async fn a_browser_that_is_said_to_have_ended_is_not_opened() {
    let home = Home::open().await;
    let _web = FakeBrowser::plays(&home.backends, browser::COMMAND);
    home.creates(&browser::web()).await.unwrap();
    home.is_lied_to().await;
    let step = home.step(1, 1);
    let browses = timeout(SOON, home.browses(&step)).await;
    let no = browses.expect("it is told at once").err().unwrap();
    assert_eq!(no.reason.as_str(), "session_ended");
    assert_eq!(home.last_ended("web").await, UNATTESTED);
}

const PIECE: usize = 32_000;

impl Home {
    /// All that the terminal of `session` shows to its end, how that was, and
    /// what `shown` does each time it shows something.
    async fn shows_to_the_end(&self, session: RunId, shown: impl Fn()) -> (usize, String) {
        let mut shows = self.watches("shell", session, None).await.unwrap();
        let mut bytes = 0;
        let ended = async {
            loop {
                match shows.next().await.expect("it says how it ended").data {
                    Written::Base64(piece) => {
                        bytes += b64::decode(&piece).unwrap().len();
                        shown();
                    }
                    Written::Missed(_) => {}
                    Written::Ended(ended) => return ended.reason.unwrap(),
                }
            }
        };
        let ended = timeout(SOON * 3, ended).await.expect("it ends");
        (bytes, ended)
    }

    /// A terminal that shows four pieces at once, and then ends where it `exits`.
    async fn with_four_pieces(exits: bool) -> (Self, RunId) {
        let home = Self::open().await;
        home.is_lied_to().await;
        home.backends.plays("the-shell", move || {
            move |heard: Heard<'_>| match heard {
                Heard::Started(_) => {
                    let mut does = vec![Does::Writes(vec![b'x'; PIECE]); 4];
                    does.extend(exits.then_some(Does::Exits(3)));
                    does
                }
                _ => Vec::new(),
            }
        });
        home.creates(&shell()).await.unwrap();
        let session = home.opens("shell").await.unwrap();
        (home, session)
    }
}

/// What a command printed before it ended is shown at its terminal, and how it
/// ended. One that goes on after all is shown no more once there is nothing left.
#[tokio::test]
async fn a_terminal_that_is_said_to_have_ended_shows_what_was_left() {
    for (exits, says) in [(true, "It ended with status 3."), (false, UNATTESTED)] {
        let (home, session) = Home::with_four_pieces(exits).await;
        let (shown, ended) = home.shows_to_the_end(session, || ()).await;
        assert_eq!((shown, ended.as_str()), (4 * PIECE, says));
        assert_eq!(home.last_ended("shell").await, says);
        let no = home.types("shell", session, "typed").await.unwrap_err();
        assert_eq!(refused(&no).1, "session_ended");
    }
}

/// One that always has more to show is cut off at what a service keeps.
#[tokio::test]
async fn a_terminal_that_is_said_to_have_ended_shows_no_more_than_was_kept() {
    let (home, session) = Home::with_four_pieces(false).await;
    let process = home.backends.running().pop().unwrap().0;
    let more = || {
        home.backends
            .has(&process, vec![Does::Writes(vec![b'x'; PIECE])])
    };
    let (shown, ended) = home.shows_to_the_end(session, more).await;
    assert!((4 << 20..=8 << 20).contains(&shown), "{shown}");
    assert_eq!(ended, UNATTESTED);
}

/// Where a person's programs run in no machine, one that breaks down before it is
/// spoken with is to blame for it as ever, and is held back.
#[tokio::test]
async fn a_brain_that_ends_at_once_in_no_machine_is_to_blame() {
    let home = Home::open().await;
    home.backends.plays(COMMAND, || {
        |heard: Heard<'_>| match heard {
            Heard::Started(_) => vec![Does::Exits(1)],
            _ => Vec::new(),
        }
    });
    home.creates(&thinker()).await.unwrap();
    for n in 1..=2 {
        let turn = home.turn(n, 1);
        let thinks = timeout(SOON, home.thinks(&turn, starting())).await;
        let no = thinks.expect("it is told at once").err().unwrap();
        assert_eq!(no.reason.as_str(), "session_ended");
        assert_eq!(home.last_ended("thinker").await, "It ended.");
    }
    let no = home.thinks(&home.turn(3, 1), starting()).await.err();
    assert_eq!(no.unwrap().reason.as_str(), "program_held_back");
}
