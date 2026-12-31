// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home that is kept in object storage as well, as whoever starts it finds
//! it: whose it is, what is made in it while nobody serves it, and how it ends
//! once it is another node's.

use std::sync::Arc;
use std::sync::atomic::AtomicBool;

use arca::testkit::{Fault, Storage};

use super::admin::{asks, setup_token};
use super::ends::code;
use super::*;

const FRONT: &str = "https://home.example";

/// A home in `place` of `node`, with `more` said of its replica.
fn described(place: &Place, node: &str, more: &Value) -> PathBuf {
    let mut replica = json!({ "socket": place.at("run/replica.sock"), "node": node });
    for (name, value) in more.as_object().unwrap() {
        replica[name] = value.clone();
    }
    place.describes(port(), &json!({ "status_fd": 5, "replica": replica }))
}

fn claim(storage: &Storage) -> Value {
    serde_json::from_slice(&storage.get("claim").unwrap()).unwrap()
}

/// Opens the home and has it close again.
fn once(place: &Place, description: &Path) {
    let started = Started::open(place, description);
    started.tells(Signal::TERM);
    let (ended, said) = started.ended();
    assert_eq!((ended, &*said), (code("drained"), ""));
}

/// What a setup link leaves in a home is of the home's one history, or is not
/// left at all: it is claimed for that, and no node makes one of a home that is
/// another's.
#[test]
fn a_setup_link_is_made_of_a_home_that_is_claimed_and_of_no_other() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let storage = Storage::at(&place.at("run/replica.sock"));
    let ours = described(&place, "a", &json!({}));
    once(&place, &ours);
    let before = claim(&storage);
    assert_eq!(before["open"], false);

    // Told of no claim, of one that nobody relays, of one that is another's,
    // of one that was handed over and of one of a home that was removed.
    let file = || std::fs::read(place.at("home/home.db")).unwrap();
    let had = file();
    let refuses = |description: &Path, end: &str| {
        let came = asks("setup-link", description);
        assert_eq!(
            (came.code, &*came.out),
            (code(end), ""),
            "{end}: {}",
            came.said
        );
        assert!(file() == had, "{end}: it was changed");
    };
    refuses(
        &place.describes(port(), &json!({ "status_fd": 5 })),
        "unclaimed",
    );
    refuses(&described(&place, "b", &json!({})), "claim_lost");
    refuses(
        &described(&place, "b", &json!({ "takeover": "0" })),
        "claim_lost",
    );
    for (name, value) in [("offered_to", json!("b")), ("retired", json!(true))] {
        let mut other = before.clone();
        other[name] = value;
        storage.put("claim", other.to_string().as_bytes());
        refuses(&ours, "claim_lost");
    }
    storage.put("claim", before.to_string().as_bytes());
    let relay = place.at("run/replica.sock");
    std::fs::rename(&relay, place.at("run/gone.sock")).unwrap();
    refuses(&ours, "claim_unknown");
    std::fs::rename(place.at("run/gone.sock"), &relay).unwrap();
    assert_eq!(claim(&storage), before);

    // Its own node makes one, which is there once it is printed: whoever has
    // the home next by the claim has it.
    let token = setup_token(&asks("setup-link", &ours), FRONT);
    let after = claim(&storage);
    assert_eq!(after["open"], false);
    assert!(after["generation"].as_u64() > before["generation"].as_u64());
    assert!(after["at"]["seq"].as_u64() > before["at"]["seq"].as_u64());
    assert!(file() != had);
    assert_ne!(setup_token(&asks("setup-link", &ours), FRONT), token);
    once(&place, &ours);
}

/// A setup link raises the home's generation in its claim, which would hide that
/// its files and its claim were put back. So its teller is asked, and none is
/// made of one that is older than what was served, however often it is asked.
/// Nor of one whose restore is declared: what object storage has of it stays.
#[test]
fn a_setup_link_does_not_hide_that_a_home_was_put_back() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let storage = Storage::at(&place.at("run/replica.sock"));
    let ours = described(&place, "a", &json!({}));
    once(&place, &ours);
    let file = || std::fs::read(place.at("home/home.db")).unwrap();
    let (old, old_claim) = (file(), storage.get("claim").unwrap());
    once(&place, &ours);
    let (last, last_claim) = (file(), storage.get("claim").unwrap());
    let is_file = |bytes: &[u8]| std::fs::write(place.at("home/home.db"), bytes).unwrap();
    is_file(&old);
    storage.put("claim", &old_claim);
    for _ in 0..3 {
        let came = asks("setup-link", &ours);
        assert_eq!((came.code, &*came.out), (code("rolled_back"), ""));
        assert!(came.said.contains("was already served"), "{}", came.said);
        assert!(file() == old && storage.get("claim").unwrap() == old_claim);
    }
    is_file(&last);
    storage.put("claim", &last_claim);
    assert_eq!(asks("restore-declare", &ours).code, 0);
    let declared = file();
    let came = asks("setup-link", &ours);
    assert_eq!((came.code, &*came.out), (78, ""));
    assert!(
        came.said.contains("a restore of this home is declared"),
        "{}",
        came.said
    );
    assert!(file() == declared && storage.get("claim").unwrap() == last_claim);
    // Nor where another node gives it the home, whose files would take the place
    // of what was restored.
    let mut offered: Value = serde_json::from_slice(&last_claim).unwrap();
    offered["offered_to"] = "a".into();
    offered["owner"] = "b".into();
    storage.put("claim", offered.to_string().as_bytes());
    let came = asks("setup-link", &ours);
    assert_eq!((came.code, &*came.out), (78, ""), "{}", came.said);
    assert!(came.said.contains("a restore of this home is declared"));
    assert!(file() == declared && claim(&storage) == offered);
}

/// Whoever supervises a home closes it once it rests. It does not while a copy
/// of it is made that is due, and says then when it is to be open for the next:
/// by the copy's own time, whenever it closes.
#[test]
fn a_home_does_not_rest_before_its_copy_is_there_and_says_when_the_next_is_due() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let storage = Storage::at(&place.at("run/replica.sock"));
    let is_let = Arc::new(AtomicBool::new(false));
    let lets = is_let.clone();
    storage.fails(move |asked| {
        while asked.key.starts_with("base/") && !lets.load(Ordering::SeqCst) {
            thread::sleep(Duration::from_millis(5));
        }
        Fault::None
    });
    let ours = described(&place, "a", &json!({}));
    let started = Started::open(&place, &ours);
    // A home that has nothing to do says so after two seconds.
    let quiet = started.lines.recv_timeout(Duration::from_secs(5));
    assert_eq!(quiet, Err(mpsc::RecvTimeoutError::Timeout));
    is_let.store(true, Ordering::SeqCst);
    let idle = started.any_line().unwrap();
    assert_eq!(idle["t"], "idle");
    let day = 24 * 60 * 60 * 1_000;
    let since = |said: &Value| {
        let next = said["next_wake"].as_u64().unwrap();
        next - claim(&storage)["base"]["made_at"].as_u64().unwrap()
    };
    // The log that the copy took the place of is to go within a day.
    assert!(
        (day - 60_000..=day).contains(&since(&idle)),
        "{idle}, {}",
        claim(&storage)
    );
    started.tells(Signal::TERM);
    let exit = started.line().unwrap();
    assert_eq!(
        (&exit["t"], &exit["next_wake"]),
        (&json!("exit"), &idle["next_wake"])
    );
    assert_eq!(started.ended().0, code("drained"));
    // A day later that is gone, and the next copy is due a week after the last.
    storage.age(day / 1_000);
    let started = Started::open(&place, &ours);
    let idle = started.any_line().unwrap();
    assert_eq!(since(&idle), 7 * day, "{idle}");
    started.tells(Signal::TERM);
    assert_eq!(started.ended().0, code("drained"));
}

/// Another node has the home by now, whatever that did for it: this one hears
/// of it as it writes the claim next, and ends with nothing written since.
#[test]
fn a_home_that_became_another_nodes_ends_and_does_not_open_again() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let storage = Storage::at(&place.at("run/replica.sock"));
    let ours = described(&place, "a", &json!({}));
    let started = Started::open(&place, &ours);
    let mut taken = claim(&storage);
    taken["owner"] = "b".into();
    taken["write"] = "b-own".into();
    storage.put("claim", taken.to_string().as_bytes());
    let (ended, said) = started.ended();
    assert_eq!(ended, code("claim_lost"), "{said}");
    assert!(said.contains("another node's"), "{said}");
    assert_eq!(claim(&storage), taken);
    // Nor does it take the home back by being started again.
    let (ended, said) = Started::new(&place, &ours).ended();
    assert_eq!(ended, code("claim_lost"), "{said}");
    assert_eq!(claim(&storage), taken);
}
