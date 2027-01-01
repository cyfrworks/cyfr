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
use crate::passkeys::{Given, Ungiven};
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

    fn comes_back(&mut self, link: &str) {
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
    app.comes_back(&link_of(&signed(&request)));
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
        if is_closed {
            app.pass(LIFETIME_MS);
        } else {
            let attempt = prima::b64::encode_url(&request.challenge);
            app.comes_back(&format!("run.cyfr.app:/account/none?attempt={attempt}"));
        }
        assert_eq!(app.passkey(), json!({"over": {}}), "{is_closed}");
        // What is handed over after that goes nowhere, and alarms nobody.
        let heard = app.carol().texts.len();
        app.comes_back(&link_of(&signed(&request)));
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

// ----- By the system's own window for a passkey.

impl App {
    /// The system gives this app the passkeys of the account's pages.
    fn has_passkeys(&mut self) {
        self.homes.sign_in = following(&self.holder, true).with_passkeys(true);
        self.pass(1);
        assert_eq!(self.shown["page"]["passkey"], true);
    }

    fn waits_with_passkeys() -> Self {
        let mut app = Self::waits_for_carol();
        app.has_passkeys();
        app
    }

    /// The same, once its person pressed and the system asks.
    fn is_asked_for_carol() -> Self {
        let mut app = Self::waits_with_passkeys();
        app.presses_confirm();
        app
    }

    /// What the system was asked last, and is not asked any more once it was taken
    /// away.
    fn asks(&self) -> bool {
        let last = self.did.iter().rev().find(|it| it.contains("ask"));
        last.is_some_and(|it| it == "ask")
    }

    /// What the page says over the system's window.
    fn lets_in(&self) -> Json {
        self.shown["page"]["confirms"].clone()
    }

    fn is_given(&mut self, came: Result<Given, Ungiven>) {
        let (ask, now) = (self.asked.clone().unwrap(), self.now());
        let acts = self.homes.given(&ask.challenge, came, now);
        self.done(acts);
    }

    fn is_signed_by(&mut self, log: &FakeLog) {
        let asked = self.asked.clone().unwrap();
        self.is_given(Ok(log.gives(&asked.challenge)));
    }
}

/// The system's window names a site and no more. So the page behind it says which
/// CYFR it is and which computer, and the person is asked once it does.
#[test]
fn the_system_asks_to_let_this_device_in_under_what_it_lets_in_where() {
    let mut app = App::is_asked_for_carol();
    assert!(app.pages.is_empty(), "no browser is opened");
    let code = prima::device::shown_code(&app.holder.key().kid());
    let said = json!({"home": CAROL, "name": "carol.example", "origin": CAROL, "code": code});
    assert_eq!(app.lets_in(), said);
    assert_eq!(app.asked_over["confirms"], said, "it stood there before");
    let ask = app.asked.clone().unwrap();
    assert_eq!((ask.site.as_str(), ask.by), ("account.example", None));
    let request = app.carol().confirms.clone().unwrap();
    assert_eq!(ask.challenge, request.digest());
    app.is_signed_by(&FakeLog::new(1));
    assert!(app.keeps().contains(&("carol.example".to_owned(), true)));
    assert!(!app.homes.surface.is_open());
    // It was answered: there is nothing to take away.
    assert!(!app.did.contains(&"unask".to_owned()), "{:?}", app.did);
}

/// A computer that its person had removed there is said to be that.
#[test]
fn a_device_that_was_removed_is_said_to_be_that() {
    let mut app = App::waits_with_passkeys();
    app.carol().is_mute = true;
    app.presses_confirm();
    let request = Request {
        audience: origin("carol"),
        challenge: [7; 32],
        expires_at: app.now().wall + 1,
        return_to: None,
        purpose: Purpose::LetIn {
            kid: app.holder.key().kid(),
            removed: true,
        },
    };
    let said = prima::device::wire::FromHome::LetInRequest(Box::new(request));
    app.is_said_by_carol(&prima::json::write(&said.to_json()));
    assert_eq!(app.lets_in()["removed"], true);
    assert!(app.asks());
}

/// The browser is the other way, and takes the request on as it is: by itself
/// where the system has none to give, and as its person asks for it.
#[test]
fn what_the_system_asks_for_a_home_goes_on_in_the_browser() {
    for by_itself in [true, false] {
        let mut app = App::is_asked_for_carol();
        let asked = app.asked.clone().unwrap();
        if by_itself {
            app.is_given(Err(Ungiven::Nothing));
        } else {
            let act = json!({"confirm": {"home": CAROL, "in_browser": true}});
            app.submits(&json!({"page": "homes", "act": act}));
            // The window goes before the browser comes.
            let of = |word: &str| app.did.iter().position(|it| it == word);
            assert!(of("unask") < of("open"), "{:?}", app.did);
            assert!(!app.asks());
        }
        let opened = if by_itself {
            json!({"opened": {"instead": true}})
        } else {
            json!({"opened": {}})
        };
        assert_eq!((app.passkey(), app.lets_in()), (opened, Json::Null));
        let request = app.page_opened();
        assert_eq!(request.digest(), asked.challenge);
        app.comes_back(&link_of(&signed(&request)));
        assert!(app.keeps().contains(&("carol.example".to_owned(), true)));
    }
    // They may begin there.
    let mut app = App::waits_with_passkeys();
    let act = json!({"confirm": {"home": CAROL, "in_browser": true}});
    app.submits(&json!({"page": "homes", "act": act}));
    app.page_opened();
    assert!(app.asked.is_none());
    // Whoever presses once more has the system asked: the browser was for that time.
    app.presses_confirm();
    assert!(app.asks() && app.pages.is_empty());
}

/// Whoever closes the system's window waits as before, and may press again.
#[test]
fn whoever_closes_the_systems_window_waits_as_before() {
    let mut app = App::is_asked_for_carol();
    app.is_given(Err(Ungiven::Closed));
    assert_eq!((app.passkey(), app.lets_in()), (Json::Null, Json::Null));
    assert_eq!(app.came_of(), "waits");
    assert!(app.pages.is_empty(), "nobody asked for a browser");
    app.presses_confirm();
    assert!(app.asks() && !app.lets_in().is_null());
    // By the page's own key, too.
    app.submits(&json!({"page": "homes", "act": {"stop": {}}}));
    assert!(!app.asks());
    assert_eq!(
        (app.came_of(), app.lets_in()),
        ("waits".to_owned(), Json::Null)
    );
}

/// A passkey of another account, and one that names none of CYFR's, is told to no
/// home.
#[test]
fn a_passkey_that_the_system_gives_of_another_account_is_told_to_no_home() {
    for names_one in [true, false] {
        let mut app = App::is_asked_for_carol();
        let heard = app.carol().texts.len();
        let asked = app.asked.clone().unwrap();
        let mut given = FakeLog::new(2).gives(&asked.challenge);
        if !names_one {
            given.user_id = b"somebody".to_vec();
        }
        app.is_given(Ok(given));
        assert_eq!(app.passkey(), json!({"other_account": {}}));
        assert_eq!(app.lets_in(), Json::Null);
        assert_eq!(app.carol().texts.len(), heard);
    }
}

/// The system's window is there as long as the page is that says what it is for,
/// and the request: whatever ends either takes it away, and an answer that comes
/// all the same is nobody's.
#[test]
fn the_systems_window_goes_with_the_page_that_says_what_it_is_for() {
    type Ends = fn(&mut App);
    let ends: [(&str, Ends); 5] = [
        ("its time is over", |app| app.pass(LIFETIME_MS)),
        ("the home let it in by itself", |app| {
            let said = app.doors[CAROL].admits();
            app.is_said_by_carol(&said);
        }),
        ("its person closed the page", App::closes),
        ("the home is removed here", |app| {
            let now = app.now();
            let acts = app.homes.remove(&origin("carol"), now);
            app.done(acts);
        }),
        ("they sign out", |app| {
            let now = app.now();
            let acts = app.homes.sign_out(now);
            app.done(acts);
        }),
    ];
    for (why, ends) in ends {
        let mut app = App::is_asked_for_carol();
        assert!(app.asks(), "{why}");
        ends(&mut app);
        assert!(!app.asks(), "{why}: {:?}", app.did);
        let heard = app.carol().texts.len();
        app.is_signed_by(&FakeLog::new(1));
        assert_eq!(app.carol().texts.len(), heard, "{why}");
    }
}

/// A home that a private link leads to has no address that says anything to
/// anybody: it is said to be one, by what it is called here.
#[test]
fn a_home_behind_a_link_is_said_to_be_one() {
    let mut app = App::asks_to_add_by_a_link(Lets::Wait);
    app.has_passkeys();
    app.adds(LINK);
    app.is_led(Ok(()));
    assert_eq!(app.came_of(), "waits");
    let home = app.shown["page"]["adding"]["home"].clone();
    app.submits(&json!({"page": "homes", "act": {"confirm": {"home": home}}}));
    let said = app.lets_in();
    assert_eq!(
        (&said["origin"], &said["name"], &said["by_link"]),
        (&home, &json!("CYFR"), &json!(true))
    );
}

/// A request that comes once nobody is at the page any more is asked for nowhere,
/// and neither is another home's while the system asks for one.
#[test]
fn the_system_asks_for_one_that_its_person_waits_at() {
    let request = |app: &App, home: &str, challenge: u8| Request {
        audience: Home::parse(home).unwrap(),
        challenge: [challenge; 32],
        expires_at: app.now().wall + 1,
        return_to: None,
        purpose: Purpose::LetIn {
            kid: app.holder.key().kid(),
            removed: false,
        },
    };
    let mut app = App::waits_with_passkeys();
    app.carol().is_mute = true;
    app.presses_confirm();
    app.closes();
    let said = prima::device::wire::FromHome::LetInRequest(Box::new(request(&app, CAROL, 7)));
    app.is_said_by_carol(&prima::json::write(&said.to_json()));
    assert!(app.asked.is_none() && app.pages.is_empty());

    let mut app = App::is_asked_for_carol();
    let (said, asked) = (app.lets_in(), app.asked.clone().unwrap());
    let (alice, now) = (origin("alice"), app.now());
    let (late, mut acts) = (request(&app, alice.as_str(), 9), Vec::new());
    app.homes.is_to_confirm(&alice, late, now, &mut acts);
    app.done(acts);
    assert_eq!(app.lets_in(), said);
    assert_eq!(app.asked.clone().unwrap().challenge, asked.challenge);
    // Nor does a browser that did not open for something else end what is asked.
    let acts = app.homes.not_opened(now);
    app.done(acts);
    assert!(app.asks() && app.lets_in() == said);
}

/// What comes meanwhile waits behind that page: nothing else stands over the
/// system's window. Another home that has its request late asks for nothing.
#[test]
fn nothing_else_stands_over_the_systems_window() {
    let mut app = App::is_asked_for_carol();
    let said = app.lets_in();
    app.card("alice", &line(1));
    assert_eq!(app.lets_in(), said);
    assert!(app.asks());
    // A home that loses the device has it wait again, and is asked for all the
    // while.
    app.hangs_up("carol", Close::TryAgain);
    app.pass(10_000);
    assert_eq!(app.lets_in(), said);
    app.is_signed_by(&FakeLog::new(1));
    assert!(app.keeps().contains(&("carol.example".to_owned(), true)));
}

/// The list has the key too, and stays once the home let the device in by itself:
/// nothing is asked there any more.
#[test]
fn a_home_in_the_list_that_lets_the_device_in_by_itself_asks_for_nothing() {
    let mut app = App::waits_with_passkeys();
    app.closes();
    app.lists();
    app.presses_confirm();
    assert!(app.asks() && !app.lets_in().is_null());
    let said = app.doors[CAROL].admits();
    app.is_said_by_carol(&said);
    assert!(app.homes.surface.is_open());
    assert_eq!((app.asks(), app.lets_in()), (false, Json::Null));
}

/// A device that is locked meanwhile has lost nothing: the page is there as it is
/// unlocked, and what is signed then is brought to the home.
#[test]
fn a_lock_takes_nothing_from_what_the_system_asks_for_a_home() {
    let mut app = App::is_asked_for_carol();
    let said = app.lets_in();
    for state in [DeviceState::Locked, DeviceState::Unlocked] {
        app.watch.enter(state);
        let now = app.now();
        let acts = app.homes.device(state, now);
        app.done(acts);
        assert!(app.asks(), "{:?}", app.did);
    }
    assert_eq!(app.lets_in(), said);
    app.is_signed_by(&FakeLog::new(1));
    app.pass(10_000);
    assert!(app.keeps().contains(&("carol.example".to_owned(), true)));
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
    app.comes_back(LINK);
    assert_eq!(app.shown["page"]["page"], "sign_in");
    assert_eq!(app.homes.offered.as_deref(), Some(LINK));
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
    assert_eq!(app.homes.offered, None);
}
