// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A program at its terminal, from the moment it is opened to its end.

use std::pin::pin;
use std::task::{Context, Poll, Waker};
use std::time::Duration;

use arca::Lane;
use opus::testkit::locus::backends::message::Size;
use opus::testkit::locus::backends::{Code, Operation};

use super::*;
use crate::support::Folder;

/// A home with a shell, which is played as `echoes` does.
async fn with_shell() -> Home {
    let home = Home::open().await;
    home.backends.plays("the-shell", || echoes);
    home.creates(&shell()).await.unwrap();
    home
}

#[tokio::test]
async fn a_terminal_is_opened_typed_at_sized_and_closed() {
    let home = with_shell().await;
    let speaks = home.speaks();
    let opened = home.acts(raw(&opening("shell"))).await.unwrap();
    let session = RunId::parse(opened["opened"]["session"].as_str().unwrap()).unwrap();
    let [(process, start)] = home.backends.running().try_into().unwrap();
    assert!(start.argv.is_empty());
    assert_eq!(start.size, Some(Size { rows: 24, cols: 80 }));
    // Its folder is the program's own, and its person's athanor's.
    assert!(start.process.home_id.is_some());
    assert_eq!(start.of.owner.athanor, home.athanor().to_string());
    assert_eq!(home.stands().await, ("open".to_owned(), None));

    let mut shown = home.watches("shell", session, None).await.unwrap();
    assert_eq!(shows(&mut shown).await, "$ ");
    home.types("shell", session, "ls").await.unwrap();
    assert_eq!(shows(&mut shown).await, "ls");
    home.gives(&sizing("shell", session, 132, 50))
        .await
        .unwrap();
    let larger = Size {
        rows: 50,
        cols: 132,
    };
    assert_eq!(home.backends.running()[0].1.size, Some(larger));
    assert_eq!(home.backends.told(&process), [b"ls".to_vec()]);

    home.closes("shell", session).await.unwrap();
    assert_eq!(shows(&mut shown).await, "ended: It was closed.");
    assert!(shown.next().await.is_none());
    home.backends.until_running(0).await;
    let closed = ("ended".to_owned(), Some("It was closed.".to_owned()));
    assert_eq!(home.stands().await, closed);
    // Closed again it is closed, and nothing else is done there any more.
    home.closes("shell", session).await.unwrap();
    let typed = home.types("shell", session, "x").await.unwrap_err();
    assert_eq!(refused(&typed), (Class::Conflict, "session_ended"));
    // Whoever comes to it now is told its end.
    let mut late = home.watches("shell", session, None).await.unwrap();
    assert_eq!(shows(&mut late).await, "ended: It was closed.");
    assert!(late.next().await.is_none());
    speaks.cancel();
}

/// Everything a program wrote before it ended is shown, and then why.
#[tokio::test]
async fn a_program_that_ends_by_itself_is_read_to_its_end() {
    let home = with_shell().await;
    let session = home.opens("shell").await.unwrap();
    home.types("shell", session, "exit").await.unwrap_err();
    let mut shown = home.watches("shell", session, None).await.unwrap();
    assert_eq!(shows(&mut shown).await, "$ ");
    assert_eq!(shows(&mut shown).await, "bye");
    assert_eq!(shows(&mut shown).await, "ended: It ended with status 3.");
    let ended = (
        "ended".to_owned(),
        Some("It ended with status 3.".to_owned()),
    );
    assert_eq!(home.stands().await, ended);
}

/// A person who comes back reads on, each of their pages at its own pace.
#[tokio::test]
async fn whoever_comes_back_to_a_terminal_reads_on() {
    let home = with_shell().await;
    let session = home.opens("shell").await.unwrap();
    let mut one = home.watches("shell", session, None).await.unwrap();
    assert_eq!(shows(&mut one).await, "$ ");
    drop(one);
    home.types("shell", session, "a").await.unwrap();
    let mut other = home.watches("shell", session, None).await.unwrap();
    assert_eq!(shows(&mut other).await, "$ ");
    let last = other.next().await.unwrap();
    home.types("shell", session, "b").await.unwrap();
    let mut on = home
        .watches("shell", session, Some(last.seq.0))
        .await
        .unwrap();
    assert_eq!(shows(&mut on).await, "b");
    assert_eq!(shows(&mut other).await, "b");
}

/// Nobody is asked faster than somebody reads: what a program writes waits
/// at the service, and who is behind loses the oldest and is told.
#[tokio::test]
async fn a_slow_reader_loses_the_oldest_and_is_told() {
    let home = with_shell().await;
    let session = home.opens("shell").await.unwrap();
    let (process, _) = home.backends.running().remove(0);
    let mut slow = home.watches("shell", session, None).await.unwrap();
    assert_eq!(shows(&mut slow).await, "$ ");
    let page = "x".repeat(32_000);
    for _ in 0..12 {
        home.backends
            .has(&process, vec![Does::Writes(page.clone().into_bytes())]);
    }
    let mut quick = home.watches("shell", session, Some(1)).await.unwrap();
    for _ in 0..12 {
        assert_eq!(shows(&mut quick).await, page);
    }
    // What is held is 256 KiB of it: eight of the twelve.
    assert_eq!(shows(&mut slow).await, "missed 4");
    for _ in 0..8 {
        assert_eq!(shows(&mut slow).await, page);
    }
    home.types("shell", session, "z").await.unwrap();
    assert_eq!(shows(&mut slow).await, "z");
}

#[tokio::test]
async fn what_was_opened_under_a_key_is_opened_once() {
    let home = with_shell().await;
    let opens = |key: &'static str| home.acts(keyed(key, &OPENING));
    let first = opens("o1").await.unwrap();
    assert_eq!(opens("o1").await.unwrap(), first);
    assert_eq!(home.backends.running().len(), 1);
    assert_ne!(opens("o2").await.unwrap(), first);
}

/// What is typed is held to what the terminal takes in a minute, and to
/// nothing of its person's. What it comes to there is no other terminal's, and
/// whoever it is not theirs to type to uses up nothing of it.
#[tokio::test]
async fn a_terminal_takes_so_much_in_a_minute() {
    const PIECES: usize = 64;
    let home = with_shell().await;
    let one = home.opens("shell").await.unwrap();
    let (process, _) = home.backends.running().remove(0);
    let other = home.opens("shell").await.unwrap();
    let minute = 60_000;
    home.clock.advance_ms(minute - home.clock.now().0 % minute);
    let piece = vec![b'x'; 65_536];
    let gives = async |session| home.gives(&typing("shell", session, &piece)).await;
    let stranger = person(people().seated[1]);
    let typed = typing("shell", one, &piece);
    let no = home.gives_as(&stranger, &typed).await.unwrap_err();
    assert_eq!(refused(&no), (Class::Conflict, "session_ended"));
    for _ in 0..PIECES {
        gives(one).await.unwrap();
    }
    let no = gives(one).await.unwrap_err();
    assert_eq!(refused(&no), (Class::RateLimited, "rate_limited"));
    // It is as large as its window all the same, and others are typed to.
    home.gives(&sizing("shell", one, 90, 30)).await.unwrap();
    gives(other).await.unwrap();
    home.opens("shell").await.unwrap();
    assert_eq!(home.backends.told(&process).len(), PIECES);
    home.clock.advance_ms(minute);
    gives(one).await.unwrap();
}

static OPENING: std::sync::LazyLock<Value> = std::sync::LazyLock::new(|| opening("shell"));

#[tokio::test]
async fn what_is_no_input_and_what_is_no_session_is_refused() {
    let home = with_shell().await;
    let session = home.opens("shell").await.unwrap();
    for base64 in ["!!!!", "aGk", &b64::encode(&[0; 65_537])] {
        let input = json!({ "base64": base64 });
        let args = json!({ "program": "shell", "session": session, "input": input });
        let no = home.gives(&args).await.unwrap_err();
        assert_eq!(no.class(), Class::InvalidArgument, "{base64:.8}");
    }
    let other = json!({ "program": "other", "way": "terminal", "command": "the-shell",
        "folder": { "scratch": {} } });
    home.creates(&other).await.unwrap();
    let nobodys = RunId::mint(1, [9; 10]);
    for (name, id) in [("other", session), ("shell", nobodys), ("none", session)] {
        // Whether it ever was is said of none that does not go on.
        let typed = if id == nobodys {
            (Class::Conflict, "session_ended")
        } else {
            (Class::NotFound, "session_not_found")
        };
        let no = home.types(name, id, "x").await.unwrap_err();
        assert_eq!(refused(&no), typed, "{name}");
        assert_eq!(
            home.closes(name, id).await.unwrap_err().class(),
            Class::NotFound
        );
        let no = home.watches(name, id, None).await.err().unwrap();
        assert_eq!(no.class(), Class::NotFound);
    }
    let no = home.opens("none").await.unwrap_err();
    assert_eq!(refused(&no), (Class::NotFound, "program_not_found"));
    // Another person finds none of it.
    let stranger = Home {
        who: person(people().seated[1]),
        ..home
    };
    let no = stranger.types("shell", session, "x").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Conflict, "session_ended"));
    assert!(stranger.lists().await.is_empty());
    assert_eq!(
        stranger
            .backends
            .told(&stranger.backends.running()[0].0)
            .len(),
        0
    );
}

/// What `work` comes to where it waits for nothing at all.
fn at_once<T>(work: impl Future<Output = T>) -> Option<T> {
    let mut told = Context::from_waker(Waker::noop());
    match pin!(work).poll(&mut told) {
        Poll::Ready(done) => Some(done),
        Poll::Pending => None,
    }
}

/// A key that is pressed writes nothing: with somebody at the home's one writer
/// it goes to the program all the same. Whoever names a session that is none of
/// theirs that goes on is told so without a look at any row, or at what they
/// brought, however many names they make up.
#[tokio::test]
async fn typing_waits_for_no_writer_and_a_name_of_no_session_for_nothing() {
    let folder = Folder::new();
    let backends = FakeBackends::serve().await;
    let at = backends.address();
    let home = Home::within(&folder, backends, at).await;
    home.signs_for(&shell(), false).await;
    let session = home.opens("shell").await.unwrap();
    let (process, _) = home.backends.running().remove(0);
    let ended = home.opens("shell").await.unwrap();
    home.closes("shell", ended).await.unwrap();
    let nobodys = |nth: u64| RunId::mint(nth, [9; 10]);
    let over = (Class::Conflict, "session_ended");

    // Once the Gate let a call in, its owner has it.
    let input = async |session: RunId, base64: &str| {
        let input = json!({ "base64": base64 });
        let args = json!({ "program": "shell", "session": session, "input": input });
        let call = home
            .sanctum
            .gate()
            .admit::<ProgramInput>(&home.who, raw(&args));
        call.await.unwrap()
    };
    let typed = input(session, "eA==").await;
    assert!(at_once(ProgramHandlers::input(&*home.opus, typed)).is_none());
    for session in [ended, nobodys(0)] {
        let typed = input(session, "no base64").await;
        let said = at_once(ProgramHandlers::input(&*home.opus, typed));
        let why = said.expect("it waits for something").unwrap_err();
        assert_eq!((why.class, why.reason.as_str()), over);
    }

    // So many refusals of an hour are written down, and the rest is counted.
    for nth in 0..100 {
        home.types("shell", nobodys(nth), "x").await.unwrap_err();
    }
    let (at_work, begun) = tokio::sync::oneshot::channel();
    let (release, released) = std::sync::mpsc::channel::<()>();
    let store = home.sanctum.store().clone();
    let busy = tokio::spawn(async move {
        let holds = store.write(Lane::Control, move |_| {
            let _ = at_work.send(());
            let _ = released.recv();
            Ok::<_, Refusal>(())
        });
        holds.await.unwrap();
    });
    begun.await.unwrap();
    let meanwhile = async {
        for _ in 0..100 {
            home.types("shell", session, "x").await.unwrap();
        }
        for nth in 0..1_000 {
            let no = home.types("shell", nobodys(nth), "x").await.unwrap_err();
            assert_eq!(refused(&no), over);
        }
    };
    let meanwhile = tokio::time::timeout(Duration::from_secs(60), meanwhile);
    meanwhile.await.expect("a key waits for the writer");
    assert_eq!(home.backends.told(&process).len(), 100);
    drop(release);
    busy.await.unwrap();
}

/// Two at once are two sessions of one program, which the service is told to
/// run once.
#[tokio::test]
async fn two_openings_of_one_program_at_once_are_two_sessions() {
    let home = with_shell().await;
    // The second comes while the first is still being made ready.
    home.backends.holds(Operation::Sync);
    let (first, second, ()) = tokio::join!(home.opens("shell"), home.opens("shell"), async {
        home.backends.until_heard(Operation::Sync).await;
        home.backends.lets_go(Operation::Sync);
    });
    let (first, second) = (first.unwrap(), second.unwrap());
    assert_ne!(first, second);
    let running = home.backends.running();
    assert_eq!(running.len(), 2);
    assert_eq!(running[0].1.of, running[1].1.of);
    for (at, session) in [first, second].into_iter().enumerate() {
        home.types("shell", session, &at.to_string()).await.unwrap();
        let mut shown = home.watches("shell", session, None).await.unwrap();
        assert_eq!(shows(&mut shown).await, "$ ");
        assert_eq!(shows(&mut shown).await, at.to_string());
    }
}

/// An answer that was lost leaves the session opening until whoever uses it
/// asks again: it is the same process.
#[tokio::test]
async fn an_opening_whose_answer_was_lost_is_the_same_process_asked_again() {
    let home = with_shell().await;
    home.backends.loses(Operation::Open);
    let session = home.opens("shell").await.unwrap();
    assert_eq!(home.stands().await.0, "opening");
    assert_eq!(home.backends.running().len(), 1);
    home.types("shell", session, "hi").await.unwrap();
    assert_eq!(home.stands().await.0, "open");
    let [(process, _)] = home.backends.running().try_into().unwrap();
    assert_eq!(home.backends.told(&process), [b"hi".to_vec()]);
}

/// What was typed and not answered may have been typed. Nobody types it
/// again of themselves.
#[tokio::test]
async fn a_lost_answer_to_what_was_typed_is_uncertain() {
    let home = with_shell().await;
    let session = home.opens("shell").await.unwrap();
    let (process, _) = home.backends.running().remove(0);
    home.backends.loses(Operation::Input);
    let no = home.types("shell", session, "once").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Uncertain, "program_uncertain"));
    assert_eq!(home.backends.told(&process), [b"once".to_vec()]);
    // It goes on all the same.
    home.types("shell", session, "two").await.unwrap();
    assert_eq!(home.backends.told(&process).len(), 2);
}

/// Its end is written down first, and is owed to the service until it says
/// that nothing of the process is held.
#[tokio::test]
async fn a_close_whose_answer_is_lost_is_asked_for_again() {
    let home = with_shell().await;
    let session = home.opens("shell").await.unwrap();
    home.backends.loses(Operation::Close);
    home.backends.refuses(Operation::Close, Code::Unavailable);
    home.closes("shell", session).await.unwrap();
    assert_eq!(home.stands().await.0, "ended");
    assert_eq!(home.backends.running().len(), 1);
    let speaks = home.speaks();
    home.backends.until_running(0).await;
    speaks.cancel();
}

#[tokio::test]
async fn what_the_service_refuses_to_start_has_ended_and_says_why() {
    for (code, reason, says) in [
        (
            Code::HomeOverCap,
            "program_folder_full",
            "Its folder is full.",
        ),
        (
            Code::Capacity,
            "program_no_room",
            "There wasn't enough room to run it.",
        ),
        (
            Code::BadRequest,
            "program_not_run",
            "It couldn't be started.",
        ),
    ] {
        let home = with_shell().await;
        home.backends.refuses(Operation::Open, code);
        let no = home.opens("shell").await.unwrap_err();
        assert_eq!(refused(&no).1, reason);
        assert_eq!(
            home.stands().await,
            ("ended".to_owned(), Some(says.to_owned()))
        );
        // The next is another.
        home.opens("shell").await.unwrap();
        assert_eq!(home.stands().await.0, "open");
    }
}

#[tokio::test]
async fn a_home_without_the_service_opens_nothing_and_keeps_nothing_open() {
    let home = with_shell().await;
    home.backends.is_down(true);
    let no = home.opens("shell").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Unavailable, "programs_unavailable"));
    // Nothing was begun of it.
    let listed = &home.lists().await[0];
    assert_eq!([&listed["sessions"], &listed["ended"]], [&json!([]); 2]);
    home.backends.is_down(false);
    home.opens("shell").await.unwrap();
}

/// The last few that ended are told in the order they did, whichever of them
/// was opened first and however little time there was between. The first that
/// ended is forgotten first.
#[tokio::test]
async fn the_last_sessions_that_ended_are_told_the_last_one_first() {
    for order in [[5, 4, 3, 2, 1, 0], [2, 0, 5, 1, 4, 3]] {
        let home = with_shell().await;
        let mut open = Vec::new();
        for _ in 0..6 {
            open.push(home.opens("shell").await.unwrap());
        }
        for nth in order {
            home.closes("shell", open[nth]).await.unwrap();
        }
        let ended = async || {
            let listed = home.lists().await;
            let ended = listed[0]["ended"].as_array().unwrap().iter();
            let named = ended.map(|it| serde_json::from_value(it["session"].clone()).unwrap());
            named.collect::<Vec<RunId>>()
        };
        let last: Vec<_> = order.iter().rev().map(|nth| open[*nth]).collect();
        assert_eq!(ended().await, last[..4]);
        home.opens("shell").await.unwrap();
        assert_eq!(ended().await, last[..3]);
    }
}

/// A program has so many at once. A list shows each of them, so that their
/// person can close it, and of those that ended the last few.
#[tokio::test]
async fn a_program_has_only_so_many_sessions() {
    let home = with_shell().await;
    let mut open = Vec::new();
    for _ in 0..16 {
        open.push(home.opens("shell").await.unwrap());
    }
    let no = home.opens("shell").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Conflict, "program_sessions_limit"));
    let speaks = home.speaks();
    home.closes("shell", open[3]).await.unwrap();
    // The place of one that was closed is there again once the service says.
    home.backends.until_running(15).await;
    let last = home.opens("shell").await.unwrap();
    let shown = async |which: &str| -> Vec<RunId> {
        let listed = home.lists().await;
        let its = listed[0][which].as_array().unwrap().iter();
        let named = its.map(|it| serde_json::from_value(it["session"].clone()).unwrap());
        named.collect()
    };
    let closed = open.remove(3);
    open.push(last);
    open.reverse();
    assert_eq!(shown("sessions").await, open);
    assert_eq!(shown("ended").await, [closed]);
    for (nth, session) in open.iter().enumerate() {
        home.closes("shell", *session).await.unwrap();
        assert_eq!(shown("sessions").await, open[nth + 1..]);
        assert_eq!(shown("ended").await.len(), (nth + 2).min(4));
    }
    speaks.cancel();
}
