// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use serde_json::{Value as Json, json};

use super::*;
use crate::signin::How;

fn submit(page: &Page, value: &Json) -> Result<Submit, Unfit> {
    Submit::read(
        page,
        &prima::json::read(value.to_string().as_bytes()).unwrap(),
    )
}

/// Every change of `good` is refused by the field it names, and `good` is
/// taken.
fn held(page: &Page, good: &Json, changes: &[(&'static str, &str, Json)]) {
    assert!(submit(page, good).is_ok(), "expected valid submit to pass");
    for (fault, at, value) in changes {
        let mut changed = good.clone();
        *changed.pointer_mut(at).unwrap_or_else(|| panic!("{at}")) = value.clone();
        assert_eq!(submit(page, &changed).err(), Some(Unfit(fault)), "{at}");
    }
    let mut more = good.clone();
    more["more"] = 1.into();
    assert_eq!(submit(page, &more).err(), Some(Unfit("submit")));
    let mut other = good.clone();
    other["page"] = "other".into();
    assert_eq!(submit(page, &other).err(), Some(Unfit("page")));
    other.as_object_mut().unwrap().remove("page");
    assert_eq!(submit(page, &other).err(), Some(Unfit("page")));
    assert_eq!(submit(page, &json!([])).err(), Some(Unfit("submit")));
}

#[test]
fn a_change_of_the_homes() {
    const HOME: &str = "https://alice.example";
    let page = Page::Homes {
        homes: vec![HomeRow {
            home: HOME.to_owned(),
            name: "Alice".to_owned(),
            origin: HOME.to_owned(),
            by_link: false,
            state: Some(State::SignedOut),
            note: None,
            waiting: 2,
            is_new: false,
            shown: true,
        }],
        account: None,
        adds: false,
        adding: None,
        offered: None,
        passkey: false,
        confirms: None,
    };
    let written = serde_json::to_value(&page).unwrap();
    assert_eq!(
        written,
        json!({"page": "homes", "homes": [{"home": HOME, "name": "Alice",
        "origin": HOME, "state": "signed_out", "waiting": 2, "shown": true}]})
    );
    let good = |act: Json| json!({"page": "homes", "act": act});
    for act in [
        json!({"show": {"home": HOME}}),
        json!({"add": {"address": "https://bob.example/invite#x"}}),
        json!({"remove": {"home": HOME}}),
    ] {
        assert!(submit(&page, &good(act.clone())).is_ok(), "{act}");
    }
    held(
        &page,
        &good(json!({"rename": {"home": HOME, "name": "Mine"}})),
        &[
            ("home", "/act/rename/home", "https://bob.example".into()),
            ("name", "/act/rename/name", "a".repeat(81).into()),
            (
                "address",
                "/act",
                json!({"add": {"address": "a".repeat(2_049)}}),
            ),
            ("act", "/act", json!({"show": {"home": HOME, "now": true}})),
            ("act", "/act", json!({"hide": {"home": HOME}})),
            (
                "act",
                "/act",
                json!({"show": {"home": HOME}, "remove": {"home": HOME}}),
            ),
        ],
    );
}

#[test]
fn a_step_of_a_sign_in_is_one_its_page_offers() {
    let start = |passkey, taken: Option<TakenFace>| SignInPage::Start {
        accounts: "account.example".into(),
        passkey,
        taken,
        others: false,
        offered: false,
        left: None,
    };
    let taken = TakenFace::from(Taken {
        how: How::Removed,
        at: 9,
    });
    let failed = |why: &str, passkey| SignInPage::Failed {
        why: why.into(),
        passkey,
        others: false,
    };
    let asks = SignInPage::Passkey {
        accounts: "account.example".into(),
        touch: "first",
    };
    let waiting = SignInPage::Waiting {
        accounts: "account.example".into(),
        instead: true,
    };
    let back = |waits: Option<&str>| SignInPage::SigningIn {
        accounts: "account.example".into(),
        waits: waits.map(str::to_owned),
    };
    let acts = [
        json!({"start": {}}),
        json!({"browse": {}}),
        json!({"remove": {}}),
        json!({"cancel": {}}),
    ];
    for (step, offers) in [
        (start(false, None), &["start"][..]),
        (start(true, None), &["start", "browse"]),
        (start(false, Some(taken.clone())), &["start", "remove"]),
        (start(true, Some(taken)), &["start", "browse", "remove"]),
        (failed("expired", false), &["start"]),
        (failed("expired", true), &["start", "browse"]),
        (failed(KEY_UNOPENED, false), &["start", "remove"]),
        (asks, &["browse", "cancel"]),
        (waiting, &["cancel"]),
        (back(None), &["cancel"]),
        (back(Some("untaken")), &["cancel"]),
    ] {
        let page = Page::SignIn(step.clone());
        for act in &acts {
            let name = act.as_object().unwrap().keys().next().unwrap();
            let taken = submit(&page, &json!({"page": "sign_in", "act": act}));
            assert_eq!(
                taken.is_ok(),
                offers.contains(&name.as_str()),
                "{step:?}: {act}"
            );
        }
    }
    let written = serde_json::to_value(Page::SignIn(start(false, None))).unwrap();
    assert_eq!(
        written,
        json!({"page": "sign_in", "step": "start", "accounts": "account.example"})
    );
}

#[test]
fn a_form_and_what_is_at_work_send_nothing() {
    let form = Page::Form(Box::new(form::Shown {
        form: form::Form::Secret,
        accounts: "account.example".into(),
        of: None,
        done: None,
    }));
    for (page, name) in [(form, "form"), (Page::Works { later: false }, "works")] {
        for sent in [json!({"page": name}), json!({"page": name, "act": {}})] {
            assert_eq!(submit(&page, &sent).err(), Some(Unfit("page")), "{sent}");
        }
    }
}

#[test]
fn a_link_that_is_added_is_in_no_log() {
    let address = Text("https://bob.example/invite#K7Q2MXW9D".to_owned());
    let adds = HomesAct::Add { address };
    assert!(!format!("{adds:?}").contains("K7Q2MXW9D"));
}
