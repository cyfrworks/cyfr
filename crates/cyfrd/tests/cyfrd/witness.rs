// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home that is told of a witness, as whoever hosts it finds it: whom it
//! asks before it touches its file, what it waits for before it lets anybody
//! in, and how it ends where its witness does not answer or knows better. What
//! is found of each file that was put back is `tests/unit/rollback.rs`'s.

use prima::{Generation, Mark};

use super::ends::code;
use super::host::{Host, Says};
use super::*;

/// A home in `place` that has a witness, which it is told of.
fn described(place: &Place) -> PathBuf {
    let witness = place.at("run/witness.sock");
    place.describes(port(), &json!({ "status_fd": 5, "witness": witness }))
}

fn witness(place: &Place) -> Host {
    Host::new(&place.at("run/witness.sock"), HOME)
}

fn mark(generation: u64, authority_rev: u64) -> Mark {
    Mark {
        generation: Generation::new(generation).unwrap(),
        authority_rev,
    }
}

fn file(place: &Place) -> Vec<u8> {
    std::fs::read(place.at("home/home.db")).unwrap()
}

/// Opens the home and has it close again.
fn once(place: &Place, description: &Path) {
    let started = Started::open(place, description);
    started.tells(Signal::TERM);
    assert_eq!(started.ended().0, code("drained"));
}

/// Each opening is on the witness's disk before anybody is let in, though
/// nothing was taken away. A witness that is ahead of the file by either number
/// has the home refused with nothing written, and one that is behind has not.
#[test]
fn a_home_is_told_to_its_witness_before_it_opens_and_held_to_what_that_has() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let (witness, description) = (witness(&place), described(&place));
    once(&place, &description);
    assert_eq!(witness.told(), [mark(1, 0)]);
    assert_eq!(witness.has(), Some(mark(1, 0)));
    once(&place, &description);
    assert_eq!(witness.told(), [mark(1, 0), mark(2, 0)]);

    let had = file(&place);
    for ahead in [mark(9, 0), mark(2, 1), mark(3, 7)] {
        witness.is_put_back(Some(ahead));
        for _ in 0..2 {
            let started = Started::new(&place, &description);
            assert_eq!(started.line(), None);
            let (ended, said) = started.ended();
            assert_eq!(ended, code("rolled_back"), "{said}");
            assert!(said.contains("put back"), "{said}");
            assert!(file(&place) == had, "it was written");
        }
    }
    assert_eq!(witness.told().len(), 2);
    // One that knows of less is told of this.
    for behind in [Some(mark(1, 0)), None] {
        witness.is_put_back(behind);
        once(&place, &description);
    }
    assert_eq!(witness.has(), Some(mark(4, 0)));
}

/// A declared restore comes past both numbers of the witness, which has them
/// before anybody is let in. The snapshot is an old file from then on, however
/// often it is put back.
#[test]
fn a_declared_restore_comes_past_the_witness_and_the_snapshot_opens_no_more() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let (witness, description) = (witness(&place), described(&place));
    once(&place, &description);
    let snapshot = file(&place);
    witness.is_put_back(Some(mark(6, 40)));
    let (code_of, said) = runs(&["serve", "--description", description.to_str().unwrap()]);
    assert_eq!(code_of, code("rolled_back"), "{said}");

    let declares = ["admin", "restore-declare", "--description"];
    let (declared, said) = runs(&[&declares[..], &[description.to_str().unwrap()]].concat());
    assert_eq!(declared, 0, "{said}");
    once(&place, &description);
    assert_eq!(witness.has(), Some(mark(7, 41)));
    let restored = file(&place);

    std::fs::write(place.at("home/home.db"), &snapshot).unwrap();
    for _ in 0..2 {
        let (ended, said) = Started::new(&place, &description).ended();
        assert_eq!(ended, code("rolled_back"), "{said}");
        assert!(file(&place) == snapshot, "it was written");
    }
    std::fs::write(place.at("home/home.db"), &restored).unwrap();
    once(&place, &description);
    assert_eq!(witness.has(), Some(mark(8, 41)));
}

/// A witness that is not there or says nothing is waited for so long and no
/// longer, and the file is not touched meanwhile. One that has the opening and
/// does not say so lets nobody in. Each takes the whole of that time, so all at
/// once.
#[test]
fn a_witness_that_does_not_answer_is_waited_for_and_nobody_is_let_in_before() {
    let places = ["absent", "silent", "unacknowledged"].map(|_| Place::new());
    let tellers = places
        .each_ref()
        .map(|place| teller(&place.at("run/teller.sock")));
    let (silent, unacknowledged) = (witness(&places[1]), witness(&places[2]));
    silent.says(Says::Nothing);
    unacknowledged.says(Says::Reads);
    let began = Instant::now();
    let started = places
        .each_ref()
        .map(|place| Started::new(place, &described(place)));
    for started in started {
        assert_eq!(started.line(), None, "it says that it is open");
        let (ended, said) = started.ended();
        assert_eq!(ended, code("witness_silent"), "{said}");
        assert!(said.contains("rollback witness does not answer"), "{said}");
    }
    let waited = began.elapsed();
    assert!(waited > Duration::from_secs(9), "{waited:?}");
    assert!(waited < Duration::from_secs(14), "{waited:?}");
    let homes = places
        .each_ref()
        .map(|place| place.at("home/home.db").exists());
    assert_eq!(homes, [false, false, true]);
    assert_eq!(unacknowledged.told().first(), Some(&mark(1, 0)));
    assert!(!places[2].at("run/http.sock").exists());
    // It answers again, and the home goes on from there.
    unacknowledged.says(Says::Keeps);
    once(&places[2], &described(&places[2]));
    assert_eq!(unacknowledged.has(), Some(mark(2, 0)));
    drop(tellers);
}

#[test]
fn a_witness_that_is_another_homes_is_for_somebody_to_look_at() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let (witness, description) = (witness(&place), described(&place));
    witness.says(Says::Refuses);
    let (ended, said) = Started::new(&place, &description).ended();
    assert_eq!(ended, code("witness_refused"), "{said}");
    assert!(!place.at("home/home.db").exists());
}
