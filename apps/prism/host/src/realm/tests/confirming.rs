// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person meets whose home has this device wait: they let it in with
//! their passkey, here. And what they meet who press a link elsewhere.

use prima::device::wire::FromHome;
use prima::identity::sign_in::{
    LIFETIME_MS, PasskeyAnswer, Purpose, Request, fragment, parse_fragment,
};

use super::adding::{CAROL, LINK, LINKED};
use super::*;
use crate::passkeys::{Given, Ungiven};
use crate::realm::confirming::PRESS_MS;
use crate::signin::CLOCK_MS;
use crate::system::page::MAX_ADDRESS_CHARS;
use crate::testkit::{Lets, TOO_LATE};

/// A second home that waits.
const DAVE: &str = "https://dave.example";

/// What alice's passkey signed for `request`.
fn signed(request: &Request) -> PasskeyAnswer {
    FakeLog::new(1).lets_in(request)
}

/// The link by which the account's page hands it back.
pub(super) fn link_of(answer: &PasskeyAnswer) -> String {
    format!(
        "{SCHEME}:/account/let-in?answer={}",
        fragment(&answer.to_json())
    )
}

/// The link by which that page comes back with nothing.
fn none_of(request: &Request) -> String {
    let Purpose::LetIn { attempt, .. } = &request.purpose else {
        panic!("{request:?}");
    };
    let attempt = prima::b64::encode_url(attempt);
    format!("{SCHEME}:/account/none?attempt={attempt}")
}

impl App {
    fn presses_confirm(&mut self) {
        self.submits(&json!({"page": "homes", "act": {"confirm": {"home": CAROL}}}));
    }

    /// They were at the app, and are at their browser now.
    pub(super) fn goes_to_browser(&mut self) {
        self.attended(true);
        self.attended(false);
        self.called.clear();
    }

    /// What the account's page was opened with last.
    pub(super) fn page_opened(&mut self) -> Request {
        self.page_opened_at().1
    }

    /// The same, and at which address.
    fn page_opened_at(&mut self) -> (String, Request) {
        let address = self.pages.pop().expect("a page is opened");
        let (page, carried) = address.split_once('#').unwrap();
        assert_eq!(
            page,
            format!("{}/account/sign", directory().home().as_str())
        );
        let request = Request::read(&parse_fragment(carried).unwrap()).unwrap();
        (address, request)
    }

    pub(super) fn comes_back(&mut self, link: &str) {
        let now = self.now();
        let acts = self.homes.returned(link, now);
        self.done(acts);
    }

    /// Alice's passkey signed `request`, and her account's log is read for that.
    pub(super) fn alice_signs(&mut self, request: &Request) {
        self.signs_as(&FakeLog::new(1), request);
    }

    pub(super) fn signs_as(&mut self, log: &FakeLog, request: &Request) {
        self.comes_back(&link_of(&log.lets_in(request)));
        self.reads_log(log);
    }

    /// The person lets this device in at `home` from the list, by the passkey of `log`.
    pub(super) fn lets_in(&mut self, home: &str, log: &FakeLog) {
        self.lists();
        self.presses_confirm_at(home);
        let request = self.page_opened();
        self.signs_as(log, &request);
    }

    /// The page that their press opened is put away, and the home waits as before.
    fn puts_it_away(&mut self) {
        let (address, _) = self.page_opened_at();
        let acts = self.homes.not_returned(&address, self.now());
        self.done(acts);
        assert_eq!(self.passkey(), Json::Null);
    }

    fn is_said_by_carol(&mut self, said: &str) {
        self.is_said_by("carol", said);
    }

    fn is_said_by(&mut self, name: &str, said: &str) {
        let (home, now) = (origin(name), self.now());
        let socket = self.homes.homes[self.homes.at(&home).unwrap()].socket(Line::Device);
        let acts = self.homes.text(&home, socket, said, now);
        self.done(acts);
    }

    /// The home says what its person is to sign, which ends `lasts` from now.
    fn has_them_sign(&mut self, name: &str, lasts: Millis) {
        let request = self.request_of(name, lasts);
        self.has_them_sign_this(name, request);
    }

    /// What a home has them sign, for what was asked there last.
    fn request_of(&self, name: &str, lasts: Millis) -> Request {
        Request {
            audience: origin(name),
            challenge: [7; 32],
            expires_at: self.now().wall + lasts,
            return_to: None,
            purpose: Purpose::LetIn {
                kid: self.holder.key().kid(),
                attempt: self.doors[origin(name).as_str()].attempt,
                removed: false,
            },
        }
    }

    fn has_them_sign_this(&mut self, name: &str, request: Request) {
        let said = FromHome::LetInRequest(Box::new(request));
        self.is_said_by(name, &prima::json::write(&said.to_json()));
    }

    /// Carol's home takes its time, and so does dave's, which waits too.
    fn waits_for_two() -> Self {
        let mut app = Self::waits_for_carol();
        let mut dave = FakeHome::new(origin("dave"), app.holder.key());
        dave.lets = Lets::Wait;
        app.doors.insert(DAVE.to_owned(), dave);
        app.adds(DAVE);
        assert_eq!(app.came_of(), "waits");
        app.puts_it_away();
        for home in [CAROL, DAVE] {
            app.doors.get_mut(home).unwrap().is_mute = true;
        }
        app
    }

    fn presses_confirm_at(&mut self, home: &str) {
        self.submits(&json!({"page": "homes", "act": {"confirm": {"home": home}}}));
    }

    /// Whether anybody is asked for a passkey: by the system or at the browser.
    fn is_asked_anywhere(&self) -> bool {
        self.asks() || !self.pages.is_empty()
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
        app.puts_it_away();
        app.did();
        app
    }
}

/// The press that adds a home is the one that has its person's passkey asked for it.
#[test]
fn a_device_that_waits_is_let_in_by_a_passkey_there() {
    let mut app = App::asks_to_add(Lets::Wait);
    app.adds(CAROL);
    let request = app.page_opened();
    let kid = app.holder.key().kid();
    assert_eq!(request.audience, origin("carol"));
    assert!(matches!(request.purpose, Purpose::LetIn { kid: of, .. } if of == kid));
    assert_eq!(app.passkey(), json!({"opened": {}}));
    app.called.clear();
    app.comes_back(&link_of(&signed(&request)));
    // The home hears nothing of it before it is held to the account.
    let heard = app.carol().heard.clone();
    assert!(!heard.contains(&"let_in_answer".to_owned()), "{heard:?}");
    assert_eq!(app.passkey(), json!({"signed": {}}));
    app.reads_log(&FakeLog::new(1));
    let called = std::mem::take(&mut app.called);
    assert_eq!(called, [None, Some(Calls::LetIn)], "they are there yet");
    assert!(app.keeps().contains(&("carol.example".to_owned(), true)));
    assert!(!app.homes.surface.is_open());
    // The link that is pressed once more changes nothing, and alarms nobody.
    app.alice_signs(&request);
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
    app.alice_signs(&request);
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
    app.carol().confirms = None;
    let awaits = |app: &App, link: &str| app.homes.awaits(link, app.now());
    assert!(awaits(&app, &link_of(&signed(&first))));
    app.alice_signs(&first);
    assert!(!awaits(&app, &link_of(&signed(&first))), "it came");
    app.hangs_up("carol", Close::Unproven);
    assert_eq!(app.passkey(), json!({"refused": {"says": TOO_LATE}}));
    app.pass(10_000);
    assert_eq!(app.came_of(), "waits");
    assert_eq!(app.passkey(), json!({"refused": {"says": TOO_LATE}}));
    assert!(app.pages.is_empty());
    app.presses_confirm();
    let second = app.page_opened();
    assert!(second.digest() != first.digest());
    app.alice_signs(&second);
    assert!(app.keeps().contains(&("carol.example".to_owned(), true)));
}

/// What is signed is held to the account's log first: where no passkey of it did that,
/// or the log is not to be trusted or not to be read by this release, the home hears
/// nothing, and the next press asks anew.
#[test]
fn what_does_not_hold_by_the_account_is_brought_to_no_home() {
    type Spoils = fn() -> (FakeLog, Vec<prima::json::Value>);
    let spoils: [(&str, Spoils); 3] = [
        ("unknown_passkey", || {
            let mut log = FakeLog::new(1);
            log.loses_passkey();
            let values = log.values();
            (log, values)
        }),
        ("not_trusted", || {
            let log = FakeLog::new(1);
            let values = log.values()[..1].to_vec();
            (log, values)
        }),
        ("account_newer", || {
            let log = FakeLog::new(1);
            let mut values = log.values();
            let Some(prima::json::Value::Object(last)) = values.last_mut() else {
                panic!("an entry is an object")
            };
            last.insert("kind".to_owned(), "reclaim".into());
            (log, values)
        }),
    ];
    for has_passkeys in [false, true] {
        for (why, spoil) in spoils {
            let mut app = App::waits_for_carol();
            if has_passkeys {
                app.has_passkeys();
            }
            app.presses_confirm();
            let (log, values) = spoil();
            if has_passkeys {
                let asked = app.asked.clone().unwrap();
                app.is_given(Ok(log.gives(&asked.challenge)));
            } else {
                let request = app.page_opened();
                app.comes_back(&link_of(&log.lets_in(&request)));
            }
            let heard = app.carol().texts.len();
            let handle = Called::Unread;
            app.goes_to_browser();
            app.is_answered(&Directory::Answered {
                log: values,
                handle,
            });
            assert_eq!(app.passkey(), json!({"failed": {"why": why}}));
            assert_eq!(app.called, [Some(Calls::Word)], "they may be there yet");
            assert_eq!(app.carol().texts.len(), heard, "{why}");
            assert!(app.homes.is_signed_in());
            app.presses_confirm();
            assert!(app.is_asked_anywhere());
        }
    }
}

/// Their part is done while the directory does not answer: they are told that it is
/// held up, it is read again, and the home has it as soon as it is there.
#[test]
fn what_is_signed_waits_for_the_account_to_be_read() {
    let mut app = App::waits_for_carol();
    app.presses_confirm();
    let request = app.page_opened();
    app.did();
    app.comes_back(&link_of(&signed(&request)));
    assert_eq!(app.did(), ["read"]);
    app.is_answered(&Directory::Unreachable);
    let held_up = json!({"signed": {"held_up": true}});
    assert_eq!(app.passkey(), held_up);
    for wait in [250, 500, 1_000] {
        app.pass(wait - 1);
        assert_eq!(app.did(), [""; 0]);
        app.pass(1);
        assert_eq!(app.did(), ["read"]);
        app.is_answered(&Directory::Closed);
        assert_eq!(app.passkey(), held_up);
    }
    app.pass(2_000);
    app.reads_log(&FakeLog::new(1));
    assert!(app.keeps().contains(&("carol.example".to_owned(), true)));

    // After the time of the request it is over, and nothing is read any more.
    let mut app = App::waits_for_carol();
    app.presses_confirm();
    let request = app.page_opened();
    app.comes_back(&link_of(&signed(&request)));
    app.is_answered(&Directory::Unreachable);
    app.pass(LIFETIME_MS);
    assert_eq!(app.passkey(), json!({"over": {}}));
    app.did();
    app.pass(10_000);
    assert_eq!(app.did(), [""; 0]);
}

/// What the directory calls the account is its name here from then on.
#[test]
fn a_name_is_read_with_what_was_signed() {
    let mut app = App::waits_for_carol();
    app.presses_confirm();
    let request = app.page_opened();
    app.comes_back(&link_of(&signed(&request)));
    let log = FakeLog::new(1).values();
    let handle = Called::Held("ada".to_owned());
    app.is_answered(&Directory::Answered { log, handle });
    let account = app.kept.as_ref().unwrap().account.clone().unwrap();
    assert_eq!(account.handle.as_deref(), Some("ada"));
}

/// That a home did not take what its person signed stays said where they pressed,
/// with the key for it, and nobody goes there before their next press, which takes its
/// place.
#[test]
fn what_a_home_did_not_take_is_said_until_its_person_presses_again() {
    let mut app = App::asks_to_add_by_a_link(Lets::Wait);
    app.adds(LINK);
    app.is_led(Ok(()));
    let request = app.page_opened();
    app.doors.get_mut(LINKED).unwrap().confirms = None;
    app.alice_signs(&request);
    app.hangs_up_at(&Home::parse(LINKED).unwrap(), Close::Unproven);
    let refused = json!({"refused": {"says": TOO_LATE}});
    let of_row = |app: &App| app.row_of(LINKED)["note"]["waits"]["passkey"].clone();
    assert_eq!(
        [app.passkey(), of_row(&app)],
        [refused.clone(), refused.clone()]
    );
    let heard = app.doors[LINKED].texts.len();
    for _ in 0..40 {
        app.pass(1_000);
    }
    assert_eq!(app.doors[LINKED].texts.len(), heard);
    assert_eq!(
        (app.came_of(), app.passkey()),
        ("waits".to_owned(), refused)
    );

    app.presses_confirm_at(LINKED);
    let request = app.page_opened();
    assert_eq!(app.passkey(), json!({"opened": {}}));
    app.alice_signs(&request);
    assert_eq!(app.keeps(), [("CYFR".to_owned(), true)]);
}

#[test]
fn what_no_home_asked_for_is_told_of_and_brought_to_none() {
    let mut app = App::waits_for_carol();
    let heard = app.carol().texts.len();
    let request = Request {
        challenge: [5; 32],
        ..app.request_of("carol", 1)
    };
    app.alice_signs(&request);
    assert!(app.says_unasked(), "{}", app.shown);
    assert_eq!(app.carol().texts.len(), heard);
}

/// A home has nothing signed by its own doing, nor for another device, another press or
/// another address.
#[test]
fn a_home_that_asks_for_something_else_has_no_page_opened() {
    let mut app = App::waits_for_carol();
    app.carol().is_mute = true;
    app.has_them_sign("carol", 1);
    assert!(app.pages.is_empty(), "nobody pressed");
    let own = app.holder.key().kid();
    for (home, kid, is_this_press) in [
        (origin("bob"), own, true),
        (origin("carol"), Digest::of(b"another device"), true),
        (origin("carol"), own, false),
    ] {
        let mut app = App::waits_for_carol();
        app.carol().is_mute = true;
        app.presses_confirm();
        let attempt = app.carol().attempt;
        let request = Request {
            audience: home,
            purpose: Purpose::LetIn {
                kid,
                attempt: if is_this_press { attempt } else { [1; 32] },
                removed: false,
            },
            ..app.request_of("carol", 1)
        };
        let said = format!("{request:?}");
        app.has_them_sign_this("carol", request);
        assert!(app.pages.is_empty(), "{said}");
    }
}

/// It is said of the home whose page it was. What its person has open for another
/// is open still, and what they sign there is brought.
#[test]
fn a_browser_that_does_not_open_is_said_where_they_pressed() {
    let mut app = App::waits_for_two();
    app.presses_confirm_at(CAROL);
    app.has_them_sign("carol", LIFETIME_MS);
    let (_, hers) = app.page_opened_at();
    app.presses_confirm_at(DAVE);
    app.has_them_sign("dave", LIFETIME_MS);
    let (address, his) = app.page_opened_at();
    let awaits =
        |app: &App, request: &Request| app.homes.awaits(&link_of(&signed(request)), app.now());
    assert!(awaits(&app, &hers) && awaits(&app, &his));
    let acts = app.homes.not_opened(&address, app.clock.now());
    app.done(acts);
    assert_eq!(app.passkey(), json!({"no_browser": {}}));
    assert!(awaits(&app, &hers) && !awaits(&app, &his));
    // Its person puts the system's window away: it waits as it did.
    app.presses_confirm_at(DAVE);
    app.has_them_sign("dave", LIFETIME_MS);
    let (address, _) = app.page_opened_at();
    let acts = app.homes.not_returned(&address, app.clock.now());
    app.done(acts);
    assert_eq!(app.passkey(), Json::Null);
    assert!(awaits(&app, &hers));
}

/// Whoever begins anew with a home has nothing of what they began before brought
/// there, and is not told that a page is open for it.
#[test]
fn what_was_begun_with_a_home_goes_as_its_person_begins_anew() {
    let mut app = App::waits_for_carol();
    app.presses_confirm();
    let request = app.page_opened();
    app.adds(&format!("{CAROL}/threads"));
    assert_eq!(app.came_of(), "waits");
    let opened = json!({"opened": {}});
    assert_eq!(app.passkey(), opened, "by the press that added it");
    assert_ne!(app.page_opened().digest(), request.digest());
    app.alice_signs(&request);
    let heard = &app.carol().heard;
    assert!(!heard.contains(&"let_in_answer".to_owned()), "{heard:?}");
    assert!(!app.says_unasked(), "they did ask for it");
    assert_eq!(app.passkey(), opened);
}

/// A computer that is locked as the answer comes brings it once it is open again,
/// and no line before.
#[test]
fn what_is_signed_behind_a_lock_is_brought_after_it() {
    for has_passkeys in [false, true] {
        let mut app = App::waits_for_carol();
        if has_passkeys {
            app.has_passkeys();
        }
        app.presses_confirm();
        let enters = |app: &mut App, state: DeviceState| {
            app.watch.enter(state);
            let acts = app.homes.device(state, app.clock.now());
            app.done(acts);
        };
        enters(&mut app, DeviceState::Locked);
        let heard = app.carol().texts.len();
        if has_passkeys {
            app.is_signed_by(&FakeLog::new(1));
        } else {
            let request = app.page_opened();
            app.alice_signs(&request);
        }
        app.pass(10_000);
        assert_eq!(
            app.carol().texts.len(),
            heard,
            "nothing is said behind a lock"
        );
        assert_eq!(app.passkey(), json!({"signed": {}}));
        assert!(app.doors[CAROL].open.is_empty(), "nor is it gone to");
        enters(&mut app, DeviceState::Unlocked);
        app.pass(10_000);
        assert!(app.keeps().contains(&("carol.example".to_owned(), true)));
    }
}

/// What comes as its time is over is late, also where nobody looked at the clock
/// before, as after a sleep.
#[test]
fn what_comes_at_the_end_of_its_time_is_late() {
    let over = json!({"over": {}});
    for has_passkeys in [false, true] {
        let mut app = App::waits_for_carol();
        if has_passkeys {
            app.has_passkeys();
        }
        app.presses_confirm();
        let heard = app.carol().texts.len();
        if has_passkeys {
            app.clock.pass(LIFETIME_MS);
            app.is_signed_by(&FakeLog::new(1));
        } else {
            let link = link_of(&signed(&app.page_opened()));
            app.clock.pass(LIFETIME_MS - 1);
            assert!(app.homes.awaits(&link, app.now()));
            app.clock.pass(1);
            assert!(!app.homes.awaits(&link, app.now()));
            app.comes_back(&link);
        }
        assert_eq!(app.passkey(), over);
        assert_eq!(app.carol().texts.len(), heard);
        // So is what a home has them sign once the press is over.
        let mut app = App::waits_for_carol();
        if has_passkeys {
            app.has_passkeys();
        }
        app.carol().is_mute = true;
        app.presses_confirm();
        app.clock.pass(PRESS_MS);
        app.has_them_sign("carol", 1);
        assert!(!app.is_asked_anywhere());
        assert_eq!(app.passkey(), over);
    }
}

/// Whoever has two accounts may pick the other's passkey: no home hears of that
/// one.
#[test]
fn a_passkey_of_another_account_is_told_to_no_home() {
    let mut app = App::waits_for_carol();
    app.presses_confirm();
    let request = app.page_opened();
    let heard = app.carol().texts.len();
    app.goes_to_browser();
    app.did();
    app.comes_back(&link_of(&FakeLog::new(2).lets_in(&request)));
    assert_eq!(app.passkey(), json!({"other_account": {}}));
    assert_eq!(app.called, [Some(Calls::Word)], "they may be there yet");
    assert_eq!(app.did(), [""; 0], "whose it is says enough");
    assert_eq!(app.carol().texts.len(), heard);
    // The next press asks anew.
    app.presses_confirm();
    let request = app.page_opened();
    app.alice_signs(&request);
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
    app.alice_signs(&request);
    assert!(app.keeps().contains(&("carol.example".to_owned(), true)));
}

/// What the page of a request here hands over is waited for while that is open
/// and no longer, and nothing that anybody else may write is.
#[test]
fn the_app_waits_for_what_its_person_was_sent_to_sign() {
    let awaits = |app: &App, request: &Request| {
        let links = [link_of(&signed(request)), none_of(request)];
        links.map(|link| app.homes.awaits(&link, app.now()))
    };
    let mut app = App::waits_for_carol();
    app.presses_confirm();
    let request = app.page_opened();
    let Purpose::LetIn { kid, .. } = request.purpose else {
        panic!("{request:?}");
    };
    let others = Request {
        challenge: [9; 32],
        purpose: Purpose::LetIn {
            kid,
            attempt: [9; 32],
            removed: false,
        },
        ..request.clone()
    };
    assert_eq!(awaits(&app, &request), [true, true]);
    assert_eq!(awaits(&app, &others), [false, false]);
    app.pass(LIFETIME_MS);
    assert_eq!(awaits(&app, &request), [false, false], "its time is over");

    let mut app = App::waits_for_carol();
    app.presses_confirm();
    let request = app.page_opened();
    app.alice_signs(&request);
    assert_eq!(awaits(&app, &request), [false, false], "it came");

    // Nobody is at a browser for what the system asks itself.
    let app = App::is_asked_for_carol();
    let request = app.doors[CAROL].confirms.clone().unwrap();
    assert_eq!(awaits(&app, &request), [false, false]);
}

/// A question ends by the link that its own page comes back with, which has the number of
/// this app's. The home's number of it, a question before it and a sign-in's leave it open.
#[test]
fn a_link_back_ends_its_own_question_alone() {
    let vectors = prima::testkit::own_vectors("native_sign_in");
    let of = vectors.section("let_in");
    let request = prima::json::read(of["request"].to_string().as_bytes()).unwrap();
    let request = Request::read(&request).unwrap();
    let Purpose::LetIn { attempt, .. } = request.purpose else {
        panic!("{request:?}");
    };
    let mut ended = 0;
    for case in of["returns"].as_array().unwrap() {
        let mut app = App::waits_for_carol();
        app.carol().is_mute = true;
        app.presses_confirm();
        // The same question, of this app's own number.
        let own = app.carol().attempt;
        let asked = Request {
            challenge: request.challenge,
            ..app.request_of("carol", LIFETIME_MS)
        };
        app.has_them_sign_this("carol", asked);
        let encoded = prima::b64::encode_url;
        let link = case["link"].as_str().unwrap();
        app.comes_back(&link.replace(&encoded(&attempt), &encoded(&own)));
        let (ends, why) = (case["ends"] == true, &case["why"]);
        let left = if ends { "over" } else { "opened" };
        assert_eq!(app.passkey(), json!({left: {}}), "{why}");
        assert!(!app.says_unasked(), "{why}");
        ended += usize::from(ends);
    }
    assert_eq!(ended, 1);
}

/// A page that ran out of time hands nothing over, and its person may begin
/// again. So they may where they closed it, a while later.
#[test]
fn a_request_that_is_over_is_waited_for_no_more() {
    for is_closed in [false, true] {
        let mut app = App::waits_for_carol();
        app.presses_confirm();
        let request = app.page_opened();
        let none = none_of(&request);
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

/// It is over when it is, with nothing else going on: as it says itself, and where the
/// home's clock is ahead no later than a request lasts.
#[test]
fn a_request_is_over_when_its_time_is() {
    for (says, lasts) in [(1_000, 1_000), (2 * LIFETIME_MS, LIFETIME_MS)] {
        let mut app = App::waits_for_carol();
        app.carol().is_mute = true;
        app.presses_confirm();
        app.has_them_sign("carol", says);
        app.page_opened();
        let over = app.now().steady + lasts;
        while app.now().steady < over {
            assert_eq!(app.passkey(), json!({"opened": {}}));
            let due = app.homes.due(app.now()).expect("it ends");
            assert!(due <= over, "{due} and not {over}");
            app.pass(due.saturating_sub(app.now().steady).max(1));
        }
        assert_eq!(app.passkey(), json!({"over": {}}));
    }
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
    app.alice_signs(&request);
    assert!(!app.homes.surface.is_open());
}

/// What is refused is brought once, however often the page hands it over.
#[test]
fn what_a_home_refused_is_not_brought_again() {
    let mut app = App::waits_for_carol();
    app.presses_confirm();
    let request = app.page_opened();
    app.carol().confirms = None;
    app.alice_signs(&request);
    app.hangs_up("carol", Close::Unproven);
    app.pass(10_000);
    let heard = app.carol().texts.len();
    app.alice_signs(&request);
    assert_eq!(app.carol().texts.len(), heard);
    assert!(!app.says_unasked());
}

/// *Cancel* is that, however far they were, for whoever is signed in as for whoever is
/// not: the home hears nothing of what they signed, whenever its log is read and whatever
/// the page hands over after it. They may press for it again.
#[test]
fn what_is_cancelled_is_brought_to_no_home() {
    let brought = |app: &App| {
        let heard = app.doors[CAROL].heard.iter();
        heard.filter(|it| *it == "let_in_answer").count()
    };
    for (nth, what) in ["asked", "signed", "held up", "on its way"]
        .iter()
        .enumerate()
    {
        let mut app = App::waits_for_carol();
        app.presses_confirm();
        let request = app.page_opened();
        if nth > 0 {
            app.comes_back(&link_of(&signed(&request)));
        }
        if nth == 2 {
            app.is_answered(&Directory::Unreachable);
        }
        if nth == 3 {
            // The line is lost, and the home is not there as it is to be brought.
            app.carol().is_dead = true;
            app.hangs_up("carol", Close::TryAgain);
            app.reads_log(&FakeLog::new(1));
        }
        app.submits(&json!({"page": "homes", "act": {"stop": {}}}));
        let note = app.row(CAROL)["note"]["waits"].clone();
        assert!(
            note.is_object() && note.get("passkey").is_none(),
            "{what}: {note}"
        );
        app.carol().is_dead = false;
        if nth == 3 {
            app.hangs_up("carol", Close::TryAgain);
        }
        app.comes_back(&link_of(&signed(&request)));
        app.pass(10_000);
        app.reads_log(&FakeLog::new(1));
        assert!(!app.says_unasked(), "{what}: they did ask for it");
        assert_eq!(brought(&app), 0, "{what}");
        assert_eq!(app.keeps(), [("carol.example".to_owned(), false)], "{what}");
        app.submits(&json!({"page": "homes", "act": {"confirm": {"home": CAROL}}}));
        let request = app.page_opened();
        app.alice_signs(&request);
        assert_eq!(app.keeps(), [("carol.example".to_owned(), true)], "{what}");
    }
}

/// A page that was left open as they signed out is for nothing after that, and so it is
/// for whoever is next. Nobody is told that they never asked for it.
#[test]
fn a_page_from_before_a_sign_out_is_for_nothing_and_alarms_nobody() {
    let mut app = App::waits_for_carol();
    app.presses_confirm();
    let request = app.page_opened();
    let now = app.now();
    let acts = app.homes.sign_out(now);
    app.done(acts);
    let heard = app.carol().texts.len();
    app.alice_signs(&request);
    assert!(!app.says_unasked());
    assert!(!app.homes.is_signed_in());
    let bob = FakeLog::new(2);
    app.signs_in(&bob, "bob");
    app.signs_as(&bob, &request);
    assert!(!app.says_unasked());
    assert_eq!(app.carol().texts.len(), heard);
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
    app.alice_signs(&request);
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
    app.has_them_sign("carol", 1);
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
    fn asks_over(&self) -> Json {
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
        self.reads_log(log);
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
    assert_eq!(app.asks_over(), said);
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
        purpose: Purpose::LetIn {
            kid: app.holder.key().kid(),
            attempt: app.carol().attempt,
            removed: true,
        },
        ..app.request_of("carol", 1)
    };
    app.has_them_sign_this("carol", request);
    assert_eq!(app.asks_over()["removed"], true);
    assert!(app.asks());
}

/// Whoever signed has done their part. They are told so until the home has
/// answered, by either way, also where the line is lost meanwhile: nobody is asked
/// for what they have just done.
#[test]
fn what_is_signed_and_not_answered_is_said_to_be_on_its_way() {
    let signed_by = |app: &mut App, has_passkeys: bool| {
        if has_passkeys {
            app.is_signed_by(&FakeLog::new(1));
            return;
        }
        let request = app.page_opened();
        app.alice_signs(&request);
    };
    for has_passkeys in [false, true] {
        let begun = || {
            let mut app = App::waits_for_carol();
            if has_passkeys {
                app.has_passkeys();
            }
            app.presses_confirm();
            app.carol().is_mute = true;
            signed_by(&mut app, has_passkeys);
            assert_eq!(app.passkey(), json!({"signed": {}}));
            app
        };
        let mut app = begun();
        app.hangs_up("carol", Close::TryAgain);
        app.pass(10_000);
        assert_eq!(app.passkey(), json!({"signed": {}}));
        app.carol().is_mute = false;
        app.hangs_up("carol", Close::TryAgain);
        app.pass(10_000);
        assert!(app.keeps().contains(&("carol.example".to_owned(), true)));

        // The home did not take it, and says so: that stands, whatever the time.
        let mut app = begun();
        (app.carol().is_mute, app.carol().confirms) = (false, None);
        app.hangs_up("carol", Close::TryAgain);
        app.pass(10_000);
        app.hangs_up("carol", Close::Unproven);
        let refused = json!({"refused": {"says": TOO_LATE}});
        assert_eq!(app.passkey(), refused);
        app.pass(LIFETIME_MS);
        assert_eq!(app.passkey(), refused);

        // It never says anything: they may try again once the request is over.
        let mut app = begun();
        app.pass(LIFETIME_MS);
        assert_eq!(app.passkey(), json!({"over": {}}));
    }
}

/// What is signed is signed. A page that is open still may hand over something else
/// for the same: neither the row nor what waits to be brought is changed by that,
/// and nobody is alarmed. What nobody waits for any more is brought to nobody.
#[test]
fn what_is_signed_is_signed() {
    let locked = |is: bool, app: &mut App| {
        let state = if is {
            DeviceState::Locked
        } else {
            DeviceState::Unlocked
        };
        app.watch.enter(state);
        let acts = app.homes.device(state, app.clock.now());
        app.done(acts);
    };
    let brought = |app: &App| {
        let texts = app.doors[CAROL].texts.iter();
        let brought = texts.filter(|it| it.contains("let_in_answer"));
        brought.cloned().collect::<Vec<_>>()
    };
    let begun = || {
        let mut app = App::is_asked_for_carol();
        let request = app.carol().confirms.clone().unwrap();
        locked(true, &mut app);
        app.is_signed_by(&FakeLog::new(1));
        (app, request)
    };
    let (mut app, request) = begun();
    for person in [1, 2] {
        let other = FakeLog::new(person).lets_in(&request);
        app.comes_back(&link_of(&other));
        assert!(!app.says_unasked(), "{person}");
        assert_eq!(app.passkey(), json!({"signed": {}}), "{person}");
    }
    locked(false, &mut app);
    assert_eq!(brought(&app).len(), 1);
    assert!(app.keeps().contains(&("carol.example".to_owned(), true)));

    let (mut app, _) = begun();
    app.pass(LIFETIME_MS);
    assert_eq!(app.passkey(), json!({"over": {}}));
    locked(false, &mut app);
    app.pass(10_000);
    assert!(brought(&app).is_empty());
    assert_eq!(app.passkey(), json!({"over": {}}));
}

/// A question that the system could not be asked yet goes with what it was for.
#[test]
fn a_question_that_waits_goes_with_what_it_is_for() {
    let mut app = App::waits_with_passkeys();
    app.carol().is_mute = true;
    app.presses_confirm();
    app.homes.stands = DeviceState::Locked;
    app.has_them_sign("carol", 1);
    assert!(app.homes.unasked.is_some() && !app.asks());
    app.is_said_by_carol(&app.doors[CAROL].admits());
    app.homes.stands = DeviceState::Unlocked;
    app.lists();
    assert!(app.homes.unasked.is_none() && !app.asks());
}

/// The system has one window, and it is for the home that they pressed for last: what it
/// asks, what stands there of it, and whom the answer is brought to are of that one.
#[test]
fn a_press_for_another_home_takes_the_systems_window_from_the_first() {
    for in_browser in [false, true] {
        let mut app = App::waits_for_two();
        app.has_passkeys();
        let asks = |app: &mut App, home: &str, name: &str| {
            app.presses_confirm_at(home);
            app.has_them_sign(name, 60_000);
            app.asked.clone().unwrap().challenge
        };
        let carols = asks(&mut app, CAROL, "carol");
        app.did();
        if in_browser {
            let act = json!({"confirm": {"home": DAVE, "in_browser": true}});
            app.submits(&json!({"page": "homes", "act": act}));
            app.has_them_sign("dave", 60_000);
        } else {
            let daves = asks(&mut app, DAVE, "dave");
            assert_ne!(daves, carols);
            assert_eq!(app.asks_over()["home"], DAVE);
        }
        assert!(app.did.contains(&"unask".to_owned()));
        assert_eq!(app.asks(), !in_browser);
        // What came of the first one's is nobody's.
        let given = FakeLog::new(1).gives(&carols);
        let acts = app.homes.given(&carols, Ok(given), app.clock.now());
        app.done(acts);
        assert!(!app.carol().heard.contains(&"let_in_answer".to_owned()));
        if !in_browser {
            app.is_signed_by(&FakeLog::new(1));
            let heard = &app.doors[DAVE].heard;
            assert!(heard.contains(&"let_in_answer".to_owned()), "{heard:?}");
        }
        assert!(!app.carol().heard.contains(&"let_in_answer".to_owned()));
        assert_eq!(app.asks_over(), Json::Null);
    }
}

/// The browser is the other way, and takes the request on as it is: by itself
/// where the system has none to give or its window went wrong, and as its person asks
/// for it.
#[test]
fn what_the_system_asks_for_a_home_goes_on_in_the_browser() {
    for by_itself in [Some(Ungiven::Nothing), Some(Ungiven::Failed), None] {
        let mut app = App::is_asked_for_carol();
        let asked = app.asked.clone().unwrap();
        if let Some(why) = by_itself {
            app.is_given(Err(why));
        } else {
            let act = json!({"confirm": {"home": CAROL, "in_browser": true}});
            app.submits(&json!({"page": "homes", "act": act}));
            // The window goes before the browser comes.
            let of = |word: &str| app.did.iter().position(|it| it == word);
            assert!(of("unask") < of("open"), "{:?}", app.did);
            assert!(!app.asks());
        }
        let opened = if by_itself.is_some() {
            json!({"opened": {"instead": true}})
        } else {
            json!({"opened": {}})
        };
        assert_eq!((app.passkey(), app.asks_over()), (opened, Json::Null));
        let request = app.page_opened();
        assert_eq!(request.digest(), asked.challenge);
        app.alice_signs(&request);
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
    assert_eq!((app.passkey(), app.asks_over()), (Json::Null, Json::Null));
    assert_eq!(app.came_of(), "waits");
    assert!(app.pages.is_empty(), "nobody asked for a browser");
    // What came of the question before is nobody's once they press again.
    let before = app.asked.clone().unwrap();
    app.presses_confirm();
    let acts = app
        .homes
        .given(&before.challenge, Err(Ungiven::Nothing), app.clock.now());
    app.done(acts);
    assert!(app.asks() && !app.asks_over().is_null() && app.pages.is_empty());
    // By the page's own key, too.
    app.submits(&json!({"page": "homes", "act": {"stop": {}}}));
    assert!(!app.asks());
    assert_eq!(
        (app.came_of(), app.asks_over()),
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
        assert_eq!(app.asks_over(), Json::Null);
        assert_eq!(app.carol().texts.len(), heard);
    }
}

/// The system's window is there as long as the page is that says what it is for,
/// and the request: whatever ends either takes it away, and an answer that comes
/// all the same is nobody's.
#[test]
fn the_systems_window_goes_with_the_page_that_says_what_it_is_for() {
    type Ends = fn(&mut App);
    let ends: [(&str, Ends); 6] = [
        ("its time is over", |app| app.pass(LIFETIME_MS)),
        ("the home shut its door for good", |app| {
            let refused = FromHome::Refused {
                class: prima::Class::Forbidden,
                message: "This CYFR lets nobody in.".to_owned(),
            };
            app.is_said_by_carol(&prima::json::write(&refused.to_json()));
            app.hangs_up("carol", Close::Unproven);
            assert_eq!(app.came_of(), "refused");
        }),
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
    let said = app.asks_over();
    assert_eq!(
        (&said["origin"], &said["name"], &said["by_link"]),
        (&home, &json!("CYFR"), &json!(true))
    );
}

/// What comes meanwhile waits behind that page: nothing else stands over the
/// system's window. Another home that has its request late asks for nothing.
#[test]
fn nothing_else_stands_over_the_systems_window() {
    let mut app = App::is_asked_for_carol();
    let said = app.asks_over();
    app.card("alice", &line(1));
    assert_eq!(app.asks_over(), said);
    assert!(app.asks());
    // A home that loses the device has it wait again, and is asked for all the
    // while.
    app.hangs_up("carol", Close::TryAgain);
    app.pass(10_000);
    assert_eq!(app.asks_over(), said);
    // Nor does a browser that did not open for something else end it.
    let elsewhere = "https://account.example/account/sign#x";
    let acts = app.homes.not_opened(elsewhere, app.clock.now());
    app.done(acts);
    assert!(app.asks() && app.asks_over() == said);
    app.is_signed_by(&FakeLog::new(1));
    assert!(app.keeps().contains(&("carol.example".to_owned(), true)));
}

/// What the host has to say waits behind that page too, and comes before the list
/// as soon as the system asks no more: whoever leaves from there would never have
/// read it.
#[test]
fn a_notice_waits_behind_what_the_system_asks_for() {
    let not_kept = json!({"page": "notice", "notice": "not_kept"});
    let mut app = App::is_asked_for_carol();
    let said = app.asks_over();
    let acts = app
        .homes
        .says_first(Notice::NotKept { browser: false }, app.clock.now());
    app.done(acts);
    assert!(app.asks() && app.asks_over() == said, "{}", app.shown);
    app.is_given(Err(Ungiven::Closed));
    assert_eq!(app.shown["page"], not_kept);
    app.closes();
    assert_eq!(
        (app.came_of(), app.asks_over()),
        ("waits".to_owned(), Json::Null)
    );
    app.closes();
    assert!(!app.homes.surface.is_open(), "it is said once");

    // So it does as the system asks for a sign-in.
    let mut app = App::signed_out_on(true);
    app.begins_without_a_home();
    let asks = app.shown["page"].clone();
    assert_eq!(asks["step"], "passkey");
    let acts = app
        .homes
        .says_first(Notice::NotKept { browser: false }, app.clock.now());
    app.done(acts);
    assert!(app.asks() && app.shown["page"] == asks, "{}", app.shown);
    app.is_given(Err(Ungiven::Closed));
    assert_eq!(app.shown["page"], not_kept);
    app.closes();
    assert_eq!(app.shown["page"]["step"], "start");
}

/// The system's window goes as the program ends, and what is given there by then lets
/// this device in nowhere.
#[test]
fn no_passkey_is_asked_for_once_the_program_ends() {
    for ends in [Homes::quits, Homes::session_ends, Homes::signs_no_more] {
        let mut app = App::is_asked_for_carol();
        let now = app.now();
        let acts = ends(&mut app.homes, now);
        app.is_signed_by(&FakeLog::new(1));
        app.done(acts);
        assert!(!app.asks() && app.homes.asks.is_none());
        assert!(!app.keeps().contains(&("carol.example".to_owned(), true)));

        // Nor one that could not be asked yet.
        let mut app = App::waits_with_passkeys();
        app.carol().is_mute = true;
        app.presses_confirm();
        app.homes.stands = DeviceState::Locked;
        app.has_them_sign("carol", 1);
        let now = app.now();
        let acts = ends(&mut app.homes, now);
        app.homes.stands = DeviceState::Unlocked;
        app.done(acts);
        app.lists();
        assert!(app.homes.unasked.is_none() && !app.asks());
    }
}

/// What its person does themselves goes before it. The system's window ends then,
/// and the page that they find afterwards says of nothing that it is asked for.
#[test]
fn what_its_person_does_first_ends_what_the_system_asks_for() {
    let mut app = App::live();
    app.writes("half a");
    let mut carol = FakeHome::new(origin("carol"), app.holder.key());
    carol.lets = Lets::Wait;
    app.doors.insert(CAROL.to_owned(), carol);
    app.lists();
    app.adds(CAROL);
    app.has_passkeys();
    app.presses_confirm();
    assert!(app.asks() && !app.asks_over().is_null());
    app.quits();
    app.did.push("ask".to_owned());
    assert_eq!(app.shown["page"]["page"], "unsent");
    let asked = app.asked.clone().unwrap();
    assert!(app.homes.asks.is_none());
    app.closes();
    assert_eq!(
        (app.came_of(), app.asks_over()),
        ("waits".to_owned(), Json::Null)
    );
    app.is_given(Ok(FakeLog::new(1).gives(&asked.challenge)));
    assert!(!app.keeps().contains(&("carol.example".to_owned(), true)));

    // A question waits for its own page, which comes in the place of another.
    let mut app = App::signed_out_on(true);
    app.begins_without_a_home();
    assert!(app.asks());
    assert_eq!(app.asked_over["step"], "passkey");
}

// ----- What one press is for, by either way.

/// One home is asked at a time, by the last press alone: for as long as its person
/// is at that page and does nothing else there, and for a short time. Its row says
/// so meanwhile. What a home says to sign after that, and what another says
/// meanwhile, opens nothing.
#[test]
fn a_press_is_for_one_home_and_for_a_while() {
    type Ends = fn(&mut App);
    fn act(app: &mut App, act: &Json) {
        app.submits(&json!({"page": "homes", "act": act}));
    }
    fn enters(app: &mut App, state: DeviceState) {
        app.watch.enter(state);
        let acts = app.homes.device(state, app.clock.now());
        app.done(acts);
    }
    let ends: [(&str, Ends); 14] = [
        ("", |_| ()),
        (
            "they are at something else there, and sent nothing",
            |app| {
                app.says_by(Command::SystemCall, json!({"t": "begins"}));
            },
        ),
        ("the computer is locked for a moment", |app| {
            enters(app, DeviceState::Locked);
            enters(app, DeviceState::Unlocked);
        }),
        // No time has passed for the app then, however long it was.
        ("the computer slept", |app| {
            enters(app, DeviceState::Suspended);
            enters(app, DeviceState::Unlocked);
        }),
        ("they let go of it", |app| act(app, &json!({"stop": {}}))),
        ("they closed the page, and opened it again", |app| {
            app.closes();
            app.lists();
        }),
        ("they pressed for another", |app| {
            app.presses_confirm_at(DAVE);
        }),
        ("its time is over", |app| app.pass(PRESS_MS)),
        ("they added another", |app| app.adds(DAVE)),
        ("a link came", |app| app.comes_back(LINK)),
        ("they called one something else", |app| {
            let bob = json!({"home": "https://bob.example", "name": "Bob's"});
            act(app, &json!({"rename": bob}));
        }),
        ("they removed one", |app| {
            act(app, &json!({"remove": {"home": "https://bob.example"}}));
        }),
        ("they opened it in the browser", |app| {
            act(app, &json!({"browse": {"home": CAROL}}));
        }),
        ("they opened the guide", |app| {
            act(app, &json!({"guide": {}}))
        }),
    ];
    let says = |app: &App| app.row(CAROL)["note"]["waits"]["passkey"].clone();
    for has_passkeys in [false, true] {
        let begun = || {
            let mut app = App::waits_for_two();
            if has_passkeys {
                app.has_passkeys();
            }
            app.presses_confirm_at(CAROL);
            assert_eq!(says(&app), json!({"pressed": {}}));
            app
        };
        for (why, ends) in ends {
            let mut app = begun();
            ends(&mut app);
            let is_pressed = says(&app) == json!({"pressed": {}});
            assert_eq!(is_pressed, why.is_empty(), "{why}");
            // It is there again, and says it by itself or as it is asked.
            app.pass(1_000);
            app.has_them_sign("carol", 1);
            assert_eq!(app.is_asked_anywhere(), why.is_empty(), "{why}");
        }
        // The press that counts is answered, whatever another home says first.
        let mut app = begun();
        app.presses_confirm_at(DAVE);
        app.has_them_sign("carol", 1);
        app.has_them_sign("dave", 1);
        if has_passkeys {
            assert_eq!(app.asks_over()["home"], DAVE);
        } else {
            assert_eq!(app.page_opened().audience, origin("dave"));
        }
    }
    // Whoever waited for it is told, and may press again.
    let mut app = App::waits_for_carol();
    app.carol().is_mute = true;
    app.presses_confirm();
    let over = app.now().steady + PRESS_MS;
    while app.now().steady < over {
        assert_eq!(app.passkey(), json!({"pressed": {}}));
        // With nothing else going on, too.
        let due = app.homes.due(app.now()).expect("it ends");
        assert!(due <= over, "{due} and not {over}");
        app.pass(due.saturating_sub(app.now().steady).max(1));
    }
    assert_eq!(app.passkey(), json!({"over": {}}));
    // That press asks the home anew, which never said a word to the first.
    app.carol().is_mute = false;
    app.presses_confirm();
    app.page_opened();
}

/// A home that waits already is asked nothing anew by another press, which would
/// void what it asked before. What it asked goes on where they pressed for.
#[test]
fn a_second_press_asks_a_home_nothing_anew() {
    // Since they put away what the press that added it had opened.
    let asks = |app: &App| {
        let heard = app.doors[CAROL].heard.iter();
        heard.filter(|it| *it == "let_in").count() - 1
    };
    let in_browser =
        json!({"page": "homes", "act": {"confirm": {"home": CAROL, "in_browser": true}}});
    // It has not said yet what they sign.
    let mut app = App::waits_with_passkeys();
    app.carol().is_mute = true;
    app.presses_confirm();
    app.submits(&in_browser);
    assert_eq!((asks(&app), app.passkey()), (1, json!({"pressed": {}})));
    app.has_them_sign("carol", LIFETIME_MS);
    assert!(app.asked.is_none(), "they pressed for the browser last");
    let first = app.page_opened();
    // The page is open for it, and is opened again. Then the system asks.
    app.submits(&in_browser);
    assert_eq!(app.page_opened().digest(), first.digest());
    app.presses_confirm();
    assert!(app.asks() && !app.asks_over().is_null());
    assert_eq!(app.asked.clone().unwrap().challenge, first.digest());
    assert_eq!(asks(&app), 1);
    // The page that is open still hands it over first: nobody is asked any more.
    app.alice_signs(&first);
    assert!(!app.asks() && app.asks_over().is_null());
    let waits = json!({"signed": {}});
    assert_eq!(app.passkey(), waits);
    // No press is left that could be over after that, and no second answer counts.
    app.pass(PRESS_MS);
    app.is_signed_by(&FakeLog::new(1));
    app.alice_signs(&first);
    assert_eq!(app.passkey(), waits);

    // A line that was lost meanwhile took the question with it.
    let mut app = App::waits_for_carol();
    app.carol().is_mute = true;
    app.presses_confirm();
    app.carol().is_mute = false;
    app.hangs_up("carol", Close::TryAgain);
    app.pass(10_000);
    assert_eq!(asks(&app), 2);
    app.page_opened();
}

/// What is over, and what is good for longer than the account's page takes, is
/// asked for by neither way.
#[test]
fn a_request_that_is_out_of_time_is_asked_for_by_nobody() {
    let longest = ATTEMPT_MS + CLOCK_MS;
    for has_passkeys in [false, true] {
        for (lasts, is_asked) in [(0, false), (1, true), (longest, true), (longest + 1, false)] {
            let mut app = App::waits_for_carol();
            if has_passkeys {
                app.has_passkeys();
            }
            app.carol().is_mute = true;
            app.presses_confirm();
            app.has_them_sign("carol", lasts);
            assert_eq!(app.is_asked_anywhere(), is_asked, "{lasts}");
            if !is_asked {
                // It has just been said: one of the two clocks is wrong.
                assert_eq!(app.passkey(), json!({"clock": {}}));
            }
        }
    }
}

/// The list has the key too, and stays once the home let the device in by itself:
/// nothing is asked there any more.
#[test]
fn a_home_in_the_list_that_lets_the_device_in_by_itself_asks_for_nothing() {
    let mut app = App::waits_with_passkeys();
    app.closes();
    app.lists();
    app.presses_confirm();
    assert!(app.asks() && !app.asks_over().is_null());
    let said = app.doors[CAROL].admits();
    app.is_said_by_carol(&said);
    assert!(app.homes.surface.is_open());
    assert_eq!((app.asks(), app.asks_over()), (false, Json::Null));
}

/// A device that is locked meanwhile has lost nothing: the page is there as it is
/// unlocked, and what is signed then is brought to the home.
#[test]
fn a_lock_takes_nothing_from_what_the_system_asks_for_a_home() {
    let mut app = App::is_asked_for_carol();
    let said = app.asks_over();
    for state in [DeviceState::Locked, DeviceState::Unlocked] {
        app.watch.enter(state);
        let now = app.now();
        let acts = app.homes.device(state, now);
        app.done(acts);
        assert!(app.asks(), "{:?}", app.did);
    }
    assert_eq!(app.asks_over(), said);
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

/// Whoever is known here signs in first, and the page of that says that a link waits and
/// not which. On a computer that knows nobody it stands in the field at once.
#[test]
fn a_link_that_is_pressed_by_nobody_who_is_signed_in_is_offered() {
    let mut app = App::known();
    let says = |app: &App| {
        let page = &app.shown["page"];
        (page["step"].clone(), page.get("offered").cloned())
    };
    assert_eq!(says(&app), (json!("start"), None));
    app.comes_back(LINK);
    assert_eq!(says(&app), (json!("start"), Some(json!(true))));
    assert_eq!(app.homes.offered.as_ref().unwrap().link.as_str(), LINK);

    let mut app = App::signed_out();
    app.comes_back(LINK);
    let first = json!({"page": "homes", "homes": [], "first": true, "offered": LINK});
    assert_eq!(app.shown["page"], first);
    assert!(app.leads.is_none(), "nobody pressed Add");
}

/// It waits no longer than a sign-in lasts, and goes with whoever calls that off
/// or closes its window. Another account may be signed in to with it: whoever
/// asks for that sits there.
#[test]
fn a_link_waits_for_a_sign_in_as_long_as_one_lasts() {
    let pressed = || {
        let mut app = App::known();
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
    let mut app = App::known();
    let waits = |app: &App| app.homes.offered.as_ref().unwrap().link.as_str().to_owned();
    app.comes_back(&other);
    app.comes_back(LINK);
    assert_eq!(waits(&app), LINK);
    app.submits(&json!({"page": "sign_in", "act": {"start": {}}}));
    app.comes_back(&other);
    assert_eq!(waits(&app), LINK);
    // The first may come while they are there: nothing waits yet.
    let mut app = App::known();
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
        &format!("{SCHEME}:/elsewhere"),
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
    app.reads_log(&FakeLog::new(1));
    assert!(app.keeps().contains(&("carol.example".to_owned(), true)));
    assert_eq!(app.shown["page"]["page"], "homes");
    assert_eq!(app.shown["page"]["offered"], LINK);
    assert_eq!(app.homes.shown(), None);
    // The same where they sent it, and are led there.
    app.adds(LINK);
    assert!(app.leads.is_some());
    assert_eq!(app.shown["page"]["page"], "homes");
}
