// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `recovery_code.json`.

use prima::Secret;
use prima::identity::Identifier;
use prima::testkit::{text, vectors};

use super::{Json, bytes};
use crate::device::recovery::{PROTOCOL, Recovery, compose};

/// Holds what `read` says to a valid `case`.
fn is_of(read: &Recovery, case: &Json) {
    assert_eq!(read.identifier.to_string(), text(&case["identifier"]));
    let secret = Secret::new(bytes::<32>(&case["secret"]));
    assert!(read.secret.eq_ct(&secret), "{}", case["name"]);
}

#[test]
fn a_code_spells_an_account_and_its_secret() {
    let vectors = vectors("recovery_code");
    vectors.assert_sections(&["protocol", "valid", "spellings", "refused"], &[]);
    assert_eq!(vectors.section("protocol"), PROTOCOL);
    let valid = vectors.cases("valid");
    assert_eq!(valid.len(), 4);
    for case in valid {
        let read = Recovery::read(text(&case["code"])).unwrap();
        is_of(&read, case);
        let said = format!("{read:?}");
        assert!(!said.contains(text(&case["secret"])), "{said}");
        let identifier = Identifier::parse(text(&case["identifier"])).unwrap();
        let composed = compose(&identifier, &bytes(&case["secret"]));
        assert_eq!(composed.expose_secret(), text(&case["code"]));
        // The whole of it was made in the room it was given.
        assert_eq!(composed.expose_secret().capacity(), 130);
    }

    let spellings = vectors.cases("spellings");
    assert_eq!(spellings.len(), 9);
    for case in spellings {
        let read = Recovery::read(text(&case["text"]));
        let read = read.unwrap_or_else(|why| panic!("{}: {why:?}", case["name"]));
        let whole = valid.iter().find(|valid| valid["code"] == case["code"]);
        is_of(&read, whole.unwrap());
    }
}

#[test]
fn what_is_no_code_is_refused() {
    let vectors = vectors("recovery_code");
    let refused = vectors.cases("refused");
    assert_eq!(refused.len(), 9);
    for case in refused {
        let why = Recovery::read(text(&case["text"])).unwrap_err();
        assert_eq!(why.name(), text(&case["error"]), "{}", case["name"]);
    }
    for text in ["", "CYFR", "cyfr-", "é"] {
        assert_eq!(Recovery::read(text).unwrap_err().name(), "not_a_code");
    }
}

#[test]
fn any_one_symbol_changed_is_a_typo() {
    let vectors = vectors("recovery_code");
    let code = text(&vectors.cases("valid")[0]["code"]);
    for (at, was) in code.char_indices().skip(5).filter(|(_, it)| *it != '-') {
        let other = if was == '7' { "8" } else { "7" };
        let changed = format!("{}{other}{}", &code[..at], &code[at + 1..]);
        assert_eq!(Recovery::read(&changed).unwrap_err().name(), "typo", "{at}");
    }
}
