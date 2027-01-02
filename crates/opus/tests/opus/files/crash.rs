// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What an acceptance comes to when the home's process ends at any of its
//! writes. The rows are not set as a crash would leave them: a process is
//! started that accepts an offer, and ends itself with a kill at one `Point`.
//!
//! The home is opened again after it, and whatever it had come to is gone on
//! with.

use std::sync::LazyLock;

use arca::testkit::Point;

use super::*;
use crate::ending::{
    Case, Ended, Kept, Place, each_of, ended_everywhere, ends_there, runtime, said, says,
    started_for,
};

/// The process, by its name among the tests.
const ACCEPTS: &str = "files::crash::the_process_that_accepts";

const FILES: [(&str, &str); 2] = [("a.txt", "alpha"), ("b.txt", "the other")];
pub(super) const BYTES: u64 = 14;

/// A home in which two files of the sender's wait for the recipient, let go
/// of so that another process can have it.
async fn offered(folder: &Path) -> String {
    let home = Home::within(folder, testkit::clock()).await;
    for (name, text) in FILES {
        home.writes(home.sender, &format!("data/{name}"), text)
            .await;
    }
    let offer = home.offers(&["data/a.txt", "data/b.txt"]).await;
    home.closes().await;
    offer
}

/// The other process.
#[tokio::test]
async fn the_process_that_accepts() {
    let Some(folder) = started_for() else {
        return;
    };
    let home = Home::within(&folder, testkit::clock()).await;
    let offer = said(&folder);
    ends_there();
    let taken = home.takes(&offer, "data/inbox/");
    home.ask(home.recipient, "accept", taken).await;
    // It is answered only once all of it is there.
    says(&folder, "accepted");
}

/// How far an acceptance had come.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(super) enum Came {
    /// The offer is open: nothing of it was kept.
    Nowhere,
    /// The files are the recipient's, and not all in their places.
    Received,
    Landed,
}

/// How many bytes `who` pays for in the home of `folder`, that anything is
/// kept of.
pub(super) fn paid(folder: &Path, who: PersonId) -> u64 {
    let athanor = athanor_of(who);
    let sum = format!(
        "SELECT coalesce(sum(size), 0) FROM blobs \
         WHERE charged_to = '{athanor}' AND state = 'live'"
    );
    testkit::read_by_hand(folder, &sum)[0][0].1.parse().unwrap()
}

/// Goes on with the home in `folder`, which is as the process `left` it.
async fn goes_on(folder: &Path, offer: &str, left: &Left) {
    let how = &left.how;
    let (me, them) = (
        PersonId::mint(1, numbered(1)),
        PersonId::mint(1, numbered(2)),
    );
    let whole: BTreeMap<_, _> = FILES
        .iter()
        .map(|(name, text)| (format!("data/inbox/{offer}/{name}"), (*text).to_owned()))
        .collect();
    let pays = (paid(folder, me), paid(folder, them));
    let home = Home::within(folder, testkit::clock()).await;
    assert_eq!((home.sender, home.recipient), (me, them));
    let state = home.stands(them).await.pop().unwrap();
    let there = home.everything(them).await;
    assert!(
        there.iter().all(|file| whole.get(file.0) == Some(file.1)),
        "{how}"
    );
    assert!(!left.answered || there == whole, "{how}");
    if left.came == Came::Nowhere {
        // Nothing is theirs, and nobody paid for it. They ask again.
        assert!(state == "offered" && there.is_empty(), "{how}: {state}");
        assert_eq!(pays, (2 * BYTES, 0), "{how}");
        home.ask(them, "accept", home.takes(offer, "data/inbox/"))
            .await;
    } else {
        // It is over for its sender, who may be gone. The sweep comes once
        // whoever accepted it had the time to finish it, and once more.
        assert_eq!((&*state, pays.0), ("accepted", BYTES), "{how}");
        sits(&home.sanctum, home.thread, &[them, home.other]).await;
        for _ in 0..2 {
            home.clock.advance_ms(60_000);
            home.sweeps().await;
        }
    }
    // Each file is there once, in one folder, and is paid for once.
    assert_eq!(home.everything(them).await, whole, "{how}");
    home.sanctum.store().collect().await.unwrap();
    home.closes().await;
    assert_eq!(
        (paid(folder, me), paid(folder, them)),
        (BYTES, BYTES),
        "{how}"
    );
    for (none, what) in [
        (
            "SELECT 1 FROM opus_file_sweeps",
            "the sweep has something to see to",
        ),
        (
            "SELECT 1 FROM opus_file_receipts WHERE state <> 'completed' \
             OR custody IS NOT NULL OR completer IS NOT NULL",
            "a receipt is not completed",
        ),
        (
            "SELECT 1 FROM blobs WHERE state <> 'live' OR scope_id LIKE 'sth\\_%' ESCAPE '\\'",
            "a copy is left",
        ),
    ] {
        assert!(
            testkit::read_by_hand(folder, none).is_empty(),
            "{how}: {what}"
        );
    }
}

/// How far the home in `folder` says the acceptance had come.
fn came_to(folder: &Path) -> Came {
    let states = "SELECT state FROM opus_file_receipts";
    let states = testkit::read_by_hand(folder, states);
    if states.is_empty() {
        Came::Nowhere
    } else if states.iter().any(|row| row[0].1 == "received") {
        Came::Received
    } else {
        Came::Landed
    }
}

/// What an acceptance left where its process ended.
struct Left {
    how: String,
    /// None where it came to its own end.
    at: Option<Place>,
    came: Came,
    answered: bool,
    home: Kept,
}

impl Left {
    fn of(ended: &Ended) -> Self {
        let folder = &ended.case.0;
        Self {
            how: ended.how(),
            at: ended.at,
            came: came_to(folder),
            answered: said(folder) == "accepted",
            home: Kept::of(folder),
        }
    }
}

/// The offer, and what its acceptance by a process that ends right after each
/// of its writes left, the first time it comes to it and every later one:
/// for every test that goes on from there.
static LEFT: LazyLock<(String, Vec<Left>)> = LazyLock::new(|| {
    let made = Case(Folder::new());
    let offer = runtime().block_on(offered(&made.0));
    let left = Mutex::new(Vec::new());
    ended_everywhere(&made.0, ACCEPTS, &offer, |ended| {
        let of = Left::of(ended);
        left.lock().unwrap().push(of);
    });
    (offer, left.into_inner().unwrap())
});

/// A home whose acceptance had just come as far as `came` when its process
/// ended, and which offer it is.
pub(super) fn left_at(came: Came) -> (Case, String) {
    let (offer, left) = &*LEFT;
    let writes = left.iter().filter(|it| it.came == came).filter_map(|it| {
        let at = it.at?;
        (at.point == Point::Write).then_some((at.passes, it))
    });
    let first = writes.min_by_key(|(passes, _)| *passes);
    let (_, first) = first.unwrap_or_else(|| panic!("it never came to {came:?}"));
    (first.home.again(), offer.clone())
}

#[test]
fn an_acceptance_is_finished_from_wherever_its_process_ended() {
    let (offer, left) = &*LEFT;
    each_of(left, |left| {
        assert!(left.at.is_some() || left.came == Came::Landed);
        let case = left.home.again();
        runtime().block_on(goes_on(&case.0, offer, left));
    });
    let came = left.iter().filter_map(|it| Some((it.came, it.at?.point)));
    let came: Vec<_> = came.collect();
    // It was ended before the files were anybody's, on their way and once
    // they were there: at each kind of write there is between.
    for at in [
        (Came::Nowhere, Point::Charge),
        (Came::Nowhere, Point::ObjectMade),
        (Came::Received, Point::Write),
        (Came::Received, Point::Stage),
        (Came::Received, Point::Staged),
        (Came::Landed, Point::Write),
    ] {
        assert!(came.contains(&at), "{at:?} is not among {came:?}");
    }
}

/// "under a stale owner the acceptance is refused :not_owner, nothing
/// copied".
#[tokio::test]
async fn a_home_that_is_another_process_s_by_now_accepts_nothing() {
    let folder = Folder::new();
    let clock = testkit::clock();
    let old = Home::within(&folder, clock.clone()).await;
    old.writes(old.sender, "data/a", "x").await;
    let offer = old.offers(&["data/a"]).await;
    // It answers nobody for so long that another takes the home.
    clock.pass_ms(60_000);
    let new = Home::within(&folder, clock).await;
    let taken = old.takes(&offer, "data/inbox/");
    let refused = old.refused(old.recipient, "accept", taken).await;
    assert_eq!(refused, "home_not_owned");
    old.sweeps().await;
    assert_eq!(new.stands(new.recipient).await, ["offered"]);
    assert_eq!(new.used(new.recipient).await, 0);
    new.ask(new.recipient, "accept", new.takes(&offer, "data/inbox/"))
        .await;
    let at = format!("data/inbox/{offer}/a");
    assert_eq!(new.text(new.recipient, &at).await.as_deref(), Some("x"));
    drop(old);
    new.closes().await;
}

/// The disk may fill up between two parts of a folder that is deleted: what went is
/// gone, the next part is refused before it takes what is kept for taking authority
/// away, and whoever asks again once there is room deletes the rest.
#[test]
fn a_folder_goes_as_far_as_there_is_room_for_it() {
    const MANY: u64 = 60_000;
    let folder = Folder::new();
    let me = PersonId::mint(1, numbered(1));
    runtime().block_on(async {
        let home = Home::within(&folder, testkit::clock()).await;
        home.writes(me, "data/kept", "kept").await;
        home.closes().await;
    });
    has_many(&folder, me, MANY, 1);
    runtime().block_on(async {
        let home = Home::within(&folder, testkit::clock()).await;
        let leaves = |free| {
            home.clock.leave_free(free);
            testkit::look_at_disk(home.sanctum.store());
        };
        let left = async || {
            let all = json!({ "folder": "data/many/", "whole": true });
            let all = home.ask(me, "list", all).await;
            all["files"]["whole"]["files"].as_u64().unwrap_or(0)
        };
        leaves(testkit::MARK - 1);
        let many = json!({ "path": "data/many/" });
        let fills = async {
            while left().await == MANY {}
            leaves(testkit::KEPT);
        };
        let (deleted, ()) = tokio::join!(home.refused(me, "delete", many.clone()), fills);
        assert_eq!(deleted, "storage_depleted");
        let rest = left().await;
        assert!(
            rest > 0 && rest < MANY && rest.is_multiple_of(500),
            "{rest}"
        );
        leaves(1 << 40);
        let deleted = json!({ "deleted": { "files": rest } });
        assert_eq!(home.ask(me, "delete", many).await, deleted);
        assert_eq!(home.text(me, "data/kept").await.as_deref(), Some("kept"));
        home.closes().await;
    });
}

/// One person has so many files and no more. What they accepted counts from
/// then on: files that come before it lands take its room from it never, and
/// whoever has no room for an offer is told so while it is open.
#[test]
fn whoever_has_as_many_files_as_there_may_be_is_told_before_they_take_more() {
    let (case, offer) = left_at(Came::Received);
    let them = PersonId::mint(1, numbered(2));
    has_many(&case.0, them, 99_997, 1);
    runtime().block_on(async {
        let home = Home::within(&case.0, testkit::clock()).await;
        let files = async |named: &str, args: Value| home.asks(them, named, None, args).await;
        let put = |path: &str| json!({ "path": path, "content": { "text": "" } });
        // With the two that were accepted there is room for one.
        assert_eq!(home.stands(them).await, ["accepted"]);
        answer(files("write", put("data/one")).await);
        let more = why(files("write", put("data/two")).await);
        assert_eq!(more, "files_at_cap");
        // Nobody is asked about one more, and of all of them once.
        let turn = async |named: &str, args: Value| home.asks_in_a_turn(them, named, args).await;
        let cards = || testkit::read_by_hand(&case.0, "SELECT shown FROM sanctum_cards");
        assert_eq!(why(turn("write", put("data/two")).await), "files_at_cap");
        assert!(cards().is_empty());
        let all = answer(turn("delete", json!({ "path": "data/many/" })).await);
        assert!(all.get("asked").is_some(), "{all}");
        let shown = &cards()[0][0].1;
        assert!(shown.contains("\"99997\""), "{shown}");
        // One that is there is written all the same, and so is another's.
        home.writes(them, "data/many/000001", "again").await;
        home.writes(home.other, "data/two", "theirs").await;
        home.clock.advance_ms(60_000);
        home.sweeps().await;
        for (name, text) in FILES {
            let at = format!("data/inbox/{offer}/{name}");
            assert_eq!(home.text(them, &at).await.as_deref(), Some(text));
        }

        // Two files are more than there is room for with one of them gone.
        let paid = home.used(them).await;
        let second = home.offers(&["data/a.txt", "data/b.txt"]).await;
        let third = home.offers(&["data/a.txt"]).await;
        let deleted = json!({ "path": "data/one" });
        for (offer, room) in [(&third, false), (&second, true)] {
            if room {
                answer(files("delete", deleted.clone()).await);
            }
            // Nobody is asked first whether their bytes have room.
            home.rooms.at(them, 0);
            let taken = home.takes(offer, "data/inbox/");
            assert_eq!(why(files("accept", taken).await), "files_at_cap");
            assert_eq!(home.stands(them).await[..2], ["offered", "offered"]);
            assert_eq!(home.used(them).await, paid);
        }
        home.rooms.at(them, 1_000);
        let taken = home.takes(&third, "data/inbox/");
        let taken = answer(files("accept", taken).await);
        let at = format!("data/inbox/{third}/a.txt");
        assert_eq!(taken["accepted"]["files"][0]["path"], at);
        assert_eq!(home.text(them, &at).await.as_deref(), Some("alpha"));
    });
}
