// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use serde_json::{Value as Json, json};

use super::*;

const ENTRY: &str = "ent_01a09fee-045b-770b-b745-a62792bb8798";
const PERSON: &str = "usr_01a09fee-0000-7000-8000-000000000001";
const THREAD: &str = "sth_01a09fee-045b-770b-b745-a62792bb8798";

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

fn secret_page() -> Page {
    Page::Secret {
        kinds: vec![
            CredentialKind::ApiKey,
            CredentialKind::Bundle,
            CredentialKind::Chat,
            CredentialKind::OauthClient,
        ],
    }
}

fn secret_submit() -> Json {
    json!({"page": "secret", "name": "A key", "kind": "api_key", "hosts": ["api.example.com"],
        "paths": ["/v1"], "methods": ["GET", "POST"], "disclosable": false, "provider": "OpenAI",
        "placement": "authorization: Bearer {}",
        "fields": [{"key": "value", "value": "sk-1"}]})
}

fn texts(count: usize, text: &str) -> Json {
    vec![Json::from(text); count].into()
}

#[test]
fn a_secret() {
    let field = |key: &str, value: &str| json!({"key": key, "value": value});
    let fields = |count: usize| -> Json {
        (0..count)
            .map(|at| field(&format!("k{at}"), "v"))
            .collect::<Vec<_>>()
            .into()
    };
    held(
        &secret_page(),
        &secret_submit(),
        &[
            ("name", "/name", "".into()),
            ("name", "/name", "a".repeat(81).into()),
            ("kind", "/kind", "oauth".into()),
            ("kind", "/kind", "registry".into()),
            ("hosts", "/hosts", json!([])),
            ("hosts", "/hosts", texts(17, "a.example")),
            ("hosts", "/hosts", json!(["a".repeat(256)])),
            ("hosts", "/hosts", json!(["https://a.example"])),
            ("hosts", "/hosts", "a.example".into()),
            ("paths", "/paths", texts(17, "/a")),
            (
                "paths",
                "/paths",
                json!([format!("/{}", "a".repeat(2_048))]),
            ),
            ("paths", "/paths", json!(["/a/../b"])),
            ("methods", "/methods", json!([])),
            ("methods", "/methods", json!(["get"])),
            ("methods", "/methods", texts(17, "GET")),
            ("placement", "/placement", "".into()),
            ("placement", "/placement", "Authorization: Bearer {}".into()),
            ("placement", "/placement", "authorization: Bearer".into()),
            ("placement", "/placement", json!({"in": "header"})),
            ("disclosable", "/disclosable", "no".into()),
            ("provider", "/provider", "p".repeat(81).into()),
            ("fields", "/fields", json!([])),
            ("fields", "/fields", fields(17)),
            ("fields", "/fields", json!([field("key", "x")])),
            (
                "fields",
                "/fields",
                json!([field("value", "x"), field("more", "y")]),
            ),
            (
                "fields",
                "/fields",
                json!([field("value", "x"), field("value", "y")]),
            ),
            ("fields", "/fields", json!([field("value", "")])),
            (
                "fields",
                "/fields",
                json!([field("value", &"a".repeat(16_385))]),
            ),
            ("fields", "/fields", json!([field(&"k".repeat(65), "x")])),
            (
                "fields",
                "/fields",
                json!([{"key": "value", "value": "x", "kind": "y"}]),
            ),
            ("fields", "/fields", json!({"value": "x"})),
        ],
    );
    let Ok(Submit::Secret(form)) = submit(&secret_page(), &secret_submit()) else {
        panic!("a credential");
    };
    assert_eq!(
        (form.destination.scheme, form.destination.port),
        (Scheme::Https, 443)
    );
    let placement = form.placement.as_ref().map(Placement::as_str);
    assert_eq!(placement, Some("authorization: Bearer {}"));
    assert!(matches!(&form.typed, Typed::ApiKey(it) if it.expose_secret() == "sk-1"));
}

#[test]
fn a_secret_is_of_its_kind() {
    let mut bundle = secret_submit();
    bundle["kind"] = "bundle".into();
    bundle["fields"] = json!([{"key": "a", "value": "1"}, {"key": "b", "value": "2"}]);
    // It is for code to see: it goes in no request, and is sent nowhere.
    let placed = submit(&secret_page(), &bundle);
    assert_eq!(placed.err(), Some(Unfit("placement")));
    bundle.as_object_mut().unwrap().remove("placement");
    let sent = submit(&secret_page(), &bundle);
    assert_eq!(sent.err(), Some(Unfit("hosts")));
    for to in ["hosts", "paths", "methods"] {
        bundle[to] = json!([]);
    }
    let hidden = submit(&secret_page(), &bundle);
    assert_eq!(hidden.err(), Some(Unfit("disclosable")));
    bundle["disclosable"] = true.into();
    assert!(
        matches!(submit(&secret_page(), &bundle), Ok(Submit::Secret(it))
        if matches!(&it.typed, Typed::Bundle(fields) if fields.len() == 2))
    );

    let mut client = secret_submit();
    client["kind"] = "oauth_client".into();
    client["fields"] = json!([{"key": "client_secret", "value": "s"}]);
    // One without what a client is, is none, and nothing else has one.
    assert_eq!(submit(&secret_page(), &client).err(), Some(Unfit("client")));
    client["client"] = json!({"id": "c", "sign_in_url": "https://p.example/a",
        "exchange_url": "https://p.example/t"});
    // The teller sends its secret itself, in no place that is said here.
    let placed = submit(&secret_page(), &client);
    assert_eq!(placed.err(), Some(Unfit("placement")));
    client.as_object_mut().unwrap().remove("placement");
    assert!(submit(&secret_page(), &client).is_ok());
    let mut key = secret_submit();
    key["client"] = client["client"].clone();
    assert_eq!(submit(&secret_page(), &key).err(), Some(Unfit("client")));
    key.as_object_mut().unwrap().remove("client");
    key.as_object_mut().unwrap().remove("placement");
    assert_eq!(submit(&secret_page(), &key).err(), Some(Unfit("placement")));
    client["client"]["more"] = 1.into();
    assert_eq!(submit(&secret_page(), &client).err(), Some(Unfit("client")));
}

#[test]
fn a_pairing() {
    let page = Page::Pair {
        platforms: vec!["slack".to_owned()],
        credentials: vec![PairCredential {
            entry: EntryId::parse(ENTRY).unwrap(),
            name: "Bot".to_owned(),
            platform: "slack".to_owned(),
        }],
    };
    let good = json!({"page": "pair", "platform": "slack", "entry": ENTRY,
        "opened_with": ENTRY, "signed_with": ENTRY});
    let other = ENTRY.replace("8798", "8799");
    held(
        &page,
        &good,
        &[
            ("platform", "/platform", "irc".into()),
            ("entry", "/entry", other.clone().into()),
            ("entry", "/entry", PERSON.into()),
            ("opened_with", "/opened_with", other.into()),
            ("signed_with", "/signed_with", Json::Null),
        ],
    );
}

#[test]
fn a_share() {
    let page = Page::Share {
        subject: ShareSubject {
            kind: "entry".to_owned(),
            reference: "r:local.http:1.0.0".to_owned(),
            name: "http".to_owned(),
        },
        people: vec![SharePerson {
            person: PersonId::parse(PERSON).unwrap(),
            name: "Bob".to_owned(),
        }],
        threads: vec![ShareThread {
            thread: SharedThreadId::parse(THREAD).unwrap(),
            title: "Trip".to_owned(),
        }],
    };
    let good = |audience: Json| json!({"page": "share", "audience": audience});
    for audience in [
        json!({"person": PERSON}),
        json!({"thread": THREAD}),
        json!({"everyone": {}}),
    ] {
        assert!(submit(&page, &good(audience.clone())).is_ok(), "{audience}");
    }
    let bad = |audience: Json| ("audience", "/audience", audience);
    held(
        &page,
        &good(json!({"person": PERSON})),
        &[
            bad(json!({"person": PERSON.replace("0001", "0002")})),
            bad(json!({"thread": THREAD.replace("8798", "8799")})),
            bad(json!({"person": PERSON, "everyone": {}})),
            bad(json!({"everyone": true})),
            bad(json!({})),
            bad("everyone".into()),
        ],
    );
}

#[test]
fn a_change_of_security() {
    let item = |id: &str| {
        vec![SecurityItem {
            id: id.to_owned(),
            name: id.to_owned(),
            facts: Vec::new(),
        }]
    };
    let page = |may_invite| Page::Security {
        devices: item("device"),
        answers: item("answer"),
        suspended: item("item"),
        may_invite,
    };
    let good = |act: Json| json!({"page": "security", "act": act});
    for act in [
        json!({"settle_device": {"id": "device", "verdict": "approve"}}),
        json!({"settle_device": {"id": "device", "verdict": "deny"}}),
        json!({"readmit": {"id": "device"}}),
        json!({"forget": {"id": "answer"}}),
        json!({"broaden": {"id": "answer"}}),
        json!({"reenable": {"id": "item"}}),
        json!({"invite": {}}),
        json!({"sign_out": {}}),
    ] {
        assert!(submit(&page(true), &good(act.clone())).is_ok(), "{act}");
    }
    let bad = |act: Json| ("act", "/act", act);
    held(
        &page(true),
        &good(json!({"sign_out": {}})),
        &[
            bad(json!({"settle_device": {"id": "device"}})),
            bad(json!({"settle_device": {"id": "device", "verdict": "yes"}})),
            // A card's answer is none of a device's.
            bad(json!({"settle_device": {"id": "device", "verdict": "allow_once"}})),
            // Each names something of its own list.
            bad(json!({"readmit": {"id": "answer"}})),
            bad(json!({"forget": {"id": "device"}})),
            bad(json!({"reenable": {"id": "item", "all": true}})),
            bad(json!({"sign_out": {"all": true}})),
            bad(json!({"erase": {}})),
        ],
    );
    assert_eq!(
        submit(&page(false), &good(json!({"invite": {}}))).err(),
        Some(Unfit("act"))
    );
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
fn what_opens_the_key() {
    let good = |secret: &str| json!({"page": "unlock", "secret": secret});
    let bad = |secret: &str| ("secret", "/secret", Json::from(secret));
    let pin = Page::Unlock {
        with: UnlockWith::Pin,
    };
    held(
        &pin,
        &good("012345"),
        &[
            bad("01234"),
            bad("0123456"),
            bad("01234a"),
            bad("０１２３４５"),
            bad(""),
            ("secret", "/secret", 123_456.into()),
        ],
    );
    let passphrase = Page::Unlock {
        with: UnlockWith::Passphrase,
    };
    held(
        &passphrase,
        &good("one two three four five six"),
        &[
            bad("one two three four five"),
            bad("one two three four five six seven"),
            bad("012345"),
            bad(&"a ".repeat(300)),
        ],
    );
}

#[test]
fn a_step_of_a_sign_in_is_one_its_page_offers() {
    let start = SignInPage::Start;
    let failed = SignInPage::Failed {
        why: "expired".into(),
    };
    let waiting = SignInPage::Waiting {
        name: "Laptop".into(),
        code: "96aa".into(),
    };
    let confirm = SignInPage::ConfirmAccount {
        account: AccountFace {
            id: "per_1".into(),
            name: "alice".into(),
        },
    };
    let acts = [
        json!({"start": {}}),
        json!({"recover": {"code": "CYFR-S6X8"}}),
        json!({"cancel": {}}),
        json!({"confirm": {}}),
    ];
    for (step, offers) in [
        (start, [true, true, false, false]),
        (failed, [true, true, false, false]),
        (waiting, [false, false, true, false]),
        (confirm, [false, false, true, true]),
    ] {
        let page = Page::SignIn(step.clone());
        for (act, offered) in acts.iter().zip(offers) {
            let taken = submit(&page, &json!({"page": "sign_in", "act": act}));
            assert_eq!(taken.is_ok(), offered, "{step:?}: {act}");
        }
    }
    let written = serde_json::to_value(Page::SignIn(SignInPage::Start)).unwrap();
    assert_eq!(written, json!({"page": "sign_in", "step": "start"}));
}

#[test]
fn a_page_holds_two_hundred_of_a_kind() {
    let page = |count: usize| Page::Secret {
        kinds: vec![CredentialKind::ApiKey; count],
    };
    assert!(page(MAX_LISTED).is_bounded());
    assert!(!page(MAX_LISTED + 1).is_bounded());
}
