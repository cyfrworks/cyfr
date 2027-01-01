// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person meets whose home has this device wait: they let it in with
//! their passkey, here. And what they meet who press a link elsewhere.

use prima::identity::Identifier;
use prima::identity::sign_in::{
    LIFETIME_MS, PasskeyAnswer, Purpose, Request, fragment, parse_fragment,
};

use super::adding::{CAROL, LINK};
use super::*;
use crate::system::page::MAX_ADDRESS_CHARS;
use crate::testkit::{Lets, TOO_LATE};

/// What a passkey of alice's signed for `request`. That one did is the home's to
/// see.
fn signed(request: &Request) -> PasskeyAnswer {
    signed_as(FakeLog::new(1).account(), request)
}

fn signed_as(account: Identifier, request: &Request) -> PasskeyAnswer {
    let encoded = prima::b64::encode_url;
    let vectors = prima::testkit::vectors("sign_in");
    let mut answer = vectors.section("answers")["passkey_let_in"]["answer"].clone();
    let over = encoded(request.digest().as_bytes());
    let client = json!({"type": "webauthn.get", "challenge": over});
    answer["client_data"] = encoded(client.to_string().as_bytes()).into();
    answer["challenge"] = encoded(&request.challenge).into();
    answer["identifier"] = account.to_string().into();
    let answer = prima::json::read(answer.to_string().as_bytes()).unwrap();
    PasskeyAnswer::read(&answer).unwrap()
}

/// The link by which the account's page hands it back.
fn link_of(answer: &PasskeyAnswer) -> String {
    format!(
        "run.cyfr.app:/account/let-in?answer={}",
        fragment(&answer.to_json())
    )
}

impl App {
    fn presses_confirm(&mut self) {
        self.submits(&json!({"page": "homes", "act": {"confirm": {"home": CAROL}}}));
    }

    /// What the account's page was opened with last.
    fn page_opened(&mut self) -> Request {
        let address = self.pages.pop().expect("a page is opened");
        let (page, carried) = address.split_once('#').unwrap();
        assert_eq!(
            page,
            format!("{}/account/sign", directory().home().as_str())
        );
        Request::read(&parse_fragment(carried).unwrap()).unwrap()
    }

    pub(super) fn comes_back(&mut self, link: &str) {
        let now = self.now();
        let acts = self.homes.returned(link, now);
        self.done(acts);
    }

    fn is_said_by_carol(&mut self, said: &str) {
        let (carol, now) = (origin("carol"), self.now());
        let socket = self.homes.homes[self.homes.at(&carol).unwrap()].socket(Line::Device);
        let acts = self.homes.text(&carol, socket, said, now);
        self.done(acts);
    }

    /// What came of their passkey, as the page that waits has it.
    fn passkey(&self) -> Json {
        self.shown["page"]["adding"]["note"]["waits"]["passkey"].clone()
    }

    fn says_unasked(&self) -> bool {
        self.shown["page"]["notice"] == "unasked"
    }

    /// A list that waits with carol's home.
    fn waits_for_carol() -> Self {
        let mut app = Self::asks_to_add(Lets::Wait);
        app.adds(CAROL);
        assert_eq!(app.came_of(), "waits");
        app.did();
        app
    }
}

#[test]
fn a_device_that_waits_is_let_in_by_a_passkey_there() {
    let mut app = App::waits_for_carol();
    assert!(
        app.pages.is_empty(),
        "nothing is opened before its person asks"
    );
    app.presses_confirm();
    let request = app.page_opened();
    let kid = app.holder.key().kid();
    assert_eq!(request.audience, origin("carol"));
    assert!(matches!(request.purpose, Purpose::LetIn { kid: of, .. } if of == kid));
    assert_eq!(app.passkey(), json!({"opened": {}}));
    app.called.clear();
    app.comes_back(&link_of(&signed(&request)));
    let called = std::mem::take(&mut app.called);
    assert_eq!(called, [None, Some(Calls::Ready)], "they are there yet");
    assert!(app.keeps().contains(&("carol.example".to_owned(), true)));
    assert!(!app.homes.surface.is_open());
    // The link that is pressed once more changes nothing, and alarms nobody.
    app.comes_back(&link_of(&signed(&request)));
    assert!(!app.homes.surface.is_open());
}

/// The home loses the device while its person is at the browser: what they
/// signed is brought as soon as it has it wait again. Nothing is asked anew for
/// that by the app itself.
#[test]
fn what_was_signed_is_brought_over_the_next_channel() {
    let mut app = App::waits_for_carol();
    app.presses_confirm();
    let request = app.page_opened();
    app.hangs_up("carol", Close::TryAgain);
    app.pass(10_000);
    assert_eq!(app.passkey(), json!({"opened": {}}));
    assert!(app.pages.is_empty(), "no page is opened by itself");
    app.hangs_up("carol", Close::TryAgain);
    // It is brought, and the channel is cut before anything comes of it.
    app.carol().is_mute = true;
    app.comes_back(&link_of(&signed(&request)));
    app.hangs_up("carol", Close::TryAgain);
    assert!(app.keeps().contains(&("carol.example".to_owned(), false)));
    app.carol().is_mute = false;
    app.pass(10_000);
    assert!(app.keeps().contains(&("carol.example".to_owned(), true)));
}

/// What a home does not take is said in its words, and the next press is its
/// person's.
#[test]
fn a_home_that_does_not_take_it_is_asked_again_by_its_person() {
    let mut app = App::waits_for_carol();
    app.presses_confirm();
    let first = app.page_opened();
    // It is asked again, which ends what was asked before.
    app.presses_confirm();
    let second = app.page_opened();
    let awaits = |app: &App, link: &str| app.homes.awaits(link, app.now());
    assert!(!awaits(&app, &link_of(&signed(&first))));
    app.comes_back(&link_of(&signed(&first)));
    assert!(app.says_unasked(), "{}", app.shown);
    app.closes();
    app.carol().confirms = None;
    assert!(awaits(&app, &link_of(&signed(&second))));
    app.comes_back(&link_of(&signed(&second)));
    assert!(!awaits(&app, &link_of(&signed(&second))), "it came");
    app.hangs_up("carol", Close::Unproven);
    assert_eq!(app.passkey(), json!({"refused": {"says": TOO_LATE}}));
    app.pass(10_000);
    assert_eq!(app.came_of(), "waits");
    assert_eq!(app.passkey(), json!({"refused": {"says": TOO_LATE}}));
    assert!(app.pages.is_empty());
    app.presses_confirm();
    let third = app.page_opened();
    app.comes_back(&link_of(&signed(&third)));
    assert!(app.keeps().contains(&("carol.example".to_owned(), true)));
}

#[test]
fn what_no_home_asked_for_is_told_of_and_brought_to_none() {
    let mut app = App::waits_for_carol();
    let heard = app.carol().texts.len();
    let request = Request {
        audience: origin("carol"),
        challenge: [5; 32],
        expires_at: app.now().wall + 1,
        return_to: None,
        purpose: Purpose::LetIn {
            kid: app.holder.key().kid(),
            removed: false,
        },
    };
    app.comes_back(&link_of(&signed(&request)));
    assert!(app.says_unasked(), "{}", app.shown);
    assert_eq!(app.carol().texts.len(), heard);
}

/// A home has nothing signed by its own doing, nor for another device or
/// another address.
#[test]
fn a_home_that_asks_for_something_else_has_no_page_opened() {
    let of = |app: &App, home: Home, kid| {
        let request = Request {
            audience: home,
            challenge: [7; 32],
            expires_at: app.now().wall + 1,
            return_to: None,
            purpose: Purpose::LetIn {
                kid,
                removed: false,
            },
        };
        let said = prima::device::wire::FromHome::LetInRequest(Box::new(request));
        prima::json::write(&said.to_json())
    };
    let mut app = App::waits_for_carol();
    let own = app.holder.key().kid();
    let said = of(&app, origin("carol"), own);
    app.is_said_by_carol(&said);
    assert!(app.pages.is_empty(), "nobody pressed");
    for (home, kid) in [
        (origin("bob"), own),
        (origin("carol"), Digest::of(b"another device")),
    ] {
        let mut app = App::waits_for_carol();
        app.carol().is_mute = true;
        app.presses_confirm();
        let said = of(&app, home, kid);
        app.is_said_by_carol(&said);
        assert!(app.pages.is_empty(), "{said}");
    }
}

#[test]
fn a_browser_that_does_not_open_is_said_where_they_pressed() {
    let mut app = App::waits_for_carol();
    app.presses_confirm();
    app.page_opened();
    let now = app.now();
    let acts = app.homes.not_opened(now);
    app.done(acts);
    assert_eq!(app.passkey(), json!({"no_browser": {}}));
    // Its person puts the system's window away: it waits as it did.
    app.presses_confirm();
    let acts = app.homes.not_returned(now);
    app.done(acts);
    assert_eq!(app.passkey(), Json::Null);
}

/// Whoever has two accounts may pick the other's passkey: no home hears of that
/// one.
#[test]
fn a_passkey_of_another_account_is_told_to_no_home() {
    let mut app = App::waits_for_carol();
    app.presses_confirm();
    let request = app.page_opened();
    let heard = app.carol().texts.len();
    let other = FakeLog::new(2).account();
    app.comes_back(&link_of(&signed_as(other, &request)));
    assert_eq!(app.passkey(), json!({"other_account": {}}));
    assert_eq!(app.carol().texts.len(), heard);
    // The next press asks anew.
    app.presses_confirm();
    let request = app.page_opened();
    app.comes_back(&link_of(&signed(&request)));
    assert!(app.keeps().contains(&("carol.example".to_owned(), true)));
}

/// What was signed for one home is brought to no other, whatever the link says
/// that it answers.
#[test]
fn what_was_signed_for_another_home_is_brought_to_none() {
    let mut app = App::waits_for_carol();
    app.presses_confirm();
    let request = app.page_opened();
    let heard = app.carol().texts.len();
    let others = Request {
        audience: origin("bob"),
        ..request.clone()
    };
    let crafted = signed(&others);
    assert_eq!(crafted.challenge, request.challenge);
    app.comes_back(&link_of(&crafted));
    assert!(app.says_unasked(), "{}", app.shown);
    assert_eq!(app.carol().texts.len(), heard);
    // Hers is waited for all the while.
    app.closes();
    app.comes_back(&link_of(&signed(&request)));
    assert!(app.keeps().contains(&("carol.example".to_owned(), true)));
}

/// A page that ran out of time hands nothing over, and its person may begin
/// again. So they may where they closed it, a while later.
#[test]
fn a_request_that_is_over_is_waited_for_no_more() {
    for is_closed in [false, true] {
        let mut app = App::waits_for_carol();
        app.presses_confirm();
        let request = app.page_opened();
        let attempt = prima::b64::encode_url(&request.challenge);
        let none = format!("run.cyfr.app:/account/none?attempt={attempt}");
        let signed = link_of(&signed(&request));
        let awaits = |app: &App| [&none, &signed].map(|it| app.homes.awaits(it, app.now()));
        assert_eq!(awaits(&app), [true, true]);
        if is_closed {
            app.pass(LIFETIME_MS);
        } else {
            app.comes_back(&none);
        }
        assert_eq!(app.passkey(), json!({"over": {}}), "{is_closed}");
        assert_eq!(awaits(&app), [false, false], "{is_closed}");
        // What is handed over after that goes nowhere, and alarms nobody.
        let heard = app.carol().texts.len();
        app.comes_back(&signed);
        assert_eq!(app.passkey(), json!({"over": {}}));
        assert_eq!(app.carol().texts.len(), heard);
        app.presses_confirm();
        app.page_opened();
        assert_eq!(app.passkey(), json!({"opened": {}}));
    }
}

/// It is over when it is, with nothing else going on.
#[test]
fn a_request_is_over_when_its_time_is() {
    let mut app = App::waits_for_carol();
    app.presses_confirm();
    app.page_opened();
    let over = app.now().steady + LIFETIME_MS;
    while app.now().steady < over {
        assert_eq!(app.passkey(), json!({"opened": {}}));
        let due = app.homes.due(app.now()).expect("it ends");
        assert!(due <= over, "{due} and not {over}");
        app.pass(due.saturating_sub(app.now().steady).max(1));
    }
    assert_eq!(app.passkey(), json!({"over": {}}));
}

/// A home may let the device in while its person is at the browser still: what
/// they sign then changes nothing, and alarms nobody.
#[test]
fn what_is_signed_for_a_home_that_let_the_device_in_alarms_nobody() {
    let mut app = App::waits_for_carol();
    app.presses_confirm();
    let request = app.page_opened();
    app.is_said_by_carol(&app.doors[CAROL].admits());
    assert!(app.keeps().contains(&("carol.example".to_owned(), true)));
    app.comes_back(&link_of(&signed(&request)));
    assert!(!app.homes.surface.is_open());
}

/// What is refused is brought once, however often the page hands it over.
#[test]
fn what_a_home_refused_is_not_brought_again() {
    let mut app = App::waits_for_carol();
    app.presses_confirm();
    let request = app.page_opened();
    app.carol().confirms = None;
    app.comes_back(&link_of(&signed(&request)));
    app.hangs_up("carol", Close::Unproven);
    app.pass(10_000);
    let heard = app.carol().texts.len();
    app.comes_back(&link_of(&signed(&request)));
    assert_eq!(app.carol().texts.len(), heard);
    assert!(!app.says_unasked());
}

/// What was signed and not brought yet goes as its person begins anew with that
/// home.
#[test]
fn what_was_signed_goes_as_its_person_lets_go_of_the_home() {
    let mut app = App::waits_for_carol();
    app.presses_confirm();
    let request = app.page_opened();
    app.hangs_up("carol", Close::TryAgain);
    app.carol().is_dead = true;
    app.comes_back(&link_of(&signed(&request)));
    app.adds(&format!("{CAROL}/threads"));
    app.carol().is_dead = false;
    app.hangs_up("carol", Close::TryAgain);
    app.pass(10_000);
    assert_eq!(app.came_of(), "waits");
    let heard = &app.carol().heard;
    assert!(!heard.contains(&"let_in_answer".to_owned()), "{heard:?}");
}

/// A request counts from a home that has the device wait, and from no other: one
/// that is gone to again has not shown yet that it does.
#[test]
fn a_request_before_the_device_waits_opens_no_page() {
    let mut app = App::waits_for_carol();
    app.hangs_up("carol", Close::TryAgain);
    app.carol().is_dead = true;
    app.presses_confirm();
    let request = Request {
        audience: origin("carol"),
        challenge: [7; 32],
        expires_at: app.now().wall + 1,
        return_to: None,
        purpose: Purpose::LetIn {
            kid: app.holder.key().kid(),
            removed: false,
        },
    };
    let said = prima::device::wire::FromHome::LetInRequest(Box::new(request));
    app.is_said_by_carol(&prima::json::write(&said.to_json()));
    assert!(app.pages.is_empty());
}

// ----- A link that is pressed elsewhere.

#[test]
fn a_link_that_is_pressed_is_offered_and_followed_by_nobody() {
    let mut app = App::live();
    app.comes_back(&format!("{LINK}/invite#{}", "A".repeat(43)));
    let offered = app.shown["page"]["offered"].as_str().unwrap().to_owned();
    assert!(offered.starts_with(LINK));
    assert!(app.leads.is_none() && app.through.is_empty());
    // It is sent as anything that is typed.
    app.adds(&offered);
    assert!(app.leads.is_some());
    assert!(app.shown["page"].get("offered").is_none());

    // Whoever wants none of it has their list.
    let mut app = App::live();
    app.comes_back(LINK);
    app.submits(&json!({"page": "homes", "act": {"stop": {}}}));
    assert!(app.shown["page"].get("offered").is_none());
    app.comes_back(LINK);
    app.closes();
    app.lists();
    assert!(app.shown["page"].get("offered").is_none());
}

#[test]
fn a_link_that_is_pressed_by_nobody_who_is_signed_in_is_offered_then() {
    let mut app = App::signed_out();
    let says = |app: &App| {
        let page = &app.shown["page"];
        (page["step"].clone(), page.get("offered").cloned())
    };
    assert_eq!(says(&app), (json!("start"), None));
    app.comes_back(LINK);
    // It says that there is one, and not which.
    assert_eq!(says(&app), (json!("start"), Some(json!(true))));
    assert_eq!(app.homes.offered.as_ref().unwrap().link, LINK);
}

/// It waits no longer than a sign-in lasts, and goes with whoever calls that off
/// or closes its window. Another account may be signed in to with it: whoever
/// asks for that sits there.
#[test]
fn a_link_waits_for_a_sign_in_as_long_as_one_lasts() {
    let pressed = || {
        let mut app = App::signed_out();
        app.comes_back(LINK);
        app
    };
    let act = |name: &str| json!({"page": "sign_in", "act": {name: {}}});
    let has = |app: &App| app.homes.offered.is_some();
    let mut app = pressed();
    app.pass(ATTEMPT_MS - 1);
    assert!(has(&app));
    let now = app.now();
    assert!(app.homes.due(now).is_some_and(|at| at <= now.steady + 1));
    app.pass(1);
    assert!(!has(&app) && app.shown["page"].get("offered").is_none());

    let mut app = pressed();
    app.submits(&act("start"));
    assert!(has(&app));
    app.submits(&act("cancel"));
    assert!(!has(&app));
    assert_eq!(app.shown["page"]["step"], "start");
    assert!(app.shown["page"].get("offered").is_none());

    let mut app = pressed();
    app.closes();
    assert!(!has(&app));
}

/// While its person is in their browser a second link takes nobody's place: they
/// would not see it. Before that the newest is the one that they pressed.
#[test]
fn no_link_takes_the_place_of_one_that_waits_unseen() {
    let other = LINK.replace("/4000/", "/4001/");
    let mut app = App::signed_out();
    let waits = |app: &App| app.homes.offered.as_ref().unwrap().link.clone();
    app.comes_back(&other);
    app.comes_back(LINK);
    assert_eq!(waits(&app), LINK);
    app.submits(&json!({"page": "sign_in", "act": {"start": {}}}));
    app.comes_back(&other);
    assert_eq!(waits(&app), LINK);
    // The first may come while they are there: nothing waits yet.
    let mut app = App::signed_out();
    app.submits(&json!({"page": "sign_in", "act": {"start": {}}}));
    app.comes_back(&other);
    assert_eq!(waits(&app), other);
}

#[test]
fn what_is_no_link_to_a_home_is_offered_by_nobody() {
    let long = format!("{LINK}{}", "A".repeat(MAX_ADDRESS_CHARS));
    for link in [
        "https://alice.example",
        "file:///etc/passwd",
        "run.cyfr.app:/elsewhere",
        "cyfr://link/1/4000/tc A",
        "cyfr://link/\u{202e}",
        &long,
    ] {
        let mut app = App::live();
        app.comes_back(link);
        assert!(!app.homes.surface.is_open(), "{link}");
    }
}

/// The next person has nothing of the one who signed out: no link that they were
/// sent, and what lets them in with it.
#[test]
fn a_link_that_was_pressed_goes_with_whoever_signs_out() {
    let mut app = App::live();
    app.comes_back(&format!("{LINK}/invite#{}", "A".repeat(43)));
    assert!(app.homes.offered.is_some());
    let now = app.now();
    let acts = app.homes.sign_out(now);
    app.done(acts);
    assert!(app.homes.offered.is_none());
}

/// A link that is pressed while something is presented is offered once that has
/// ended, the last one alone. It goes with the page that it is offered on, and
/// with no other.
#[test]
fn a_link_that_is_pressed_behind_something_else_is_offered_after_it() {
    let mut app = App::live();
    let version = "1.2.3".into();
    let acts = app.homes.says(Notice::Updated { version }, app.now());
    app.done(acts);
    let last = format!("{LINK}/invite#{}", "A".repeat(43));
    app.comes_back(LINK);
    app.comes_back(&last);
    assert_eq!(app.shown["page"]["notice"], "updated");
    app.closes();
    assert_eq!(app.shown["page"]["page"], "homes");
    assert_eq!(app.shown["page"]["offered"], *last);
    assert!(app.leads.is_none(), "nobody pressed Add");
    app.closes();
    assert!(!app.homes.surface.is_open());
    assert!(app.homes.offered.is_none());
}

/// Whoever let a device in at one home, and pressed the link of another meanwhile,
/// has that link before them still as the first lets the device in.
#[test]
fn a_home_that_lets_the_device_in_takes_no_other_ones_page_down() {
    let mut app = App::homeless();
    let mut carol = FakeHome::new(origin("carol"), app.holder.key());
    carol.lets = Lets::Wait;
    app.doors.insert(CAROL.to_owned(), carol);
    app.adds(CAROL);
    app.presses_confirm();
    let first = link_of(&signed(&app.page_opened()));
    app.comes_back(LINK);
    assert_eq!(app.shown["page"]["offered"], LINK);
    app.comes_back(&first);
    assert!(app.keeps().contains(&("carol.example".to_owned(), true)));
    assert_eq!(app.shown["page"]["page"], "homes");
    assert_eq!(app.shown["page"]["offered"], LINK);
    assert_eq!(app.homes.shown(), None);
    // The same where they sent it, and are led there.
    app.adds(LINK);
    assert!(app.leads.is_some());
    assert_eq!(app.shown["page"]["page"], "homes");
}
