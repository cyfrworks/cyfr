// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a turn may do to its person's files, at the Gate a home has: what
//! they allowed, as often as they allowed it, where they allowed it, and to
//! the files that they were asked about.

use prima::CardId;
use prima::digest::Digest;
use sanctum::Caller;
use sanctum::ops::system::Verdict;
use sanctum::testing::by_device;
use serde_json::{Value, json};

use super::{Brings, Was, Writing};
use crate::core::files::FilePath;
use crate::files::KEEPS_CHANGING;
use crate::files::home::{Home, live_home};

const NOTES: (&str, &str) = (
    "Always allow covers",
    "Write anything in data/notes/ and its subfolders",
);

/// A home, and a turn of whoever's files these are.
async fn turn() -> (Home, Caller) {
    let home = live_home().await;
    let turn = home.turn(home.sender);
    (home, turn)
}

fn writes(path: &str, text: &str) -> Value {
    json!({ "path": path, "content": { "text": text } })
}

/// `text` behind the first `size` bytes.
fn adds(path: &str, text: &str, size: u64) -> Value {
    json!({ "path": path, "content": { "text": text }, "behind": size })
}

fn moves(path: &str, to: &str) -> Value {
    json!({ "path": path, "to": to })
}

fn path(path: &str) -> Value {
    json!({ "path": path })
}

impl Home {
    /// The paths of the sender's files.
    async fn paths(&self) -> Vec<String> {
        self.everything(self.sender).await.into_keys().collect()
    }

    async fn text(&self, path: &str) -> Option<String> {
        let bytes = self.everything(self.sender).await.remove(path);
        bytes.map(|bytes| String::from_utf8(bytes).unwrap())
    }

    /// The turn does it, which its person allows once.
    async fn is_allowed(&self, turn: &Caller, named: &str, args: Value) -> Value {
        let card = self.is_asked(turn, named, args.clone()).await;
        self.says(card, Verdict::AllowOnce).await.unwrap();
        self.does(turn, named, args).await.unwrap()
    }

    /// How many cards there are, and what the last of them shows beside who asks and
    /// whom a yes for good counts for.
    async fn last_card(&self) -> (usize, String, Vec<(String, String)>) {
        let mut cards = self.cards().await;
        let count = cards.len();
        let last = cards.pop().expect("somebody was asked");
        let facts = last.facts.into_iter().skip(1);
        let facts = facts.map(|fact| (fact.label, fact.value));
        let facts = facts.filter(|(label, _)| label != "Always allow counts for");
        (count, last.title, facts.collect())
    }
}

fn facts(facts: &[(&str, &str)]) -> Vec<(String, String)> {
    let facts = facts.iter();
    facts
        .map(|(label, value)| ((*label).to_owned(), (*value).to_owned()))
        .collect()
}

#[tokio::test]
async fn a_turn_writes_what_its_person_allowed_and_once() {
    let (home, turn) = turn().await;
    let at = "data/notes/a.txt";
    let one = writes(at, "one");
    let card = home.is_asked(&turn, "file.write", one.clone()).await;
    let shown = facts(&[
        ("Path", at),
        ("Size", "3 bytes"),
        ("There now", "No file"),
        NOTES,
    ]);
    assert_eq!(
        home.last_card().await,
        (1, "Write a file".to_owned(), shown)
    );
    // Nothing is stored for it and nobody pays, however often it asks.
    for _ in 0..2 {
        assert_eq!(home.is_asked(&turn, "file.write", one.clone()).await, card);
        assert_eq!(home.paths().await, Vec::<String>::new());
        let stored = home.opus.sanctum.store().collect().await;
        assert_eq!(stored, Ok(0), "nothing was staged");
        assert_eq!(home.charged(home.sender).await, 0);
    }
    home.says(card, Verdict::AllowOnce).await.unwrap();
    // It is to these bytes, and to no others.
    let other = home.is_asked(&turn, "file.write", writes(at, "two")).await;
    assert_ne!(other, card);
    home.says(other, Verdict::Deny).await.unwrap();
    let wrote = home.does(&turn, "file.write", one.clone()).await.unwrap();
    assert_eq!(wrote, json!({ "written": { "revision": 1, "size": 3 } }));
    // The same again finds its bytes there.
    let had = json!({ "written": { "revision": 1, "size": 3, "already": true } });
    assert_eq!(
        home.does(&turn, "file.write", one.clone()).await.unwrap(),
        had
    );
    assert_eq!(home.cards().await.len(), 2);

    // The same where it is gone is another question, which nobody answered.
    home.deletes(home.sender, at).await;
    let again = home.is_asked(&turn, "file.write", one.clone()).await;
    assert_ne!(again, card);
    home.says(again, Verdict::Deny).await.unwrap();
    for _ in 0..2 {
        assert_eq!(
            home.is_refused(&turn, "file.write", one.clone()).await,
            "line_denied"
        );
    }
    assert_eq!(home.paths().await, Vec::<String>::new());
}

#[tokio::test]
async fn what_a_write_takes_the_place_of_is_on_its_card_and_not_what_it_goes_behind() {
    let (home, turn) = turn().await;
    let at = "data/notes/a.txt";
    home.puts(home.sender, at, b"one").await;
    let replaces = writes(at, "2");
    home.is_asked(&turn, "file.write", replaces.clone()).await;
    let shown = facts(&[
        ("Path", at),
        ("Size", "1 byte"),
        ("Replaces", "3 bytes"),
        NOTES,
    ]);
    assert_eq!(home.last_card().await.2, shown);
    // The same bytes behind what it has are another question, of them alone.
    let more = adds(at, "2", 3);
    let card = home.is_asked(&turn, "file.write", more.clone()).await;
    let shown = facts(&[("Path", at), ("Size", "1 byte"), NOTES]);
    let (count, _, last) = home.last_card().await;
    assert_eq!((count, last), (2, shown));
    home.says(card, Verdict::AllowOnce).await.unwrap();
    let wrote = home.does(&turn, "file.write", more.clone()).await.unwrap();
    assert_eq!(wrote["written"]["size"], 4);
    assert_eq!(home.text(at).await.as_deref(), Some("one2"));
    // It is there already, and nobody is asked.
    let had = home.does(&turn, "file.write", more).await.unwrap();
    assert_eq!(
        had["written"],
        json!({ "revision": 2, "size": 4, "already": true })
    );
    assert_eq!(home.cards().await.len(), 2);
}

impl Home {
    /// What `card` shows that its write would leave.
    async fn shows(&self, card: CardId) -> Value {
        let cards = self.cards().await;
        let card = cards.into_iter().find(|it| it.card == card);
        json!(card.expect("it was asked").writes)
    }
}

/// What a write would leave is read on its card while that waits, beside what is
/// there as it is asked, and is nowhere once it is over, however it ended.
#[tokio::test]
async fn what_a_turn_writes_is_read_on_its_card_while_that_waits() {
    let (home, turn) = turn().await;
    let at = "data/notes/a.md";
    let asks = async |args: &Value| {
        let card = home.is_asked(&turn, "file.write", args.clone()).await;
        (card, home.shows(card).await)
    };
    let part = |is: &str, text: &str| json!({ "is": is, "text": text });
    let first = writes(at, "# Plan\n\ncall Tomas\n");
    let (card, shown) = asks(&first).await;
    let all = json!({ "parts": [part("new", "# Plan\n\ncall Tomas")] });
    assert_eq!(shown, all);
    home.says(card, Verdict::AllowOnce).await.unwrap();
    assert_eq!(home.shows(card).await, Value::Null);
    home.does(&turn, "file.write", first).await.unwrap();

    // Another that came there since is another question, which shows that.
    let over = writes(at, "# Plan\n\ncall Ann\n");
    let (card, shown) = asks(&over).await;
    let changes = |was: &str| {
        let (stays, comes) = (part("same", "# Plan\n"), part("new", "call Ann"));
        json!({ "parts": [stays, part("gone", was), comes] })
    };
    assert_eq!(shown, changes("call Tomas"));
    home.puts(home.sender, at, b"# Plan\n\ncall Sam\n").await;
    home.says(card, Verdict::AllowOnce).await.unwrap();
    let (again, shown) = asks(&over).await;
    assert_ne!(again, card);
    assert_eq!(shown, changes("call Sam"));
    home.says(again, Verdict::Deny).await.unwrap();
    assert_eq!(home.shows(again).await, Value::Null);

    let (_, shown) = asks(&adds(at, "pay\n", 17)).await;
    let says = "Added at the end of the file, whatever it holds by then.";
    let added = json!({ "beside": says, "parts": [part("new", "pay")] });
    assert_eq!(shown, added);
    let (_, shown) = asks(&json!({ "path": at, "content": { "base64": "AAE=" } })).await;
    let says = "What is written is not text. It isn't shown here. \
                It replaces a text of 17 characters, which isn't shown either.";
    assert_eq!(shown, json!({ "beside": says, "parts": [] }));

    // A move and a delete bring nothing.
    let card = home.is_asked(&turn, "file.delete", path(at)).await;
    assert_eq!(home.shows(card).await, Value::Null);
}

/// A card shows a comparison with the very file that it is about: with another there as
/// it is raised it says nothing, and that one is compared. What was held against no one
/// file, and what is only added, is shown whatever is there.
#[tokio::test]
async fn a_comparison_is_shown_of_the_very_file_alone() {
    let (home, _) = turn().await;
    let (at, given) = ("data/notes/a.md", &b"its own\n"[..]);
    home.puts(home.sender, at, b"theirs\n").await;
    let over = |was: &Was| Brings::over(given, was);
    for (brings, is_shown) in [
        (over(&Was::held(1, b"theirs\n".to_vec())), true),
        (over(&Was::held(2, b"theirs\n".to_vec())), false),
        (over(&Was::NOTHING), false),
        (over(&Was::CHANGING), true),
        (Brings::added(given), true),
    ] {
        let asks = Writing {
            path: FilePath::parse(at).unwrap(),
            digest: Digest::of(given),
            size: given.len() as u64,
            is_behind: false,
        };
        let about = home.rows(home.sender, move |rows| {
            let about = asks.about(rows, None, Digest::of(given), Some(&brings))?;
            Ok(about.is_some())
        });
        let shown = if is_shown {
            Ok(true)
        } else {
            Err(KEEPS_CHANGING)
        };
        assert_eq!(about.await, shown);
    }
}

/// What is added to a file is asked about as that, and goes behind whatever is there by
/// then. How much the turn has seen there is its own to hold to: with more or less there
/// nothing is written, it is told so, and the yes is there still.
#[tokio::test]
async fn what_is_added_is_allowed_whatever_it_goes_behind() {
    let (home, turn) = turn().await;
    let at = "data/notes/a.md";
    home.puts(home.sender, at, b"first").await;
    let card = home
        .is_asked(&turn, "file.write", adds(at, " more", 5))
        .await;
    for (bytes, size) in [(&b"saved"[..], 5), (b"longer", 6)] {
        home.puts(home.sender, at, bytes).await;
        // While it waits it is the card it was.
        let waits = home
            .is_asked(&turn, "file.write", adds(at, " more", size))
            .await;
        assert_eq!(waits, card);
    }
    home.says(card, Verdict::AllowOnce).await.unwrap();
    let seen = home.does(&turn, "file.write", adds(at, " more", 5)).await;
    assert_eq!(seen.unwrap()["changed"]["size"], 6);
    home.puts(home.sender, at, b"others").await;
    let wrote = home.does(&turn, "file.write", adds(at, " more", 6)).await;
    assert_eq!(wrote.unwrap()["written"]["size"], 11);
    assert_eq!(home.text(at).await.as_deref(), Some("others more"));
    // It was one yes, to adding it once.
    let again = home
        .is_asked(&turn, "file.write", adds(at, " more", 11))
        .await;
    assert_ne!(again, card);
}

/// A write that is allowed is made over a file that somebody saves meanwhile: nothing
/// is read or compared for a card that nobody is shown.
#[tokio::test]
async fn an_allowed_write_is_made_whatever_is_saved_meanwhile() {
    let (home, turn) = turn().await;
    let at = "data/notes/a.md";
    home.puts(home.sender, at, b"theirs\n").await;
    let over = writes(at, "its own\n");
    let card = home.is_asked(&turn, "file.write", over.clone()).await;
    home.says(card, Verdict::AllowAlways).await.unwrap();
    let before = home.rooms.asked();
    let waits = home.rooms.holds_next();
    let meanwhile = async {
        waits.came.await.unwrap();
        home.puts(home.sender, at, b"theirs, longer\n").await;
        waits.go.send(()).unwrap();
    };
    let (wrote, ()) = tokio::join!(home.does(&turn, "file.write", over), meanwhile);
    assert_eq!(wrote.unwrap()["written"]["size"], 8);
    // It was made at the first go: room was looked for once for each of the two.
    assert_eq!(home.rooms.asked(), before + 2);
    assert_eq!(home.text(at).await.as_deref(), Some("its own\n"));
}

/// As much as a card has room for, of a file as long as one may be, and the rest is
/// counted.
#[tokio::test]
async fn a_long_file_is_asked_about_with_what_is_not_shown_of_it() {
    let (home, turn) = turn().await;
    let at = "data/notes/a.md";
    let long = "é".repeat(100_000);
    let card = home.is_asked(&turn, "file.write", writes(at, &long)).await;
    let shown = home.shows(card).await;
    let chars = shown["parts"][0]["text"].as_str().unwrap().chars().count();
    assert_eq!(chars, 32_434);
    let says = "67,566 more characters aren't shown here. There is no line break at its end.";
    assert_eq!(shown["beside"], says);
}

/// What would change nothing and what cannot be done are answered as anyone
/// is answered, and nobody is asked about either.
#[tokio::test]
async fn nobody_is_asked_about_what_would_not_be_done() {
    let (home, turn) = turn().await;
    for file in ["data/a.txt", "data/in/b.txt", "data/in/deep/c.txt"] {
        home.puts(home.sender, file, b"here").await;
    }
    let done = async |named: &str, args| home.does(&turn, named, args).await.unwrap();
    let mut seen = writes("data/a.txt", "another");
    seen["seen"] = 9.into();
    assert_eq!(done("file.write", seen).await["changed"]["revision"], 1);
    let same = done("file.write", writes("data/a.txt", "here")).await;
    assert_eq!(same["written"]["revision"], 1);
    let elsewhere = done("file.write", adds("data/a.txt", "more", 2)).await;
    assert_eq!(elsewhere["changed"]["size"], 4);
    let ends_so = done("file.write", adds("data/a.txt", "re", 2)).await;
    assert_eq!(ends_so["written"]["size"], 4);
    for nothing in ["data/none.txt", "data/none/"] {
        let gone = done("file.delete", path(nothing)).await;
        assert_eq!(gone, json!({ "deleted": { "files": 0 } }));
    }

    let mut stale = path("data/a.txt");
    stale["seen"] = 9.into();
    for (named, args, why) in [
        (
            "file.write",
            writes("data/in", "a folder's"),
            "file_path_taken",
        ),
        (
            "file.write",
            writes("data/a.txt/b", "in a file"),
            "file_path_taken",
        ),
        (
            "file.write",
            writes("a.txt", "elsewhere"),
            "file_path_invalid",
        ),
        (
            "file.move",
            moves("data/none.txt", "data/b.txt"),
            "file_not_found",
        ),
        (
            "file.move",
            moves("data/a.txt", "data/in/b.txt"),
            "file_path_taken",
        ),
        (
            "file.move",
            moves("data/a.txt", "data/in/"),
            "file_path_invalid",
        ),
        (
            "file.move",
            moves("data/none/", "data/some/"),
            "file_not_found",
        ),
        (
            "file.move",
            moves("data/in/", "data/a.txt/"),
            "file_path_taken",
        ),
        (
            "file.move",
            moves("data/in/", "data/in/deep/in/"),
            "folder_into_itself",
        ),
        ("file.delete", stale, "file_changed"),
    ] {
        let refused = home.is_refused(&turn, named, args.clone()).await;
        assert_eq!(refused, why, "{named} {args}");
    }
    // Whether there would be room for it is not looked at.
    home.rooms.at(home.sender, 0);
    let refused = home.is_refused(&turn, "file.write", writes("data/in", "a folder's"));
    assert_eq!(refused.await, "file_path_taken");
    assert!(home.cards().await.is_empty());
    assert_eq!(home.paths().await.len(), 3);
}

/// Nobody is asked about what there is no room for. Where the room is gone
/// once they said yes, that is what is said, and their yes is there still.
#[tokio::test]
async fn a_write_without_room_asks_nobody_and_uses_no_yes_up() {
    let (home, turn) = turn().await;
    let (at, ten) = ("data/notes/a.txt", "ten bytes.");
    home.puts(home.sender, at, b"12345").await;
    let full = async |most: u64, args: Value| {
        home.rooms.at(home.sender, most);
        let refused = home.is_refused(&turn, "file.write", args).await;
        assert_eq!(refused, "storage_quota_reached");
    };
    // What it has is charged for until something else is in its place.
    full(14, writes(at, ten)).await;
    full(19, adds(at, ten, 5)).await;
    assert!(home.cards().await.is_empty());
    home.rooms.at(home.sender, 20);
    for args in [writes(at, ten), adds(at, ten, 5)] {
        let card = home.is_asked(&turn, "file.write", args.clone()).await;
        assert_eq!(home.charged(home.sender).await, 5);
        home.says(card, Verdict::AllowOnce).await.unwrap();
    }
    for _ in 0..2 {
        full(14, writes(at, ten)).await;
        full(19, adds(at, ten, 5)).await;
    }
    home.rooms.at(home.sender, 20);
    let wrote = home.does(&turn, "file.write", adds(at, ten, 5)).await;
    assert_eq!(wrote.unwrap()["written"]["size"], 15);
    assert_eq!(home.used(home.sender).await, 15);
    assert_eq!(home.cards().await.len(), 2);
}

/// A yes for good to a file is one for the folder it is in, and for whatever
/// is below. One to a file that is in no folder is for that file.
#[tokio::test]
async fn a_yes_for_good_is_for_a_folder_and_never_for_everything() {
    let (home, turn) = turn().await;
    let at = "data/notes/a.txt";
    let card = home.is_asked(&turn, "file.write", writes(at, "a")).await;
    home.says(card, Verdict::AllowAlways).await.unwrap();
    for at in [at, "data/notes/b.txt", "data/notes/old/c.txt"] {
        let wrote = home.does(&turn, "file.write", writes(at, "here")).await;
        assert!(wrote.unwrap().get("written").is_some(), "{at}");
    }
    let wrote = home.does(&turn, "file.write", adds(at, "!", 4)).await;
    assert!(wrote.unwrap().get("written").is_some());
    assert_eq!(home.cards().await.len(), 1);
    // Beside it, above it, and of a name that only begins alike.
    for at in ["data/more/a.txt", "data/notes.txt", "data/notes b/a.txt"] {
        home.is_asked(&turn, "file.write", writes(at, "here")).await;
    }

    let top = "data/top.txt";
    let card = home.is_asked(&turn, "file.write", writes(top, "a")).await;
    home.says(card, Verdict::AllowAlways).await.unwrap();
    for text in ["a", "b"] {
        let wrote = home.does(&turn, "file.write", writes(top, text)).await;
        assert!(wrote.unwrap().get("written").is_some());
    }
    for at in ["data/other.txt", "data/more/b.txt"] {
        home.is_asked(&turn, "file.write", writes(at, "here")).await;
    }
}

/// A move writes in each of its two places, and is asked about unless both
/// may be written.
#[tokio::test]
async fn a_move_is_allowed_where_both_of_its_places_are() {
    let (home, turn) = turn().await;
    for file in ["data/in/a.txt", "data/in/b.txt", "data/in/deep/c.txt"] {
        home.puts(home.sender, file, b"here").await;
    }
    let out = moves("data/in/a.txt", "data/out/a.txt");
    let card = home.is_asked(&turn, "file.move", out.clone()).await;
    let shown = facts(&[
        ("From", "data/in/a.txt"),
        ("To", "data/out/a.txt"),
        ("Size", "4 bytes"),
        (
            "Always allow covers",
            "Write anything in data/in/ and its subfolders",
        ),
        (
            "Always allow covers",
            "Write anything in data/out/ and its subfolders",
        ),
    ]);
    assert_eq!(home.last_card().await, (1, "Move a file".to_owned(), shown));
    assert_eq!(home.is_asked(&turn, "file.move", out.clone()).await, card);
    assert_eq!(home.paths().await[0], "data/in/a.txt");
    home.says(card, Verdict::AllowOnce).await.unwrap();
    let moved = home.does(&turn, "file.move", out.clone()).await.unwrap();
    assert_eq!(
        moved,
        json!({ "moved": { "to": "data/out/a.txt", "files": 1 } })
    );
    // It was for that one. Back is another, and so is the same once more.
    let back = moves("data/out/a.txt", "data/in/a.txt");
    home.is_allowed(&turn, "file.move", back).await;
    let again = home.is_asked(&turn, "file.move", out.clone()).await;
    assert_ne!(again, card);
    home.says(again, Verdict::Deny).await.unwrap();
    assert_eq!(
        home.is_refused(&turn, "file.move", out).await,
        "line_denied"
    );

    // One of the two places may be written for good, and then the other.
    let written = home.is_asked(&turn, "file.write", writes("data/in/n", "n"));
    home.says(written.await, Verdict::AllowAlways)
        .await
        .unwrap();
    let within = moves("data/in/a.txt", "data/in/deep/a.txt");
    home.does(&turn, "file.move", within).await.unwrap();
    let out = moves("data/in/b.txt", "data/out/b.txt");
    let card = home.is_asked(&turn, "file.move", out.clone()).await;
    let before = home.cards().await.len();
    home.says(card, Verdict::AllowAlways).await.unwrap();
    home.does(&turn, "file.move", out).await.unwrap();
    let back = moves("data/out/b.txt", "data/in/b.txt");
    home.does(&turn, "file.move", back).await.unwrap();
    // A folder in one of them goes there too, and none goes elsewhere.
    let folder = moves("data/in/deep/", "data/out/deep/");
    home.does(&turn, "file.move", folder).await.unwrap();
    assert_eq!(home.cards().await.len(), before);
    home.is_asked(&turn, "file.move", moves("data/out/deep/", "data/deep/"))
        .await;
    let shown = facts(&[
        ("From", "data/out/deep/"),
        ("To", "data/deep/"),
        ("Files", "2"),
        ("Size", "8 bytes"),
        (
            "Always allow covers",
            "Write anything in data/out/deep/ and its subfolders",
        ),
        (
            "Always allow covers",
            "Write anything in data/deep/ and its subfolders",
        ),
    ]);
    let (count, title, last) = home.last_card().await;
    assert_eq!((count, title.as_str()), (before + 1, "Move a folder"));
    assert_eq!(last, shown);
}

/// What is deleted is gone, so its person is asked each time, also where
/// everything may be written.
#[tokio::test]
async fn a_delete_is_asked_about_each_time() {
    let (home, turn) = turn().await;
    let card = home.is_asked(&turn, "file.write", writes("data/in/a.txt", "a"));
    home.says(card.await, Verdict::AllowAlways).await.unwrap();
    let here = async || {
        for at in ["data/in/a.txt", "data/in/deep/b.txt"] {
            home.does(&turn, "file.write", writes(at, "here"))
                .await
                .unwrap();
        }
    };
    here().await;
    let (mut asked, mut every) = (Vec::new(), 1);
    for (at, files, shown) in [
        (
            "data/in/a.txt",
            1,
            &[("Path", "data/in/a.txt"), ("Size", "4 bytes")][..],
        ),
        (
            "data/in/a.txt",
            1,
            &[("Path", "data/in/a.txt"), ("Size", "4 bytes")],
        ),
        (
            "data/in/",
            2,
            &[("Path", "data/in/"), ("Files", "2"), ("Size", "8 bytes")],
        ),
        (
            "data/",
            2,
            &[("Path", "data/"), ("Files", "2"), ("Size", "8 bytes")],
        ),
    ] {
        let card = home.is_asked(&turn, "file.delete", path(at)).await;
        every += 1;
        let (count, _, last) = home.last_card().await;
        assert_eq!((count, last), (every, facts(shown)), "{at}");
        let said = home.cards().await.pop().unwrap().sentence;
        assert_eq!(said.as_deref(), Some("What you delete is gone for good."));
        assert!(!asked.contains(&card));
        asked.push(card);
        assert_eq!(home.paths().await.len(), 2);
        let for_good = home.says(card, Verdict::AllowAlways).await.unwrap_err();
        assert_eq!(for_good.reason.as_str(), "asked_each_time");
        home.says(card, Verdict::AllowOnce).await.unwrap();
        let gone = home.does(&turn, "file.delete", path(at)).await.unwrap();
        assert_eq!(gone, json!({ "deleted": { "files": files } }));
        assert_eq!(home.paths().await.len(), 2 - files);
        here().await;
    }
    let card = home.is_asked(&turn, "file.delete", path("data/in/")).await;
    home.says(card, Verdict::Deny).await.unwrap();
    let denied = home
        .is_refused(&turn, "file.delete", path("data/in/"))
        .await;
    assert_eq!(denied, "line_denied");
    assert_eq!(home.paths().await.len(), 2);
}

/// A folder of many goes a part at a time, by the one yes there was to all
/// of it.
#[tokio::test]
async fn a_folder_of_many_is_asked_about_once_and_whole() {
    const MANY: usize = super::tree::DELETED_AT_ONCE as usize + 1;
    let (home, turn) = turn().await;
    for n in 0..MANY {
        home.puts(home.sender, &format!("data/many/{n}"), b"1")
            .await;
    }
    let card = home
        .is_asked(&turn, "file.delete", path("data/many/"))
        .await;
    let shown = facts(&[
        ("Path", "data/many/"),
        ("Files", &MANY.to_string()),
        ("Size", &format!("{MANY} bytes")),
    ]);
    let asks = (1, "Delete a folder".to_owned(), shown);
    assert_eq!(home.last_card().await, asks);
    home.says(card, Verdict::AllowOnce).await.unwrap();
    let gone = home.does(&turn, "file.delete", path("data/many/")).await;
    assert_eq!(gone.unwrap(), json!({ "deleted": { "files": MANY } }));
    assert_eq!(home.cards().await.len(), 1);
    assert_eq!(home.used(home.sender).await, 0);
}

/// A yes is to what was there when it was asked for: once any of it is
/// another file, its person is asked about that.
#[tokio::test]
async fn what_changed_between_its_card_and_the_yes_is_asked_about_anew() {
    let (home, turn) = turn().await;
    let me = by_device(home.sender);
    let all = [
        ("file.write", writes("data/in/a.txt", "from the turn")),
        ("file.move", moves("data/in/a.txt", "data/out/a.txt")),
        ("file.delete", path("data/in/a.txt")),
        ("file.move", moves("data/in/", "data/out/")),
        ("file.delete", path("data/in/")),
    ];
    for (n, (named, args)) in all.into_iter().enumerate() {
        let here = [("data/in/a.txt", b"first"), ("data/in/b.txt", b"other")];
        for (at, bytes) in here {
            home.puts(home.sender, at, bytes).await;
        }
        let card = home.is_asked(&turn, named, args.clone()).await;
        home.says(card, Verdict::AllowOnce).await.unwrap();
        // As many bytes as before, in as many files.
        home.puts(home.sender, "data/in/a.txt", format!("then{n}").as_bytes())
            .await;
        let before = home.everything(home.sender).await;
        assert_ne!(
            home.is_asked(&turn, named, args.clone()).await,
            card,
            "{named}"
        );
        assert_eq!(home.everything(home.sender).await, before);
    }
    // One file for another, each of which was there before.
    home.puts(home.sender, "data/x.txt", b"small").await;
    let card = home.is_asked(&turn, "file.delete", path("data/in/")).await;
    home.says(card, Verdict::AllowOnce).await.unwrap();
    for (from, to) in [
        ("data/in/b.txt", "data/b.txt"),
        ("data/x.txt", "data/in/b.txt"),
    ] {
        home.does(&me, "file.move", moves(from, to)).await.unwrap();
    }
    let other = home.is_asked(&turn, "file.delete", path("data/in/")).await;
    assert_ne!(other, card);
    // Put back, it is what was allowed.
    for (from, to) in [
        ("data/in/b.txt", "data/x.txt"),
        ("data/b.txt", "data/in/b.txt"),
    ] {
        home.does(&me, "file.move", moves(from, to)).await.unwrap();
    }
    let gone = home.does(&turn, "file.delete", path("data/in/")).await;
    assert_eq!(gone.unwrap(), json!({ "deleted": { "files": 2 } }));
}

/// It is decided by the transaction that writes, whatever was so when it was
/// looked at: the file was written, or the yes was used by another.
#[tokio::test]
async fn a_write_is_decided_again_as_it_is_made() {
    for is_used_up in [true, false] {
        let (home, turn) = turn().await;
        let (at, args) = ("data/in/a.txt", writes("data/in/a.txt", "turn"));
        home.puts(home.sender, at, b"first").await;
        let card = home.is_asked(&turn, "file.write", args.clone()).await;
        home.says(card, Verdict::AllowOnce).await.unwrap();
        let slow = home.rooms.holds_next();
        let meanwhile = async {
            slow.came.await.unwrap();
            if is_used_up {
                let wrote = home.does(&turn, "file.write", args.clone()).await;
                assert!(wrote.unwrap().get("written").is_some());
            }
            home.puts(home.sender, at, b"later").await;
            slow.go.send(()).unwrap();
        };
        let (came, ()) = tokio::join!(home.does(&turn, "file.write", args.clone()), meanwhile);
        let again = came.unwrap()["asked"]["card"].clone();
        assert_ne!(again, json!(card));
        assert_eq!(home.text(at).await.as_deref(), Some("later"));
        assert_eq!(home.used(home.sender).await, 5);
    }
}

/// Nor is anyone asked about a file whose place was taken meanwhile, or that
/// is no longer what the turn has seen.
#[tokio::test]
async fn nobody_is_asked_about_what_became_impossible_while_it_was_looked_at() {
    let (home, turn) = turn().await;
    home.puts(home.sender, "data/b.txt", b"first").await;
    let meanwhile = async |args: Value, at: &str| {
        let slow = home.rooms.holds_next();
        let changes = async {
            slow.came.await.unwrap();
            home.puts(home.sender, at, b"later").await;
            slow.go.send(()).unwrap();
        };
        tokio::join!(home.does(&turn, "file.write", args), changes).0
    };
    let taken = meanwhile(writes("data/in", "a folder's"), "data/in/a.txt").await;
    let taken = taken.unwrap_err();
    assert_eq!(taken.refusal().reason.as_str(), "file_path_taken");
    let mut seen = writes("data/b.txt", "from the turn");
    seen["seen"] = 1.into();
    let changed = meanwhile(seen, "data/b.txt").await.unwrap();
    assert_eq!(changed["changed"]["revision"], 3);
    assert!(home.cards().await.is_empty());
}

/// A person chose to, and nobody is asked.
#[tokio::test]
async fn a_person_does_as_they_like_with_their_own() {
    let home = live_home().await;
    let me = by_device(home.sender);
    for (named, args, answer) in [
        (
            "file.write",
            writes("data/in/a.txt", "a"),
            json!({ "written": { "revision": 1, "size": 1 } }),
        ),
        (
            "file.write",
            adds("data/in/a.txt", "b", 1),
            json!({ "written": { "revision": 2, "size": 2 } }),
        ),
        (
            "file.move",
            moves("data/in/a.txt", "data/b.txt"),
            json!({ "moved": { "to": "data/b.txt", "files": 1 } }),
        ),
        (
            "file.delete",
            path("data/"),
            json!({ "deleted": { "files": 1 } }),
        ),
    ] {
        assert_eq!(home.does(&me, named, args).await.unwrap(), answer);
    }
    assert!(home.cards().await.is_empty());
}
