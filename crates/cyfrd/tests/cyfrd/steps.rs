// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The order a home is opened in. Each step fails once, by whatever would
//! have it fail, and nothing that comes after it has happened. The home was
//! put back from a snapshot, so that every step has something to do.

use super::ends::{closed, code};
use super::*;

/// What can be seen of an opening from outside, in the order it is to
/// happen.
const SEEN: [&str; 6] = [
    "the teller is asked for its floor",
    "the home is taken, at the next generation",
    "the teller is told of the opening",
    "the restore is done",
    "the home is listened for",
    "it says that it is open",
];

/// What the file of a home says of itself: its generation, and the restore
/// it declares.
fn says(place: &Place) -> (String, String) {
    let sql = "SELECT generation, restore_marker FROM leases, server_meta";
    let mut row = arca::testkit::read_by_hand(&place.at("home"), sql).remove(0);
    let marker = row.pop().unwrap().1;
    (row.pop().unwrap().1, marker)
}

/// How an opening is broken: what is done before it, what more the home is
/// told, and what its teller does.
struct Breaks {
    /// How many of `SEEN` there are.
    seen: usize,
    end: &'static str,
    file: &'static str,
    told: fn(&Place) -> Value,
    teller: Does,
}

fn nothing(_: &Place) -> Value {
    json!({})
}

const SOUND: Breaks = Breaks {
    seen: SEEN.len(),
    end: "drained",
    file: "",
    told: nothing,
    teller: Does::Greet,
};

/// The bar is no part of a description. It is set where this is said.
const BARRED: &str = "barred";
/// Whoever has the port a listener is told of.
const TAKEN: &str = "taken";

fn steps() -> Vec<(&'static str, Breaks)> {
    let sound = || SOUND;
    vec![
        (
            "the description",
            Breaks {
                seen: 0,
                end: "description_refused",
                told: |_| json!({ "colour": "blue" }),
                ..sound()
            },
        ),
        (
            BARRED,
            Breaks {
                seen: 0,
                end: "restore_barred",
                ..sound()
            },
        ),
        (
            "what the description names",
            Breaks {
                seen: 0,
                end: "description_refused",
                told: |place| json!({ "prism": place.at("nowhere") }),
                ..sound()
            },
        ),
        (
            "the teller's floor",
            Breaks {
                seen: 1,
                end: "teller_refused",
                teller: Does::Refuse,
                ..sound()
            },
        ),
        (
            "reading the file",
            Breaks {
                seen: 1,
                end: "unknown_migration",
                file: "INSERT INTO migrations VALUES ('opus_', 99, 'sha256:00', '9.9.9', 1)",
                ..sound()
            },
        ),
        (
            "taking the home",
            Breaks {
                seen: 1,
                end: "held",
                // Another machine's opening has it, and its lease goes on.
                file: "UPDATE leases SET activation = 'act_01a09fee-045b-770b-b745-a62792bb8800', \
                       boot_id = 'another start', expires_wall_ms = 9223372036854775807",
                ..sound()
            },
        ),
        (
            "a migration",
            Breaks {
                seen: 2,
                end: "unfit_release",
                // It is run again, and its tables are there.
                file: "DELETE FROM migrations WHERE domain = 'emissary_'",
                ..sound()
            },
        ),
        (
            "greeting the teller",
            Breaks {
                seen: 3,
                end: "teller_refused",
                teller: Does::RefuseOpenings,
                ..sound()
            },
        ),
        (
            "the restore",
            Breaks {
                seen: 3,
                end: "restore_uncommitted",
                file: "CREATE TRIGGER keeps BEFORE UPDATE OF restore_marker ON server_meta \
                       WHEN NEW.restore_marker IS NULL BEGIN SELECT RAISE(ABORT, 'no'); END",
                ..sound()
            },
        ),
        (
            "settling what was left",
            Breaks {
                seen: 4,
                end: "panicked",
                // An attempt of a run whose name is none.
                file: "INSERT INTO opus_live (run_id, athanor_id, person_id, generation, opening, \
                       claim_until, lease_until, deadline, settling, written, kill_owed, \
                       kept_until) VALUES ('nobody', 'ath', 'per', 1, 'act', 0, 0, 0, 0, 0, 0, 0)",
                ..sound()
            },
        ),
        (
            TAKEN,
            Breaks {
                seen: 4,
                end: "listener_taken",
                ..sound()
            },
        ),
        ("nothing", SOUND),
    ]
}

#[test]
fn each_step_of_an_opening_that_fails_has_nothing_after_it_happen() {
    // One at a time each would wait for the disk alone.
    thread::scope(|scope| {
        for (what, breaks) in steps() {
            scope.spawn(move || fails(what, &breaks));
        }
    });
}

fn fails(what: &str, breaks: &Breaks) {
    let (place, greeted) = closed();
    drop(greeted);
    std::fs::remove_file(place.at("run/teller.sock")).unwrap();
    std::fs::remove_file(place.at("run/http.sock")).unwrap();
    let sound = place.describes(port(), &json!({ "status_fd": 5 }));
    let declares = runs(&[
        "admin",
        "restore-declare",
        "--description",
        sound.to_str().unwrap(),
    ]);
    assert_eq!(declares.0, 0, "{}", declares.1);
    let restore = says(&place).1;
    assert!(restore.starts_with("rst_"), "{restore}");
    if !breaks.file.is_empty() {
        arca::testkit::by_hand(&place.at("home"), breaks.file);
    }

    let teller = Teller::new(&place.at("run/teller.sock"), breaks.teller);
    // One that was only looked at may be held a moment longer, by a process that
    // another thread was starting just then.
    let taken = (what == TAKEN).then(|| TcpListener::bind("127.0.0.1:0").unwrap());
    let at = taken
        .as_ref()
        .map_or_else(port, |it| it.local_addr().unwrap().port());
    let mut more = (breaks.told)(&place);
    more["status_fd"] = 5.into();
    let description = place.describes(at, &more);
    let started = Started::with(&place, |pipe| {
        let mut serves = serves(&description, pipe);
        if what == BARRED {
            serves.env("CYFR_RESTORE_INCOMPLETE", "2026-12-26T02-10-44Z");
        }
        serves
    });
    let ready = started.line().is_some();
    let listened = place.at("run/http.sock").exists();
    // Of a file that is not one more, the reading fails with it.
    let (generation, marker) = says(&place);
    let seen = [
        teller.greeted.load(Ordering::SeqCst) > 0,
        generation == "2",
        !teller.openings.lock().unwrap().is_empty()
            || breaks.teller == Does::RefuseOpenings && teller.greeted.load(Ordering::SeqCst) == 2,
        marker == "NULL",
        listened,
        ready,
    ];
    for (nth, (seen, step)) in seen.into_iter().zip(SEEN).enumerate() {
        assert_eq!(seen, nth < breaks.seen, "with {what} broken: {step}");
    }
    if ready {
        started.tells(Signal::TERM);
    }
    let (ended, said) = started.ended();
    assert_eq!(ended, code(breaks.end), "with {what} broken: {said}");
    // Nothing of it answers any more, of a home that was taken either.
    assert!(!place.at("run/admin.sock").exists(), "{what}");
    drop(taken);
}
