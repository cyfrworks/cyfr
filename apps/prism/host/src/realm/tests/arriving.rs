// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What somebody meets whom this computer does not know and who has a home: they give
//! that first, and the one touch that lets this computer in there says who they are. And
//! what each finds of theirs on a computer that several people share.

use prima::device::shown_code;

use super::adding::{CAROL, LINK, LINKED};
use super::*;
use crate::testkit::{Lets, TOO_LATE};

/// Nobody is signed in on a computer that knows nobody, and there is carol's home, which
/// has it wait.
fn new(has_passkeys: bool) -> App {
    let mut app = App::signed_out_on(has_passkeys);
    let mut carol = FakeHome::new(origin("carol"), crate::keys::PublicKey([0; 32]));
    carol.lets = Lets::Wait;
    app.doors.insert(CAROL.to_owned(), carol);
    app.submits(&json!({"page": "sign_in", "act": {"start": {}}}));
    let first = json!({"page": "homes", "homes": [], "first": true});
    let mut page = app.shown["page"].clone();
    page.as_object_mut().unwrap().remove("passkey");
    assert_eq!(page, first);
    app.did();
    app
}

fn act(app: &mut App, name: &str) {
    app.submits(&json!({"page": "homes", "act": {name: {}}}));
}

/// The home heard nothing but a hello, and nothing is kept here.
fn is_nowhere(app: &App) -> bool {
    let heard = &app.doors[CAROL].heard;
    let kept = app.kept.as_ref().unwrap();
    !heard.contains(&"let_in_answer".to_owned())
        && kept.account.is_none()
        && !kept.write().contains("carol")
}

/// The Mac's own window says what it is for, so there is nothing more to ask: one
/// touch, and they are there.
#[test]
fn one_touch_says_who_they_are_and_lets_this_computer_in() {
    let mut app = new(true);
    app.adds(CAROL);
    assert_eq!(app.did(), ["ask"]);
    let code = shown_code(&app.holder.key().kid());
    let confirms = json!({"home": CAROL, "name": "carol.example", "origin": CAROL, "code": code});
    assert_eq!(app.shown["page"]["confirms"], confirms);
    assert!(is_nowhere(&app) && !app.homes.is_signed_in());
    let log = FakeLog::new(1);
    app.gives(&log);
    assert_eq!(app.did(), ["read"]);
    assert!(is_nowhere(&app) && !app.homes.is_signed_in());
    app.reads_log(&log);
    assert!(app.homes.is_signed_in());
    let account = app.kept.as_ref().unwrap().account.clone().unwrap();
    assert_eq!(account.identifier, log.account());
    assert_eq!(account.handle.as_deref(), Some("alice"));
    assert_eq!(app.keeps(), [("carol.example".to_owned(), true)]);
    assert_eq!(app.homes.shown(), Some(&origin("carol")));
    assert!(!app.homes.surface.is_open());
    // The next start finds all of it, by the same key.
    app.carol().heard.clear();
    app.starts_again();
    assert!(app.homes.is_signed_in());
    assert_eq!(app.carol().heard[0], "renew");
}

/// A home says that it let this computer in, and nobody has said who they are: that is no
/// home's to say. It is left, nothing of it is shown or kept, and they are told. However
/// they go on, nothing of it is there.
#[test]
fn a_home_that_says_who_is_here_is_left() {
    for (has_passkeys, is_late) in [(false, false), (true, false), (false, true), (true, true)] {
        let mut app = new(has_passkeys);
        if !is_late {
            app.carol().lets = Lets::In;
        }
        app.adds(CAROL);
        let request = (is_late && !has_passkeys).then(|| app.page_opened());
        if is_late {
            let (admits, now) = (app.carol().admits(), app.now());
            let at = app.homes.at(&origin("carol")).unwrap();
            let socket = app.homes.homes[at].socket(Line::Device);
            let acts = app.homes.text(&origin("carol"), socket, &admits, now);
            app.done(acts);
        }
        assert_eq!(app.came_of(), "unusable");
        assert!(app.homes.homes.is_empty() && app.homes.shown().is_none());
        assert!(is_nowhere(&app) && !app.homes.is_signed_in());
        assert!(app.carol().open.is_empty());
        // What they sign for it all the same is for nothing.
        if let Some(request) = request {
            app.signs_as(&FakeLog::new(1), &request);
            assert!(app.shown["page"].get("computer").is_none());
        }
        act(&mut app, "sign_in");
        assert!(app.homes.homes.is_empty() && app.homes.shown().is_none());
        act_of_sign_in(&mut app, "cancel");
        app.starts_again();
        assert_eq!(app.shown["page"]["step"], "start");
    }
}

/// Whoever goes on without the home that they gave is before none: what was shown goes
/// with the list, whatever had shown it.
#[test]
fn what_is_shown_goes_with_the_first_home() {
    let mut app = new(false);
    app.adds(CAROL);
    let (now, mut acts) = (app.now(), Vec::new());
    app.homes.switch(&origin("carol"), now, &mut acts);
    app.done(acts);
    assert_eq!(app.homes.shown(), Some(&origin("carol")));
    act(&mut app, "sign_in");
    assert!(app.homes.homes.is_empty() && app.homes.shown().is_none());
}

fn act_of_sign_in(app: &mut App, name: &str) {
    app.submits(&json!({"page": "sign_in", "act": {name: {}}}));
}

/// The lid is closed over what they signed, or over whose it is, and opened the next
/// morning. The steady clock stood still meanwhile, and the request is over all the same:
/// it says itself when, by the wall.
#[test]
fn what_was_signed_last_night_signs_nobody_in() {
    for has_passkeys in [true, false] {
        for is_read in [true, false] {
            let mut app = new(has_passkeys);
            app.adds(CAROL);
            let log = FakeLog::new(1);
            if has_passkeys {
                app.gives(&log);
            } else {
                let request = app.page_opened();
                app.comes_back(&confirming::link_of(&log.lets_in(&request)));
            }
            if is_read && !has_passkeys {
                app.reads_log(&log);
                assert!(app.shown["page"].get("computer").is_some());
            } else {
                app.is_answered(&Directory::Unreachable);
            }
            let enters = |app: &mut App, state: DeviceState| {
                app.watch.enter(state);
                let now = app.now();
                let acts = app.homes.device(state, now);
                app.done(acts);
            };
            enters(&mut app, DeviceState::Suspended);
            app.clock.set_wall(app.now().wall + 10 * 3_600_000);
            enters(&mut app, DeviceState::Unlocked);
            // Whichever comes first: the next look at the clock, or the log.
            app.reads_log(&log);
            act(&mut app, "add_computer");
            app.pass(1_000);
            assert!(is_nowhere(&app) && !app.homes.is_signed_in());
            let note = &app.shown["page"]["adding"]["note"]["waits"]["passkey"];
            assert_eq!(*note, json!({"over": {}}));
        }
    }
}

/// Another user of this computer may have had a passkey of their own sign what was
/// opened in a browser. So whose it is stands there before anything is done by it.
#[test]
fn what_came_through_a_browser_waits_for_their_word() {
    let mut app = new(false);
    app.adds(CAROL);
    let request = app.page_opened();
    let log = FakeLog::new(1);
    app.goes_to_browser();
    app.signs_as(&log, &request);
    let code = shown_code(&app.holder.key().kid());
    let computer = json!({
        "account": {"id": log.account().to_string(), "name": "alice"},
        "accounts": "account.example", "home": CAROL, "name": "carol.example", "origin": CAROL, "code": code,
    });
    assert_eq!(app.shown["page"]["computer"], computer);
    assert!(is_nowhere(&app) && !app.homes.is_signed_in());
    assert_eq!(app.called, [Some(Calls::Word)], "they may be there yet");
    act(&mut app, "add_computer");
    assert!(app.homes.is_signed_in());
    assert_eq!(app.keeps(), [("carol.example".to_owned(), true)]);
    assert!(!app.homes.surface.is_open());
    assert_eq!(app.homes.shown(), Some(&origin("carol")));
}

/// Whoever signs in through their browser to no home hears so too where that came to
/// nothing: they may be at the browser yet.
#[test]
fn whoever_fails_to_sign_in_through_their_browser_is_called() {
    let mut app = App::known();
    app.begins();
    let attempt = app.homes.sign_in.attempt().unwrap();
    let log = FakeLog::new(1);
    app.goes_to_browser();
    app.comes_back(&super::adding::link_of(&attempt, &log));
    app.is_answered(&Directory::Unknown);
    assert_eq!(app.shown["page"]["why"], "no_such_account");
    assert_eq!(app.called, [Some(Calls::Word)]);
}

/// Whoever it was not says so, and no home hears of it. They may begin again at once.
#[test]
fn what_came_through_a_browser_and_is_not_theirs_goes() {
    let mut app = new(false);
    app.adds(CAROL);
    let request = app.page_opened();
    app.signs_as(&FakeLog::new(2), &request);
    assert!(app.shown["page"].get("computer").is_some());
    act(&mut app, "stop");
    let first = json!({"page": "homes", "homes": [], "first": true});
    assert_eq!(app.shown["page"], first);
    assert!(is_nowhere(&app) && !app.homes.is_signed_in());
    // What the page hands over once more alarms nobody, and is for nothing.
    app.signs_as(&FakeLog::new(2), &request);
    assert_eq!(app.shown["page"], first);

    app.adds(CAROL);
    let request = app.page_opened();
    app.signs_as(&FakeLog::new(1), &request);
    act(&mut app, "add_computer");
    assert_eq!(app.keeps(), [("carol.example".to_owned(), true)]);
}

/// It is over as the request is, and asks nobody after that.
#[test]
fn nobody_adds_this_computer_after_the_request_is_over() {
    let mut app = new(false);
    app.adds(CAROL);
    let request = app.page_opened();
    app.signs_as(&FakeLog::new(1), &request);
    app.pass(prima::identity::sign_in::LIFETIME_MS);
    assert!(app.shown["page"].get("computer").is_none());
    let note = &app.shown["page"]["adding"]["note"]["waits"]["passkey"];
    assert_eq!(*note, json!({"over": {}}));
    act(&mut app, "add_computer");
    assert!(is_nowhere(&app) && !app.homes.is_signed_in());
    // They press for it once more there.
    app.submits(&json!({"page": "homes", "act": {"confirm": {"home": CAROL}}}));
    let request = app.page_opened();
    app.signs_as(&FakeLog::new(1), &request);
    act(&mut app, "add_computer");
    assert!(app.homes.is_signed_in());
}

/// Whoever closes the window while they are in their browser finds the page there
/// again. Nothing that they began is lost by it.
#[test]
fn a_window_that_is_closed_meanwhile_comes_back() {
    let mut app = new(false);
    app.adds(CAROL);
    let request = app.page_opened();
    app.did();
    app.dismisses();
    assert!(!app.did().contains(&"quit".to_owned()));
    let note = &app.shown["page"]["adding"]["note"]["waits"]["passkey"];
    assert_eq!(*note, json!({"opened": {}}));
    app.signs_as(&FakeLog::new(1), &request);
    act(&mut app, "add_computer");
    assert_eq!(app.keeps(), [("carol.example".to_owned(), true)]);

    // One that nothing goes on behind is closed as any first page is.
    let mut app = new(false);
    app.adds(CAROL);
    let (address, now) = (app.pages.pop().unwrap(), app.now());
    let acts = app.homes.not_returned(&address, now);
    app.done(acts);
    app.did();
    app.dismisses();
    assert!(app.did().contains(&"quit".to_owned()));
    assert!(!app.homes.sign_in.is_arriving() && app.homes.homes.is_empty());
    assert_eq!(app.holder.holds(), Holds::Nothing);
}

/// A computer that is locked meanwhile has lost nothing, and says nothing to anybody
/// until it is open again.
#[test]
fn a_lock_takes_nothing_from_whoever_comes_first() {
    for has_passkeys in [false, true] {
        let mut app = new(has_passkeys);
        app.adds(CAROL);
        let enters = |app: &mut App, state: DeviceState| {
            app.watch.enter(state);
            let now = app.now();
            let acts = app.homes.device(state, now);
            app.done(acts);
        };
        enters(&mut app, DeviceState::Locked);
        let log = FakeLog::new(1);
        if has_passkeys {
            app.gives(&log);
            app.reads_log(&log);
        } else {
            let request = app.page_opened();
            app.signs_as(&log, &request);
        }
        assert!(!app.carol().heard.contains(&"let_in_answer".to_owned()));
        enters(&mut app, DeviceState::Unlocked);
        if !has_passkeys {
            act(&mut app, "add_computer");
        }
        app.pass(10_000);
        assert!(app.homes.is_signed_in());
        assert_eq!(app.keeps(), [("carol.example".to_owned(), true)]);
    }
}

/// What they are asked at last is no errand of theirs in a browser: whoever closes it
/// has not added this computer, and the program ends as by any first page.
#[test]
fn whoever_closes_what_asks_whose_it_is_has_added_nothing() {
    let mut app = new(false);
    app.adds(CAROL);
    let request = app.page_opened();
    app.signs_as(&FakeLog::new(1), &request);
    app.did();
    app.dismisses();
    assert!(app.did().contains(&"quit".to_owned()));
    assert!(is_nowhere(&app) && !app.homes.is_signed_in());
    assert_eq!(app.holder.holds(), Holds::Nothing);
}

/// A link that is pressed while they are away for another home waits behind that one,
/// and stands in the field once they are in.
#[test]
fn a_link_that_is_pressed_meanwhile_waits_for_the_first() {
    let mut app = new(false);
    app.adds(CAROL);
    let request = app.page_opened();
    app.comes_back(LINK);
    assert!(app.shown["page"].get("offered").is_none());
    assert_eq!(app.shown["page"]["adding"]["home"], CAROL);
    app.signs_as(&FakeLog::new(1), &request);
    act(&mut app, "add_computer");
    assert_eq!(app.keeps(), [("carol.example".to_owned(), true)]);
    assert_eq!(app.shown["page"]["offered"], LINK);

    // So it does where they are back, and are asked whose that is.
    let mut app = new(false);
    app.adds(CAROL);
    let request = app.page_opened();
    app.signs_as(&FakeLog::new(1), &request);
    app.comes_back(LINK);
    assert!(app.shown["page"].get("offered").is_none());
    assert!(app.shown["page"].get("computer").is_some());
    act(&mut app, "add_computer");
    assert_eq!(app.keeps(), [("carol.example".to_owned(), true)]);
    assert_eq!(app.shown["page"]["offered"], LINK);

    // And where the system's window is open for it, or had no passkey and they say where
    // theirs is.
    for is_asked_where in [false, true] {
        let mut app = new(true);
        app.adds(CAROL);
        if is_asked_where {
            let (ask, now) = (app.asked.take().unwrap(), app.now());
            let acts = app.homes.given(&ask.challenge, Err(Ungiven::Nothing), now);
            app.done(acts);
        }
        let before = app.shown["page"].clone();
        app.comes_back(LINK);
        assert_eq!(app.shown["page"], before);
        if is_asked_where {
            assert_eq!(before["elsewhere"], true);
            act(&mut app, "phone");
        }
        let log = FakeLog::new(1);
        app.gives(&log);
        app.reads_log(&log);
        assert_eq!(app.keeps(), [("carol.example".to_owned(), true)]);
        assert_eq!(app.shown["page"]["offered"], LINK);
    }

    // Where they are asked nothing it takes the place of what stood there.
    let mut app = new(true);
    app.doors.get_mut(CAROL).unwrap().is_mute = true;
    app.adds(CAROL);
    app.comes_back(LINK);
    assert_eq!(app.shown["page"]["offered"], LINK);
    assert!(app.shown["page"].get("adding").is_none());
    assert!(app.homes.homes.is_empty());
}

/// Whoever has no CYFR yet says who they are without one. The key that was made for
/// the home that they gave before is nobody's then.
#[test]
fn whoever_has_no_home_yet_signs_in_without_one() {
    for has_given_one in [false, true] {
        let mut app = new(false);
        if has_given_one {
            app.adds(CAROL);
            app.pages.clear();
        }
        let before = has_given_one.then(|| app.holder.key());
        act(&mut app, "sign_in");
        assert_eq!(app.shown["page"]["step"], "waiting");
        assert!(app.homes.homes.is_empty());
        let (id, log) = (app.homes.sign_in.attempt().unwrap(), FakeLog::new(1));
        app.comes_back(&adding::link_of(&id, &log));
        app.reads_log(&log);
        assert!(app.homes.is_signed_in());
        assert_eq!(app.shown["page"]["account"]["name"], "alice");
        assert_eq!(app.shown["page"].get("first"), None);
        assert_ne!(Some(app.holder.key()), before);
        assert!(app.keeps().is_empty());
    }
    // A try that failed is made again without the question.
    let mut app = new(false);
    act(&mut app, "sign_in");
    app.pass(ATTEMPT_MS);
    assert_eq!(app.shown["page"]["why"], "expired");
    app.submits(&json!({"page": "sign_in", "act": {"start": {}}}));
    assert_eq!(app.shown["page"]["step"], "waiting");
}

/// The home says no, or the signature does not hold: they are signed in by the home's
/// question alone where it held, and what the home says stands in its row.
#[test]
fn a_home_that_does_not_take_it_leaves_them_signed_in() {
    let mut app = new(true);
    app.adds(CAROL);
    app.carol().confirms = None;
    let log = FakeLog::new(1);
    app.gives(&log);
    app.reads_log(&log);
    app.hangs_up("carol", Close::Unproven);
    assert!(app.homes.is_signed_in());
    assert_eq!(app.keeps(), [("carol.example".to_owned(), false)]);
    let note = &app.row_of(CAROL)["note"]["waits"]["passkey"];
    assert_eq!(*note, json!({"refused": {"says": TOO_LATE}}));

    let mut app = new(true);
    app.adds(CAROL);
    let mut log = FakeLog::new(1);
    log.loses_passkey();
    app.gives(&log);
    app.reads_log(&log);
    assert!(is_nowhere(&app) && !app.homes.is_signed_in());
    let note = &app.shown["page"]["adding"]["note"]["waits"]["passkey"];
    assert_eq!(*note, json!({"failed": {"why": "unknown_passkey"}}));
}

/// The system's window goes wrong, here or for their phone. Nobody is asked where their
/// passkey is, which may be here, and no browser opens: they are told at the home that they
/// gave, and press once more.
#[test]
fn a_window_that_went_wrong_leaves_them_at_the_first_home() {
    for on_their_phone in [false, true] {
        let mut app = new(true);
        app.adds(CAROL);
        let comes_to = |app: &mut App, why| {
            let (ask, now) = (app.asked.take().unwrap(), app.now());
            let acts = app.homes.given(&ask.challenge, Err(why), now);
            app.done(acts);
        };
        if on_their_phone {
            comes_to(&mut app, Ungiven::Nothing);
            act(&mut app, "phone");
        }
        comes_to(&mut app, Ungiven::Failed);
        assert!(is_nowhere(&app) && app.pages.is_empty());
        let page = &app.shown["page"];
        assert_eq!(page.get("elsewhere"), None);
        let note = &page["adding"]["note"]["waits"]["passkey"];
        assert_eq!(*note, json!({"failed": {"why": "window_failed"}}));
        let again = json!({"confirm": {"home": CAROL}});
        app.submits(&json!({"page": "homes", "act": again}));
        let log = FakeLog::new(1);
        app.gives(&log);
        app.reads_log(&log);
        assert_eq!(app.keeps(), [("carol.example".to_owned(), true)]);
    }
}

/// The program ends before they said who they are: nothing of it is there at the next
/// start, and its key goes as soon as what keeps it is open.
#[test]
fn a_start_after_that_knows_nobody() {
    for is_locked in [false, true] {
        let mut app = new(false);
        app.adds(CAROL);
        assert_eq!(app.holder.holds(), Holds::Own);
        app.holder.lock(is_locked);
        app.starts_again();
        assert_eq!(app.holder.holds(), Holds::Nothing);
        assert_eq!(app.holder.left(), usize::from(is_locked));
        assert_eq!(app.shown["page"]["step"], "start");
        assert!(app.homes.homes.is_empty());
        app.holder.lock(false);
        app.starts_again();
        assert_eq!(app.holder.left(), 0);
    }
}

/// A private link leads to a home as an address does. What is kept of it is the tunnel
/// key that it was gone by first.
#[test]
fn a_private_link_is_given_first_too() {
    let mut by_a_link = App::asks_to_add_by_a_link(Lets::Wait);
    let door = by_a_link.doors.remove(LINKED).unwrap();
    let mut app = new(true);
    app.doors.insert(LINKED.to_owned(), door);
    app.adds(LINK);
    app.is_led(Ok(()));
    let confirms = &app.shown["page"]["confirms"];
    assert_eq!(
        (&confirms["name"], &confirms["by_link"]),
        (&json!("CYFR"), &json!(true))
    );
    let log = FakeLog::new(1);
    app.gives(&log);
    app.reads_log(&log);
    assert_eq!(app.keeps(), [("CYFR".to_owned(), true)]);
    assert!(app.kept_by(LINKED).is_some());
}

// ----- A computer that several people share.

impl App {
    /// Alice's home behind the link let this device in, and is shown.
    fn is_in_by_a_link() -> Self {
        let mut app = Self::asks_to_add_by_a_link(Lets::In);
        app.homes.kept.account = app.homes.sign_in.account().cloned();
        app.adds(LINK);
        app.is_led(Ok(()));
        assert_eq!(app.goes_on(), LINKED);
        app.did();
        app
    }

    fn signs_out_and_in(&mut self, log: &FakeLog, handle: &str) {
        let now = self.now();
        let acts = self.homes.sign_out(now);
        self.done(acts);
        self.signs_in(log, handle);
    }

    fn note(&self) -> Json {
        self.row_of(LINKED).get("note").cloned().unwrap_or_default()
    }
}

/// Each has their own key and their own homes there. Whoever comes back after somebody
/// else finds theirs, by the same link and the same tunnel key, and lets the new key in
/// once at each.
#[test]
fn each_person_has_their_own_homes_and_key() {
    let mut app = App::is_in_by_a_link();
    let (by, before, key) = (app.kept_by(LINKED).unwrap(), app.keeps(), app.holder.key());
    app.through.clear();
    app.signs_out_and_in(&FakeLog::new(2), "bob");
    assert!(app.homes.homes.is_empty() && app.through.is_empty());
    let page = app.shown["page"].to_string();
    assert!(
        !page.contains("localhost") && !page.contains("CYFR"),
        "{page}"
    );
    assert_ne!(app.holder.key(), key);
    assert_eq!(
        (app.kept_by(LINKED), app.keeps()),
        (Some(by.clone()), before)
    );

    app.doors.get_mut(LINKED).unwrap().lets = Lets::Wait;
    let log = FakeLog::new(1);
    app.signs_out_and_in(&log, "alice");
    app.submits(&json!({"page": "homes", "act": {"show": {"home": LINKED}}}));
    assert_eq!(
        app.through.first().unwrap().1,
        by,
        "by the key it had there"
    );
    let waits = |app: &App| {
        let says = "Confirm with your passkey, on this device, to let it in.";
        json!({"waits": {"says": says, "code": shown_code(&app.holder.key().kid())}})
    };
    assert_eq!(app.note(), waits(&app));
    app.starts_again();
    assert_eq!(app.note(), waits(&app), "until it is in");
    app.lets_in(LINKED, &log);
    assert_eq!(app.note(), Json::Null);
    let (at, key) = (Home::parse(LINKED).unwrap(), app.holder.key().kid());
    assert!(app.homes.kept.is_in(&log.account(), &at, Some(key)));
}

/// A home that no address leads to may be off, or know this computer's new key not yet:
/// both are said to be possible.
#[test]
fn a_silent_home_that_has_not_let_this_key_in_may_not_know_it() {
    let mut app = App::is_in_by_a_link();
    app.signs_out_and_in(&FakeLog::new(2), "bob");
    app.doors.get_mut(LINKED).unwrap().is_away = true;
    app.signs_out_and_in(&FakeLog::new(1), "alice");
    app.submits(&json!({"page": "homes", "act": {"show": {"home": LINKED}}}));
    for _ in 0..40 {
        app.pass(1_000);
    }
    assert_eq!(app.note(), json!({"unplaced": {}}));
}
