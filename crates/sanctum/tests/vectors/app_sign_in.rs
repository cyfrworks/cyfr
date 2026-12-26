// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `app_sign_in.json`.

use prima::digest::Digest;
use prima::identity::grammar::Address;
use prima::identity::{Identifier, Key, State};
use prima::testkit::{Vectors, text, vectors};

use super::{Json, bytes, said};
use crate::device::app_sign_in::{Ending, Opening, Unsigned};

fn kid(json: &Json) -> Digest {
    Digest::parse(text(json)).unwrap()
}

fn kids(json: &Json) -> Vec<Digest> {
    json.as_array().unwrap().iter().map(kid).collect()
}

fn openings(vectors: &Vectors) -> Vec<Opening> {
    let cases = vectors.cases("opens").iter();
    cases
        .map(|case| Opening {
            attempt: bytes(&case["attempt"]),
            key: bytes(&case["key"]),
            known: kids(&case["known"]),
        })
        .collect()
}

/// An account of `identifier` whose log lists the keys of these names.
fn account(identifier: &str, listed: &[Digest]) -> State {
    let identity = vectors("identity");
    let keys = identity.section("keys").as_object().unwrap();
    let devices: Vec<Key> = keys
        .values()
        .filter_map(|key| {
            let public = prima::b64::decode_url(text(&key["public"]))?;
            let public = public.try_into().ok()?;
            Some(Key::Device { public })
        })
        .collect();
    let find = |kid: &Digest| {
        devices
            .iter()
            .find(|key| key.kid() == *kid)
            .unwrap()
            .clone()
    };
    State {
        identifier: Identifier::parse(identifier).unwrap(),
        directory: Address::parse("https://cyfr.run").unwrap(),
        head: Digest::of(b"head"),
        seq: 1,
        keys: listed.iter().map(find).collect(),
        recovery: vec![[1; 32]],
    }
}

const ALICE: &str = "per_4ee91ba73aee72e286aefcf58355ac22f64778aadfb55108293a65a9593fabb5";

#[test]
fn an_opening_is_written_and_read() {
    let vectors = vectors("app_sign_in");
    vectors.assert_sections(
        &[
            "opens",
            "refused_opens",
            "answers",
            "dones",
            "nones",
            // What the file says of itself.
            "description",
        ],
        // By which the account service's page knows the app's own window
        // from a browser's. No home serves that page.
        &["user_agents"],
    );
    let openings = openings(&vectors);
    assert_eq!(openings.len(), 4);
    for (opening, case) in openings.iter().zip(vectors.cases("opens")) {
        let fragment = text(&case["fragment"]);
        assert_eq!(opening.fragment(), fragment, "{}", case["name"]);
        assert_eq!(Opening::read(fragment).as_ref(), Ok(opening));
        assert_eq!(opening.kid(), kid(&case["kid"]), "{}", case["name"]);
        assert_eq!(opening.code(), text(&case["code"]), "{}", case["name"]);
    }
}

#[test]
fn an_opening_that_does_not_read_is_refused() {
    let vectors = vectors("app_sign_in");
    let cases = vectors.cases("refused_opens");
    // The vector says that each is refused; what is wrong with it is said
    // by its name.
    let why = [
        ("no attempt", "missing_field", "attempt"),
        ("an attempt of 31 bytes", "invalid_field", "attempt"),
        ("no known", "missing_field", "known"),
        ("a known that is no kid", "invalid_field", "known"),
        ("another key's code", "invalid_field", "code"),
        ("a key that is no device's", "invalid_field", "kind"),
    ];
    assert_eq!(cases.len(), why.len());
    for (case, (name, error, field)) in cases.iter().zip(why) {
        assert_eq!(case["name"], name);
        let why = Opening::read(text(&case["fragment"])).unwrap_err();
        assert_eq!(said(&why), (error.to_owned(), Some(field.to_owned())));
    }
    let whole = text(&vectors.cases("opens")[0]["fragment"]);
    for (fragment, error) in [
        (format!("{whole}&next=x"), "unknown_field"),
        (format!("{whole}&app=1"), "invalid_field"),
        (whole.replace("app=1", "app=2"), "invalid_field"),
        (whole.replace("app=1", "app"), "invalid_field"),
        (whole.replace("ed25519", "es256"), "invalid_field"),
        (format!("{whole}{}", "x".repeat(32_768)), "too_large"),
    ] {
        assert_eq!(Opening::read(&fragment).unwrap_err().name(), error);
    }
}

#[test]
fn the_key_that_answers_is_one_the_account_lists() {
    let vectors = vectors("app_sign_in");
    let offers = openings(&vectors);
    let cases = vectors.cases("answers");
    assert_eq!(cases.len(), 5);
    for case in cases {
        let name = &case["name"];
        let offered = kid(&case["offered"]);
        let of = offers.iter().find(|it| it.kid() == offered).unwrap();
        let opening = Opening {
            known: kids(&case["known"]),
            ..of.clone()
        };
        let mut listed = kids(&case["listed"]);
        let answers = opening.listed(&account(ALICE, &listed));
        let added = case["added"].as_bool().unwrap();
        assert_eq!(answers.is_none(), added, "{name}");
        assert_eq!(answers.unwrap_or(offered), kid(&case["kid"]), "{name}");

        // What answers signs in once the log lists it, and not before.
        let ending = Ending::Done {
            identifier: Identifier::parse(ALICE).unwrap(),
            kid: kid(&case["kid"]),
            attempt: opening.attempt,
        };
        let before = opening.signed_in(&ending, &account(ALICE, &listed)).is_ok();
        assert_eq!(before, !added, "{name}");
        if added {
            listed.push(offered);
        }
        let account = account(ALICE, &listed);
        let signed = opening.signed_in(&ending, &account).unwrap();
        assert_eq!(signed.kid(), kid(&case["kid"]), "{name}");
    }
}

#[test]
fn an_ending_signs_in_for_its_own_opening_alone() {
    let vectors = vectors("app_sign_in");
    let openings = openings(&vectors);
    let (dones, nones) = (vectors.cases("dones"), vectors.cases("nones"));
    assert_eq!((dones.len(), nones.len()), (3, 2));
    for case in dones {
        let fragment = text(&case["fragment"]);
        let ending = Ending::read(fragment).unwrap();
        let expected = Ending::Done {
            identifier: Identifier::parse(text(&case["identifier"])).unwrap(),
            kid: kid(&case["kid"]),
            attempt: bytes(&case["attempt"]),
        };
        assert_eq!(ending, expected, "{}", case["name"]);
        assert_eq!(ending.fragment(), fragment);

        let account = account(text(&case["identifier"]), &[kid(&case["kid"])]);
        let mut taken = 0;
        for opening in &openings {
            let came = opening.signed_in(&ending, &account).map(Key::kid);
            let held =
                opening.kid() == kid(&case["kid"]) || opening.known.contains(&kid(&case["kid"]));
            let expected = if opening.attempt != bytes(&case["attempt"]) {
                Err(Unsigned::AnotherAttempt)
            } else if held {
                taken += 1;
                Ok(kid(&case["kid"]))
            } else {
                Err(Unsigned::UnknownKey)
            };
            assert_eq!(came, expected, "{}", case["name"]);
        }
        assert!(taken > 0, "{}", case["name"]);
    }
    for case in nones {
        let fragment = text(&case["fragment"]);
        let ending = Ending::read(fragment).unwrap();
        let attempt = bytes(&case["attempt"]);
        assert_eq!(ending, Ending::None { attempt }, "{}", case["name"]);
        assert_eq!(ending.fragment(), fragment);
        for opening in &openings {
            let expected = if opening.attempt == attempt {
                Unsigned::NoPasskey
            } else {
                Unsigned::AnotherAttempt
            };
            let account = account(ALICE, &[opening.kid()]);
            let came = opening.signed_in(&ending, &account);
            assert_eq!(came, Err(expected), "{}", case["name"]);
        }
    }
}

#[test]
fn a_done_of_another_account_or_an_unlisted_key_signs_nobody_in() {
    let vectors = vectors("app_sign_in");
    let opening = &openings(&vectors)[0];
    let done = Ending::read(text(&vectors.cases("dones")[0]["fragment"])).unwrap();
    let other = text(&vectors.cases("dones")[1]["identifier"]);
    let signed = |state: &State| opening.signed_in(&done, state).map(drop);
    assert_eq!(
        signed(&account(other, &[opening.kid()])),
        Err(Unsigned::AnotherAccount)
    );
    assert_eq!(signed(&account(ALICE, &[])), Err(Unsigned::NotListed));

    let whole = done.fragment();
    for (fragment, error) in [
        (whole.replace("done=per_", "done=usr_"), "invalid_field"),
        (whole.replace("&kid=", "&key="), "unknown_field"),
        (format!("{whole}&none"), "unknown_field"),
        (whole[..whole.len() - 1].to_owned(), "invalid_field"),
        ("none".to_owned(), "missing_field"),
        ("none&none&attempt=".to_owned(), "invalid_field"),
        (String::new(), "unknown_field"),
    ] {
        let why = Ending::read(&fragment).unwrap_err();
        assert_eq!(why.name(), error, "{fragment}");
    }
}
