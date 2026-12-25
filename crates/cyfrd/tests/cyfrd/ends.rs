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
fn closed() -> (Place, Arc<Mutex<Vec<Opening>>>) {
    let place = Place::new();
    let told = teller(&place.at("run/teller.sock"));
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    let started = Started::open(&place, &description);
    started.tells(Signal::TERM);
    assert_eq!(started.ended().0, code("drained"));
    (place, told)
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
            let mut starts = Command::new("sh");
            starts
                .args(["-c", "exec \"$0\" serve --description \"$1\" 5>\"$2\""])
                .arg(env!("CARGO_BIN_EXE_cyfrd"))
                .args([&description, pipe])
                .env_remove(text(&bar["name"]))
                .envs(value.map(|value| (text(&bar["name"]), value)))
                .stdin(Stdio::null());
            starts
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
    let _told = teller(&teller_at);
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
    let (place, _told) = closed();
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
    let (place, told) = closed();
    told.lock().unwrap().push(Opening {
        activation: Activation::mint(1, [1; 10]),
        generation: Generation::new(9).unwrap(),
    });
    let (ended, said) = again(&place);
    assert_eq!(ended, code("rolled_back"), "{said}");
    assert!(said.contains("put back"), "{said}");
}

#[test]
fn a_file_that_is_no_homes_is_a_fault() {
    let (place, _told) = closed();
    let file = place.at("home/home.db");
    // Every page of it but what says that it is one of SQLite's.
    let mut bytes = std::fs::read(&file).unwrap();
    bytes[100..].fill(0xff);
    std::fs::write(&file, bytes).unwrap();
    let (ended, said) = again(&place);
    assert_eq!(ended, code("corrupt"), "{said}");
}

/// One that is not there, and one that takes a greeting and says nothing.
/// Each is waited for as long, so both at once.
#[test]
fn a_teller_that_does_not_answer_is_asked_again_by_starting_again() {
    let (absent, silent) = (Place::new(), Place::new());
    let _teller = UnixListener::bind(silent.at("run/teller.sock")).unwrap();
    let began = Instant::now();
    let started = [&absent, &silent].map(|place| {
        let description = place.describes(port(), &json!({ "status_fd": 5 }));
        Started::new(place, &description)
    });
    let mut ends = ["teller_absent", "teller_silent"].into_iter();
    for started in started {
        assert_eq!(started.line(), None);
        let (ended, said) = started.ended();
        assert_eq!(ended, code(ends.next().unwrap()), "{said}");
        assert!(said.contains("teller does not answer"), "{said}");
    }
    let waited = began.elapsed();
    assert!(waited > Duration::from_secs(9), "{waited:?}");
    for place in [&absent, &silent] {
        assert_eq!(files(&place.at("home")), 0);
    }
}
