// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `oauth_return.json`: the return of a provider's grant to a native host.

use prima::identity::grammar::Home;
use prima::testkit::{integer, own_vectors, text};
use prima::{EntryId, Secret};
use prism_host::links::{Return, SCHEME};
use prism_host::oauth::{Authorizing, CALLBACK_PATH, Grants, MAX_URL_CHARS, Returned, Unopenable};
use serde_json::{Value as Json, json};

use crate::{kind_of, steps};

fn home(json: &Json) -> Home {
    Home::parse(text(json)).unwrap()
}

fn entry(json: &Json) -> EntryId {
    EntryId::parse(text(json)).unwrap()
}

/// A provider's address, answered for a grant that is far from its end.
fn answered(url: &Json) -> Authorizing {
    Authorizing {
        entry: EntryId::mint(1, [1; 10]),
        url: text(url).to_owned(),
        expires_at: u64::MAX,
    }
}

const fn refusal(why: Unopenable) -> &'static str {
    match why {
        Unopenable::Address => "address",
        Unopenable::State => "state",
        Unopenable::Expired => "expired",
    }
}

#[test]
fn a_link_carries_a_state_and_a_code_or_is_none() {
    let vectors = own_vectors("oauth_return");
    let read = [
        "scheme",
        "path",
        "callback_path",
        "limits",
        "opens",
        "unopened",
        "returns",
        "refused",
        "exchanges",
    ];
    // How a state begins and what the page does are the home's.
    vectors.assert_sections(&read, &["states", "pages"]);
    assert_eq!(vectors.section("scheme"), SCHEME);
    assert_eq!(vectors.section("callback_path"), CALLBACK_PATH);
    let begins = format!("{SCHEME}:{}?", text(vectors.section("path")));
    let limits = vectors.section("limits");
    let most = |name: &str| usize::try_from(integer(&limits[name])).unwrap();

    assert_eq!(most("url_chars"), MAX_URL_CHARS);
    let longest = |section: &str| {
        let urls = vectors.cases(section).iter();
        urls.map(|case| text(&case["url"]).len()).max()
    };
    assert_eq!(longest("opens"), Some(MAX_URL_CHARS));
    assert_eq!(longest("unopened"), Some(MAX_URL_CHARS + 1));

    let mut taken = Vec::new();
    for case in vectors.cases("returns") {
        let link = text(&case["link"]);
        assert!(link.starts_with(&begins), "{link}");
        let Some(Return::Grant { state, code }) = Return::parse(link) else {
            panic!("{}", case["why"]);
        };
        assert_eq!(state.as_str(), case["state"], "{}", case["why"]);
        assert_eq!(state.as_str().len(), most("state_chars"));
        assert_eq!(code.expose_secret().as_str(), case["code"]);
        taken.push((state, code));
    }
    for case in vectors.cases("refused") {
        let read = Return::parse(text(&case["link"]));
        assert!(read.is_none(), "{}: {read:?}", case["why"]);
    }

    // The longest code there is, and the longest link, whose every character
    // is escaped.
    let state = taken[0].0.as_str();
    let link = |code: &str| format!("{begins}state={state}&code={code}");
    assert!(Return::parse(&link(&"a".repeat(most("code_chars")))).is_some());
    assert!(Return::parse(&link(&"a".repeat(most("code_chars") + 1))).is_none());
    let beside = link("").len();
    let escaped = |bytes: usize| {
        let (whole, rest) = ((bytes - beside) / 3, (bytes - beside) % 3);
        link(&("%61".repeat(whole) + &"a".repeat(rest)))
    };
    let longest = escaped(most("link_chars"));
    assert_eq!(longest.len(), most("link_chars"));
    assert!(Return::parse(&longest).is_some());
    assert!(Return::parse(&escaped(most("link_chars") + 1)).is_none());
}

#[test]
fn a_browser_opens_for_a_grant_that_can_return() {
    let vectors = own_vectors("oauth_return");
    let asked = Home::parse("https://alice.example").unwrap();
    for case in vectors.cases("opens") {
        let mut grants = Grants::default();
        let page = grants.begin(&asked, 1, &answered(&case["url"]), 0);
        assert_eq!(page.unwrap().as_str(), case["url"], "{}", case["why"]);
        // The state it took is the one a link brings back.
        let link = format!("{SCHEME}:/oauth?state={}&code=c", text(&case["state"]));
        let back = grants.returned(Return::parse(&link).unwrap(), 1);
        let Some(Returned::Redeem(redeem)) = back else {
            panic!("{}", case["why"]);
        };
        assert_eq!(redeem.state.as_str(), case["state"], "{}", case["why"]);
    }
    for case in vectors.cases("unopened") {
        let refused = Grants::default().begin(&asked, 1, &answered(&case["url"]), 0);
        let refused = refused
            .map(|page| page.as_str().to_owned())
            .map_err(refusal);
        assert_eq!(refused, Err(text(&case["refusal"])), "{}", case["why"]);
    }
}

/// What a link came to, as a step says it.
fn came(returned: Option<Returned>) -> Json {
    match returned {
        None => json!({"none_of_this": true}),
        Some(Returned::Again) => json!({"again": true}),
        Some(Returned::NotFinished) => json!({"not_finished": true}),
        Some(Returned::Redeem(it)) => {
            let code: &Secret<String> = &it.code;
            json!({"redeems": {"home": it.home.as_str(), "epoch": it.epoch,
                "entry": it.entry.to_string(), "state": it.state.as_str(),
                "code": code.expose_secret().as_str()}})
        }
    }
}

#[test]
fn a_code_goes_to_whoever_asked_and_to_nobody_else() {
    for exchange in own_vectors("oauth_return").cases("exchanges") {
        let mut grants = Grants::default();
        for (why, step) in steps(exchange) {
            match kind_of(step, &["begins", "link", "cancels", "over"]) {
                ("begins", it) => {
                    let answer = Authorizing {
                        entry: entry(&it["entry"]),
                        url: text(&it["url"]).to_owned(),
                        expires_at: integer(&it["expires_at"]),
                    };
                    let (epoch, at) = (integer(&it["epoch"]), integer(&step["at"]));
                    let begun = grants.begin(&home(&it["home"]), epoch, &answer, at);
                    let refused = begun.err().map(refusal);
                    let unopened = step.get("unopened").map(text);
                    assert_eq!(refused, unopened, "{why}");
                }
                ("link", link) => {
                    let back = Return::parse(text(link)).expect(&why);
                    let came = came(grants.returned(back, integer(&step["at"])));
                    let (name, held) = came.as_object().unwrap().iter().next().unwrap();
                    assert_eq!(step.get(name), Some(held), "{why}");
                }
                ("cancels", it) => grants.cancel(&home(&it["home"]), entry(&it["entry"])),
                (_, it) => grants.over(&home(it)),
            }
        }
    }
}
