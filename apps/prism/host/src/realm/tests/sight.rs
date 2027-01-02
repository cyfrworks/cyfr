// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The app that goes on once its person closed its window: what they are told
//! first, what waits for them, and when it ends after all.

use super::*;
use crate::realm::leaving::READS_MS;
use crate::realm::sight::Closes;
use crate::system::page::Seen;

impl App {
    /// Its person closes the application's window. Whether that goes, or none
    /// where the program ends.
    fn closes_it(&mut self, seen: Seen) -> Option<bool> {
        let now = self.now();
        let is_own = !matches!(self.homes.main, Main::Shown(_));
        let instance = self.homes.surface.instance();
        let (closes, acts) = self.homes.closes(is_own, seen, now);
        self.done(acts);
        match closes {
            Closes::Ends => None,
            Closes::Held => Some(false),
            Closes::Unseen => Some(true),
            Closes::Closed => {
                assert!(is_own);
                let now = self.now();
                let acts = self.homes.system_gone(instance.unwrap(), now);
                self.done(acts);
                Some(true)
            }
        }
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
        self.homes.kept.told_stays = Some(Seen::Dock);
        assert_eq!(self.closes_it(Seen::Dock), Some(true));
        assert_eq!(self.did(), ["hide"]);
    }

    /// What shows that the app runs is asked where it is.
    fn is_seen(&mut self, seen: Seen) -> Vec<String> {
        let now = self.now();
        let acts = self.homes.is_seen(seen, now);
        self.done(acts);
        self.did()
    }

    fn says_so(&self) -> bool {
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
        // Where nothing shows it they have to want that.
        app.homes.kept.stays = (seen == Seen::Nowhere).then_some(true);
        assert_eq!(app.closes_it(seen), Some(false));
        assert_eq!(app.shown["page"], json!({"page": "stays", "seen": name}));
        assert!(app.did().is_empty(), "the window stays for it");
        app.closes();
        assert_eq!(app.did(), ["hide"]);
        assert!(!app.homes.surface.is_there());
        assert_eq!(app.kept.as_ref().unwrap().told_stays, Some(seen));

        assert_eq!(app.opens_it(), ["show"]);
        assert_eq!(app.closes_it(seen), Some(true));
        assert_eq!(app.did(), ["hide"]);
    }
    // By the close of the window that it stands in, or of the application's once
    // more.
    let mut app = App::live();
    app.closes_it(Seen::Dock);
    assert!(app.closes_the_window());
    assert_eq!(app.did(), ["hide"]);
    let mut app = App::live();
    app.closes_it(Seen::Dock);
    assert_eq!(app.closes_it(Seen::Dock), Some(true));
    assert_eq!(app.did(), ["hide"]);
}

/// Whoever wants no app that goes on quits there, and is asked first about what
/// is not sent. They have not taken it that it goes on, and are told again.
#[test]
fn whoever_is_told_may_quit_there() {
    let mut app = App::live();
    app.closes_it(Seen::Dock);
    app.submits(&json!({"page": "stays"}));
    assert_eq!(app.did(), ["quit"]);
    assert_eq!(app.homes.kept.told_stays, None);

    let mut app = App::live();
    app.writes("half a");
    app.closes_it(Seen::Dock);
    assert!(app.says_so(), "nothing is lost by the close");
    app.submits(&json!({"page": "stays"}));
    assert!(app.did().is_empty());
    assert_eq!(app.shown["page"]["page"], "unsent");
    app.closes();
    assert_eq!(app.closes_it(Seen::Dock), Some(false));
    assert!(app.says_so());
}

/// It goes on for what it can tell. With nobody to tell it of, where its person
/// wants none, and where nobody would know of it, the program ends as it is closed.
#[test]
fn closing_ends_what_has_nothing_to_tell() {
    for mut app in [App::signed_out(), App::homeless()] {
        assert_eq!(app.closes_it(Seen::Dock), None);
    }
    // One that has not let this device in yet tells it nothing.
    let mut app = App::homeless();
    app.homes
        .enroll(origin("carol"), Places::default(), "carol", None)
        .unwrap();
    assert_eq!(app.closes_it(Seen::Dock), None);

    let mut app = App::live();
    app.is_seen(Seen::Dock);
    assert!(app.homes.what_waits().stays);
    app.turns_staying();
    let waits = app.homes.what_waits();
    assert!(!waits.stays && !waits.has_picture);
    assert_eq!(app.kept.as_ref().unwrap().stays, Some(false));
    assert_eq!(app.closes_it(Seen::Dock), None);
    app.turns_staying();
    assert_eq!(app.closes_it(Seen::Dock), Some(false));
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
    assert_eq!(app.closes_it(Seen::Dock), Some(false));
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
    app.homes.kept.told_stays = Some(Seen::Panel);
    let now = app.now();
    app.homes.main = Main::None;
    let acts = app.homes.open_switcher(now);
    app.done(acts);
    assert_eq!(app.closes_it(Seen::Panel), Some(true));
    assert_eq!(app.did(), ["hide"]);
    assert!(!app.homes.surface.is_there());
    assert_eq!(app.opens_it(), ["show"]);
    assert_eq!(app.shown["page"]["page"], "homes");
}

/// Whoever took the page over has nothing opened while its window is closed: no
/// page of the host's, no window for a file, and nothing on the clipboard.
#[test]
fn a_page_out_of_sight_has_nothing_opened() {
    let mut app = App::live();
    app.goes_unseen();
    app.called.clear();
    app.told();
    let acts = [
        json!({"act": "security"}),
        json!({"act": "secret_form"}),
        json!({"act": "homes"}),
        json!({"act": "cards"}),
        json!({"act": "copy", "arg": "a"}),
        json!({"act": "open_link", "arg": "https://a.example/"}),
        json!({"act": "pick", "arg": {"accept": [], "many": false}}),
        json!({"act": "download", "arg": {"kind": "file", "path": "/a.md"}}),
    ];
    for (id, mut act) in (1..).zip(acts) {
        act["t"] = "host".into();
        act["id"] = id.into();
        app.app(&act);
        assert_eq!(refusals(&mut app), ["not_granted"], "{act}");
        assert!(app.did().is_empty() && app.called.is_empty(), "{act}");
        assert!(!app.homes.surface.is_there(), "{act}");
    }
    // Once its person is back it may ask again.
    app.opens_it();
    app.app(&json!({"t": "host", "id": 20, "act": "security"}));
    assert!(app.homes.surface.is_open());
}

/// Where the picture goes by which they know that it runs, the window comes back:
/// after a while, since a panel may only be started anew.
#[test]
fn the_window_comes_back_once_the_app_is_seen_nowhere() {
    let unseen = |seen| {
        let mut app = App::live();
        app.homes.kept.stays = Some(true);
        app.homes.kept.told_stays = Some(seen);
        assert_eq!(app.closes_it(seen), Some(true));
        app.did();
        app
    };
    let seen = Seen::Nowhere;
    for told in [Seen::Panel, Seen::Clock] {
        let mut app = unseen(told);
        assert!(app.is_seen(told).is_empty());
        app.pass(60_000);
        assert!(app.is_seen(seen).is_empty());
        app.pass(9_000);
        assert!(app.is_seen(seen).is_empty());
        // It is there again, and goes once more.
        assert!(app.is_seen(told).is_empty());
        app.pass(9_000);
        assert!(app.is_seen(seen).is_empty());
        app.pass(10_000);
        assert_eq!(app.is_seen(seen), ["show"]);
        assert!(app.is_seen(seen).is_empty());
    }
    // A desktop takes its panel away while it is locked.
    let mut app = unseen(Seen::Panel);
    app.is_seen(Seen::Nowhere);
    app.watch.set(DeviceState::Locked);
    let now = app.now();
    let acts = app.homes.device(DeviceState::Locked, now);
    app.done(acts);
    app.pass(60_000);
    assert!(app.is_seen(Seen::Nowhere).is_empty());
    // They were told that they see it nowhere, whatever panel comes and goes.
    let mut app = unseen(Seen::Nowhere);
    for seen in [Seen::Nowhere, Seen::Panel, Seen::Nowhere] {
        for _ in 0..2 {
            assert!(app.is_seen(seen).is_empty());
            app.pass(60_000);
        }
    }
}

/// The panel goes while they read that it shows the app: what they read counts, and
/// not where it is as they have.
#[test]
fn what_goes_as_they_read_of_it_has_the_window_come_back() {
    for closes in [App::closes, |app: &mut App| {
        assert_eq!(app.closes_it(Seen::Nowhere), Some(true));
    }] {
        let mut app = App::live();
        app.homes.kept.stays = Some(true);
        assert_eq!(app.closes_it(Seen::Panel), Some(false));
        app.is_seen(Seen::Nowhere);
        closes(&mut app);
        assert_eq!(app.did(), ["hide"]);
        assert_eq!(app.homes.kept.told_stays, Some(Seen::Panel));
        app.is_seen(Seen::Nowhere);
        app.pass(10_000);
        assert_eq!(app.is_seen(Seen::Nowhere), ["show"]);
        assert_eq!(app.closes_it(Seen::Nowhere), Some(false));
        assert!(app.says_so(), "they are told that nothing shows it");
    }
}

/// Where nothing shows that the app runs, closing its window ends it, and the menu
/// says so. Whoever wants it all the same turns it on, and is told that once.
#[test]
fn an_app_that_nothing_shows_goes_on_only_where_its_person_wants_that() {
    let mut app = App::live();
    app.is_seen(Seen::Nowhere);
    let waits = app.homes.what_waits();
    assert!(!waits.stays && waits.has_picture, "a panel may come yet");
    assert_eq!(app.closes_it(Seen::Nowhere), None);
    assert_eq!(app.did(), ["quit"]);
    app.turns_staying();
    assert!(app.homes.what_waits().stays);
    assert_eq!(app.closes_it(Seen::Nowhere), Some(false));
    assert_eq!(
        app.shown["page"],
        json!({"page": "stays", "seen": "nowhere"})
    );
    app.closes();
    assert_eq!(app.did(), ["hide"]);
    for seen in [Seen::Nowhere, Seen::Panel, Seen::Nowhere] {
        app.opens_it();
        assert_eq!(app.closes_it(seen), Some(true), "they know");
    }

    // Who was told of a panel is told once there is none.
    let mut app = App::live();
    app.goes_unseen();
    app.opens_it();
    assert_eq!(app.closes_it(Seen::Nowhere), None);
    app.homes.kept.stays = Some(true);
    assert_eq!(app.closes_it(Seen::Nowhere), Some(false));
    assert!(app.says_so());
}

/// Where the app does not go on without it, the window stays for what is not sent, and
/// the next close ends the app.
#[test]
fn a_close_that_ends_the_app_is_held_back_by_what_is_not_sent() {
    let mut app = App::live();
    app.writes("half a");
    assert_eq!(app.closes_it(Seen::Nowhere), Some(false));
    assert_eq!(app.shown["page"]["page"], "unsent");
    let now = app.now();
    app.homes.is_come(true, now);
    app.pass(READS_MS);
    assert_eq!(app.closes_it(Seen::Nowhere), None);
    assert_eq!(app.did(), ["quit"]);
}

/// What came behind the page that says that the app goes on, or stood there before
/// it, waits as the rest: no window of the host's stays, and they are called for a
/// card once more.
#[test]
fn no_window_stays_once_they_have_read_that_it_goes_on() {
    for closes in [App::closes, |app: &mut App| {
        assert_eq!(app.closes_it(Seen::Dock), Some(true));
    }] {
        let mut app = App::live();
        app.homes.attended(true);
        app.closes_it(Seen::Dock);
        app.card("bob", &line(7));
        app.called.clear();
        closes(&mut app);
        assert_eq!(app.did(), ["hide"]);
        assert!(!app.homes.surface.is_there());
        assert_eq!(app.called, [Some(Calls::Card)]);
        assert_eq!(app.opens_it(), ["show"]);
        assert_eq!(app.shown["showing"]["home"]["name"], "bob");
    }
    // The list of the homes was the only window there was.
    for closes in [App::closes, |app: &mut App| {
        assert_eq!(app.closes_it(Seen::Panel), Some(true));
    }] {
        let mut app = App::live();
        app.homes.main = Main::None;
        let now = app.now();
        let acts = app.homes.open_switcher(now);
        app.done(acts);
        assert_eq!(app.closes_it(Seen::Panel), Some(false));
        closes(&mut app);
        assert!(!app.homes.surface.is_there());
        app.opens_it();
        assert_eq!(app.shown["page"]["page"], "homes");
    }
}
