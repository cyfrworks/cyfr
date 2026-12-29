// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home that does not open ends with, in a process of its own, as
//! `host_control.json` names each end. `cyfrd.rs` has those of one that did.

use prima::testkit::{integer, own_vectors, text};
use prima::{Activation, Generation};

use super::*;

/// The code of `end`.
pub(crate) fn code(end: &str) -> i32 {
    let vectors = own_vectors("host_control");
    let mut ends = vectors.cases("ends").iter();
    let end = ends.find(|it| text(&it["why"]) == end).unwrap();
    i32::try_from(integer(&end["code"])).unwrap()
}

/// A home that was open once, and closed.
pub(crate) fn closed() -> (Place, Teller) {
    let place = Place::new();
    let teller = teller(&place.at("run/teller.sock"));
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    let started = Started::open(&place, &description);
    started.tells(Signal::TERM);
    assert_eq!(started.ended().0, code("drained"));
    (place, teller)
}

/// How the home of `place` ends when it is started again.
fn again(place: &Place) -> (i32, String) {
    let description = place.describes(port(), &json!({}));
    runs(&["serve", "--description", description.to_str().unwrap()])
}

fn files(folder: &Path) -> usize {
    std::fs::read_dir(folder).unwrap().count()
}

#[test]
fn a_home_whose_restore_is_not_declared_opens_no_file_and_asks_no_teller() {
    let place = Place::new();
    let teller_at = place.at("run/teller.sock");
    let nobody = UnixListener::bind(&teller_at).unwrap();
    nobody.set_nonblocking(true).unwrap();
    let vectors = own_vectors("host_control");
    let bar = vectors.section("restore_bar");
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    let starts = |value: Option<&str>| {
        Started::with(&place, |pipe| {
            let mut serves = serves(&description, pipe);
            serves
                .env_remove(text(&bar["name"]))
                .envs(value.map(|value| (text(&bar["name"]), value)));
            serves
        })
    };
    for case in bar["cases"].as_array().unwrap() {
        if case["barred"] == false {
            continue;
        }
        let started = starts(case["value"].as_str());
        assert_eq!(started.line(), None);
        let (ended, said) = started.ended();
        assert_eq!(ended, code("restore_barred"), "{}: {said}", case["why"]);
        assert!(said.contains(text(&bar["name"])), "{said}");
        assert_eq!(files(&place.at("home")), 0);
        let asked = nobody.accept().map(drop).unwrap_err();
        assert_eq!(asked.kind(), std::io::ErrorKind::WouldBlock);
    }
    // One that is there and says nothing bars nothing.
    drop(nobody);
    std::fs::remove_file(&teller_at).unwrap();
    let _teller = teller(&teller_at);
    for case in bar["cases"].as_array().unwrap() {
        if case["barred"] == true {
            continue;
        }
        let started = starts(case["value"].as_str()).ready();
        started.tells(Signal::TERM);
        assert_eq!(started.ended().0, code("drained"), "{}", case["why"]);
    }
}

#[test]
fn a_file_this_release_cannot_open_is_left_for_somebody_to_look_at() {
    let (place, _teller) = closed();
    let home = place.at("home");
    let shut = |mode| {
        let file = std::fs::Permissions::from_mode(mode);
        std::fs::set_permissions(home.join("home.db"), file).unwrap();
    };
    shut(0o644);
    let (ended, said) = again(&place);
    assert_eq!(ended, code("exposed"), "{said}");
    shut(0o600);

    // A release that comes after this one has been here.
    let later = "INSERT INTO migrations (domain, number, digest, release, at) \
                 SELECT domain, 9999, digest, release, at FROM migrations LIMIT 1";
    arca::testkit::by_hand(&home, later);
    let (ended, said) = again(&place);
    assert_eq!(ended, code("unknown_migration"), "{said}");
    assert!(said.contains("does not know"), "{said}");
    arca::testkit::by_hand(&home, "DELETE FROM migrations WHERE number = 9999");

    // Or one that had another of the same number.
    let other = |digit: &str| {
        let sql = format!(
            "UPDATE migrations SET digest = '{digit}' || substr(digest, 2) \
             WHERE rowid = (SELECT max(rowid) FROM migrations)"
        );
        arca::testkit::by_hand(&home, &sql);
    };
    other("x");
    let (ended, said) = again(&place);
    assert_eq!(ended, code("changed_migration"), "{said}");
    other("s");

    // Put right again, it opens: none of them changed anything.
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    let started = Started::open(&place, &description);
    started.tells(Signal::TERM);
    let exit = json!({ "t": "exit", "generation": 2 });
    assert_eq!(started.line(), Some(exit));
}

#[test]
fn a_file_older_than_one_that_was_served_is_not_opened() {
    let (place, teller) = closed();
    teller.openings.lock().unwrap().push(Opening {
        activation: Activation::mint(1, [1; 10]),
        generation: Generation::new(9).unwrap(),
        authority_rev: 0,
    });
    let (ended, said) = again(&place);
    assert_eq!(ended, code("rolled_back"), "{said}");
    assert!(said.contains("put back"), "{said}");
}

#[test]
fn a_file_that_is_no_homes_is_a_fault() {
    let (place, _teller) = closed();
    let file = place.at("home/home.db");
    // Every page of it but what says that it is one of SQLite's.
    let mut bytes = std::fs::read(&file).unwrap();
    bytes[100..].fill(0xff);
    std::fs::write(&file, bytes).unwrap();
    let (ended, said) = again(&place);
    assert_eq!(ended, code("corrupt"), "{said}");
}

/// A row that no release wrote, found by whoever collects what nobody holds.
/// The home is open by then, and does not go on.
#[test]
fn a_home_that_finds_its_file_corrupt_ends_as_a_fault() {
    let (place, _teller) = closed();
    let row = "INSERT INTO blobs (scope_id, digest, held_by, charged_to, size, state, staged_by, \
               at) VALUES ('nobody', 'nothing', 'none', 'nobody', 1, 'dropping', 'none', 0)";
    arca::testkit::by_hand(&place.at("home"), row);
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    let started = Started::open(&place, &description);
    let began = Instant::now();
    assert_eq!(started.line(), None, "it does not say that it closed");
    let (ended, said) = started.ended();
    assert_eq!(ended, code("corrupt"), "{said}");
    assert!(said.contains("file_corrupt"), "{said}");
    // Looking again would find the same.
    let within = began.elapsed();
    assert!(within < Duration::from_secs(5), "{within:?}");
}

/// One that is never there, one that takes a greeting and says nothing, one
/// that comes late and does the same, and one that comes late and is silent
/// once it is told which opening this is. Each is waited for as long, so all
/// at once.
#[test]
fn a_teller_that_does_not_answer_is_waited_for_so_long_and_no_longer() {
    let places = ["absent", "silent", "late", "held"].map(|_| Place::new());
    let [_absent, silent, late, held] = places.each_ref().map(|it| it.at("run/teller.sock"));
    let _silent = UnixListener::bind(silent).unwrap();
    let began = Instant::now();
    let started = places.each_ref().map(|place| {
        let description = place.describes(port(), &json!({ "status_fd": 5 }));
        Started::new(place, &description)
    });
    thread::sleep(Duration::from_secs(4));
    let _late = UnixListener::bind(late).unwrap();
    let held = Teller::new(&held, Does::Keep);
    let ends = [
        "teller_absent",
        "teller_silent",
        "teller_silent",
        "teller_silent",
    ];
    for (started, end) in started.into_iter().zip(ends) {
        assert_eq!(started.line(), None);
        let (ended, said) = started.ended();
        assert_eq!(ended, code(end), "{said}");
        assert!(said.contains("teller does not answer"), "{said}");
    }
    let waited = began.elapsed();
    assert!(waited > Duration::from_secs(9), "{waited:?}");
    assert!(waited < Duration::from_secs(13), "{waited:?}");
    // The last was asked for its floor, and then told of the opening.
    held.kept.try_recv().unwrap();
    let homes = places.each_ref().map(|place| files(&place.at("home")) > 0);
    assert_eq!(homes, [false, false, false, true]);
}

/// The supervisor goes, or says stop, while the teller has yet to answer the
/// home that has its file.
#[test]
fn a_home_that_is_stopped_as_it_opens_ends_at_once_having_said_nothing() {
    let place = Place::new();
    let teller_at = place.at("run/teller.sock");
    let teller = Teller::new(&teller_at, Does::Keep);
    for is_told in [false, true] {
        let description = place.describes(port(), &json!({ "status_fd": 5 }));
        let (started, read) = Started::unheard(&place, |pipe| serves(&description, pipe));
        teller.kept.recv_timeout(WITHIN).unwrap();
        let began = Instant::now();
        let heard = if is_told {
            started.tells(Signal::TERM);
            Some(read)
        } else {
            drop(read);
            None
        };
        let (ended, said) = started.ended();
        assert_eq!((ended, &*said), (code("stopped_before_open"), ""));
        let within = began.elapsed();
        assert!(within < Duration::from_secs(5), "{within:?}");
        // Nobody writes to it any more, and nobody has.
        let mut lines = String::new();
        heard.map(|mut read| read.read_to_string(&mut lines).unwrap());
        assert_eq!(lines, "");
    }
    // It let go of its file, and the next opening goes on from there.
    drop(teller);
    std::fs::remove_file(&teller_at).unwrap();
    let _teller = self::teller(&teller_at);
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    let started = Started::open(&place, &description);
    started.tells(Signal::TERM);
    let exit = json!({ "t": "exit", "generation": 3 });
    assert_eq!(started.line(), Some(exit));
}

/// What `exits_unlisted` is of: whoever is killed says nothing and leaves no
/// code, and the home opens again when it is asked for.
#[test]
fn a_home_that_is_killed_leaves_no_code_and_opens_again() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    let mut started = Started::open(&place, &description);
    started.tells(Signal::KILL);
    assert_eq!(started.line(), None);
    assert_eq!(started.process.wait().unwrap().code(), None);
    let vectors = own_vectors("host_control");
    let unlisted = vectors.section("exits_unlisted");
    assert_eq!(
        *unlisted,
        json!({ "code": "back_off", "signal": "back_off" })
    );
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    drop(Started::open(&place, &description));
}

/// Each test here holds an end to what it is said to say.
#[test]
fn a_home_that_was_drained_is_the_only_one_that_says_exit() {
    let vectors = own_vectors("host_control");
    let ends = vectors.cases("ends").iter();
    let says: Vec<_> = ends.filter(|end| end["exit_line"] == true).collect();
    assert_eq!(
        says,
        [&json!({ "why": "drained", "code": 0, "exit_line": true })]
    );
}
