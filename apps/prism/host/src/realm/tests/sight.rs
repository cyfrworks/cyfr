// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The app that goes on once its person closed its window: what they are told
//! first, what waits for them, and when it ends after all.

use super::*;
use crate::realm::sight::Closes;
use crate::system::page::Seen;

impl App {
    /// Its person closes the application's window. Whether that goes, or none
    /// where the program ends.
    fn closes_it(&mut self, seen: Option<Seen>) -> Option<bool> {
        let now = self.now();
        let is_own = !matches!(self.homes.main, Main::Shown(_));
        let (acts, goes) = match self.homes.closes(is_own, seen, now) {
            Closes::Ends => return None,
            Closes::Unseen(acts) => (acts, true),
            Closes::Held(acts) => (acts, false),
        };
        self.done(acts);
        Some(goes)
    }

    fn opens_it(&mut self) -> Vec<String> {
        let now = self.now();
        let acts = self.homes.reopens(now);
        self.done(acts);
        self.did()
    }

    fn turns_staying(&mut self) {
        let now = self.now();
        let acts = self.homes.pressed(Entry::Stays, now);
        self.done(acts);
    }

    /// Out of sight, by somebody who knows that it goes on.
    fn goes_unseen(&mut self) {
        self.homes.kept.told_stays = true;
        assert_eq!(self.closes_it(Some(Seen::Dock)), Some(true));
        assert_eq!(self.did(), ["hide"]);
    }

    fn is_told(&self) -> bool {
        self.shown["page"]["page"] == "stays" && self.homes.surface.is_open()
    }
}

/// The first time a page says so, and where the app is seen. However they close
/// that, the window goes after it, and the next time at once.
#[test]
fn the_first_close_says_that_the_app_goes_on() {
    for (seen, name) in [
        (Seen::Dock, "dock"),
        (Seen::Clock, "clock"),
        (Seen::Panel, "panel"),
        (Seen::Nowhere, "nowhere"),
    ] {
        let mut app = App::live();
        assert_eq!(app.closes_it(Some(seen)), Some(false));
        assert_eq!(app.shown["page"], json!({"page": "stays", "seen": name}));
        assert!(app.did().is_empty(), "the window stays for it");
        app.closes();
        assert_eq!(app.did(), ["hide"]);
        assert!(!app.homes.surface.is_there());
        assert!(app.kept.as_ref().unwrap().told_stays);

        assert_eq!(app.opens_it(), ["show"]);
        assert_eq!(app.closes_it(Some(seen)), Some(true));
        assert_eq!(app.did(), ["hide"]);
    }
    // By the close of the window that it stands in, or of the application's once
    // more.
    let mut app = App::live();
    app.closes_it(Some(Seen::Dock));
    assert!(app.closes_the_window());
    assert_eq!(app.did(), ["hide"]);
    let mut app = App::live();
    app.closes_it(Some(Seen::Dock));
    assert_eq!(app.closes_it(Some(Seen::Dock)), Some(true));
    assert_eq!(app.did(), ["hide"]);
}

/// Whoever wants no app that goes on quits there, and is asked first about what
/// is not sent.
#[test]
fn whoever_is_told_may_quit_there() {
    let mut app = App::live();
    app.closes_it(Some(Seen::Dock));
    app.submits(&json!({"page": "stays"}));
    assert_eq!(app.did(), ["quit"]);

    let mut app = App::live();
    app.writes("half a");
    app.closes_it(Some(Seen::Dock));
    assert!(app.is_told(), "nothing is lost by the close");
    app.submits(&json!({"page": "stays"}));
    assert!(app.did().is_empty());
    assert_eq!(app.shown["page"]["page"], "unsent");
}

/// It goes on for what it can tell. With nobody to tell it of, where its person
/// wants none, and where nobody would know of it, the program ends as it is closed.
#[test]
fn closing_ends_what_has_nothing_to_tell() {
    for mut app in [App::signed_out(), App::homeless()] {
        assert_eq!(app.closes_it(Some(Seen::Dock)), None);
    }
    // One that has not let this device in yet tells it nothing.
    let mut app = App::homeless();
    app.homes
        .enroll(origin("carol"), None, "carol", None)
        .unwrap();
    assert_eq!(app.closes_it(Some(Seen::Dock)), None);

    let mut app = App::live();
    assert_eq!(app.closes_it(None), None);
    assert!(app.homes.what_waits().stays);
    app.turns_staying();
    assert!(!app.homes.what_waits().stays);
    assert!(app.kept.as_ref().unwrap().ends);
    assert_eq!(app.closes_it(Some(Seen::Dock)), None);
    app.turns_staying();
    assert_eq!(app.closes_it(Some(Seen::Dock)), Some(false));
}

/// What asks of its person makes no window, and they are called for it all the
/// same. It stands there once they open the app.
#[test]
fn a_card_waits_for_its_person_to_open_the_app() {
    let mut app = App::live();
    app.goes_unseen();
    app.called.clear();
    app.card("bob", &line(7));
    assert_eq!(app.called, [Some(Calls::Card)]);
    app.pass(5_000);
    assert_eq!(app.windows, [0, 0]);
    assert_eq!(app.opens_it(), ["show"]);
    assert_eq!(app.windows, [1, 0]);
    assert_eq!(app.shown["showing"]["home"]["name"], "bob");
    // While it asks, the application's window does not go from under it.
    assert_eq!(app.closes_it(Some(Seen::Dock)), Some(false));
    assert!(app.did().is_empty() && app.homes.surface.is_open());
}

/// What is not sent is there still, and nobody is asked about it for a close.
/// Whoever quits meanwhile is, where they see it.
#[test]
fn what_is_not_sent_is_asked_about_as_they_quit_and_not_before() {
    let mut app = App::live();
    app.writes("half a");
    app.goes_unseen();
    assert!(app.homes.is_unsent());
    assert_eq!(app.quits(), ["show"]);
    assert_eq!(app.shown["page"]["page"], "unsent");

    let mut app = App::live();
    app.goes_unseen();
    assert_eq!(app.quits(), ["quit"]);
}

/// Somebody writes while the window is closed, in the very thread that was open
/// there: their person is told, and a press leads there.
#[test]
fn a_notice_comes_while_the_window_is_closed_and_a_press_opens_it() {
    let mut app = App::elsewhere();
    app.goes_unseen();
    app.mira_writes("bob", 7);
    assert_eq!(app.notices.len(), 1);
    app.presses_notice("bob");
    let did = app.did();
    assert_eq!(did[0], "show", "{did:?}");
    assert!(app.notices.is_empty());
}

/// The program's own menu is there on a Mac though no window is: what an entry
/// leads to is seen, and a tick is set where nobody sees more.
#[test]
fn an_entry_of_the_menu_opens_the_app_for_what_it_leads_to() {
    for entry in [Entry::Homes, Entry::Security, Entry::SignOut] {
        let mut app = App::live();
        app.goes_unseen();
        let now = app.now();
        let acts = app.homes.pressed(entry, now);
        app.done(acts);
        assert_eq!(app.did()[0], "show", "{entry:?}");
        assert!(app.homes.surface.is_there(), "{entry:?}");
    }
    let mut app = App::live();
    app.goes_unseen();
    app.turns_staying();
    app.turns_staying();
    assert!(app.did().is_empty());
}

/// A device that locks and comes back shows nothing by itself, and whoever is
/// signed out meanwhile is asked to sign in as they open the app.
#[test]
fn nothing_comes_into_sight_by_itself() {
    let mut app = App::live();
    app.goes_unseen();
    for state in [DeviceState::Locked, DeviceState::Unlocked] {
        app.watch.set(state);
        let now = app.now();
        let acts = app.homes.device(state, now);
        app.done(acts);
    }
    app.pass(60_000);
    let now = app.now();
    let acts = app.homes.sign_out(now);
    app.done(acts);
    assert_eq!(app.windows, [0, 0]);
    assert!(!app.did().contains(&"quit".to_owned()));
    assert_eq!(app.called.last(), Some(&Some(Calls::SignedOut)));
    assert_eq!(app.opens_it(), ["show"]);
    assert_eq!(app.shown["page"]["page"], "sign_in");
}

/// The list of the homes is the last window there is where the application was
/// given up. Closed, it goes, and the app goes on.
#[test]
fn the_last_window_of_the_hosts_own_goes_like_the_applications() {
    let mut app = App::live();
    app.homes.kept.told_stays = true;
    let (at, now) = (app.homes.generation, app.now());
    app.homes.main = Main::None;
    let acts = app.homes.open_switcher(now);
    app.done(acts);
    assert_eq!(app.closes_it(Some(Seen::Panel)), Some(true));
    assert_eq!(app.did(), ["hide"]);
    assert!(app.closes_the_window());
    assert!(app.did().is_empty(), "{at}");
    assert_eq!(app.opens_it(), ["show"]);
    assert_eq!(app.shown["page"]["page"], "homes");
}
