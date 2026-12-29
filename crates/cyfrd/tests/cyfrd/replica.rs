// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home that is kept in object storage as well, as whoever starts it finds
//! it: whose it is, what is made in it while nobody serves it, and how it ends
//! once it is another node's.

use arca::testkit::Storage;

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
    taken["write"] = "b's own".into();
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
