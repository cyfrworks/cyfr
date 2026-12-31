// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use serde_json::{Value as Json, json};

use super::*;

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
            state: State::SignedOut,
            note: None,
            waiting: 2,
            shown: true,
        }],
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
    let alice = AccountFace {
        id: "per_1".into(),
        name: "alice".into(),
    };
    let start = |account| SignInPage::Start { account };
    let failed = |account| SignInPage::Failed {
        why: "expired".into(),
        account,
    };
    let waiting = SignInPage::Waiting {
        name: "Laptop".into(),
        code: "96aa".into(),
    };
    let confirm = SignInPage::ConfirmAccount {
        account: alice.clone(),
    };
    let acts = [
        json!({"start": {}}),
        json!({"another": {}}),
        json!({"cancel": {}}),
        json!({"confirm": {}}),
    ];
    for (step, offers) in [
        (start(None), [true, false, false, false]),
        (start(Some(alice.clone())), [true, true, false, false]),
        (failed(None), [true, false, false, false]),
        (failed(Some(alice)), [true, true, false, false]),
        (waiting, [false, false, true, false]),
        (confirm, [false, false, true, true]),
    ] {
        let page = Page::SignIn(step.clone());
        for (act, offered) in acts.iter().zip(offers) {
            let taken = submit(&page, &json!({"page": "sign_in", "act": act}));
            assert_eq!(taken.is_ok(), offered, "{step:?}: {act}");
        }
    }
    let written = serde_json::to_value(Page::SignIn(start(None))).unwrap();
    assert_eq!(written, json!({"page": "sign_in", "step": "start"}));
}

#[test]
fn a_form_and_what_is_at_work_send_nothing() {
    let form = Page::Form(Box::new(form::Shown {
        form: form::Form::Secret,
        accounts: "account.example".into(),
        entry: None,
        done: None,
    }));
    for (page, name) in [(form, "form"), (Page::Works { lost: false }, "works")] {
        for sent in [json!({"page": name}), json!({"page": name, "act": {}})] {
            assert_eq!(submit(&page, &sent).err(), Some(Unfit("page")), "{sent}");
        }
    }
}
