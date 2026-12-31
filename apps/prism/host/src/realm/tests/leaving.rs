// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What its person wrote and did not send, as they quit or sign out.

use super::*;

impl App {
    /// The person writes `words` in a thread of the home that is shown.
    fn writes(&mut self, words: &str) {
        self.app(&json!({"t": "draft", "draft": words}));
        self.did();
    }

    fn quits(&mut self) -> Vec<String> {
        let now = self.now();
        let acts = self.homes.quits(now);
        self.done(acts);
        self.did()
    }

    fn signs_out(&mut self) -> Vec<String> {
        let now = self.now();
        let acts = self.homes.pressed(Entry::SignOut, now);
        self.done(acts);
        self.did()
    }

    fn unsent(&self) -> &Json {
        &self.shown["page"]
    }
}

fn says(leaving: &str, homes: &[&str]) -> Json {
    json!({"page": "unsent", "leaving": leaving, "homes": homes})
}

#[test]
fn whoever_quits_with_something_not_sent_is_told_first_and_leaves_at_the_next_press() {
    // With nothing written, or nothing any more, they quit.
    let mut app = App::live();
    assert_eq!(app.quits(), ["quit"]);
    let mut app = App::live();
    app.writes("half a");
    app.writes("");
    assert!(!app.homes.is_unsent());
    assert_eq!(app.quits(), ["quit"]);

    let mut app = App::live();
    app.writes("half a");
    assert!(app.homes.is_unsent());
    assert!(app.quits().is_empty());
    assert_eq!(*app.unsent(), says("quit", &["alice"]));
    // Presses that are meant as one leave them the time to read it.
    assert!(app.quits().is_empty());
    app.pass(GUARD_MS - 1);
    assert!(app.quits().is_empty());
    app.pass(1);
    assert_eq!(app.quits(), ["quit"]);

    // Or they say so there.
    let mut app = App::live();
    app.writes("half a");
    app.quits();
    app.submits(&json!({"page": "unsent"}));
    assert_eq!(app.did(), ["quit"]);
}

#[test]
fn whoever_stays_has_what_they_wrote_and_is_told_again_the_next_time() {
    let mut app = App::live();
    app.writes("half a");
    for _ in 0..2 {
        assert!(app.quits().is_empty());
        assert_eq!(*app.unsent(), says("quit", &["alice"]));
        app.closes();
        assert!(app.did().is_empty() && !app.homes.surface.is_open());
        app.shown = Json::Null;
        app.pass(60_000);
    }
    // It is of whichever home, also of one that is not shown.
    app.shows("bob");
    app.did();
    app.quits();
    assert_eq!(*app.unsent(), says("quit", &["alice"]));
    app.closes();
    app.writes("to bob");
    app.quits();
    assert_eq!(*app.unsent(), says("quit", &["alice", "bob"]));
}

#[test]
fn whoever_signs_out_is_told_the_same() {
    let signed_out = |app: &mut App, did: &[String]| {
        assert!(did.iter().any(|it| it.starts_with("destroy")), "{did:?}");
        assert!(!app.homes.is_signed_in() && !app.homes.is_unsent());
        assert_eq!(app.shown["page"]["page"], "sign_in");
    };
    let mut app = App::live();
    let did = app.signs_out();
    signed_out(&mut app, &did);

    let mut app = App::live();
    app.writes("half a");
    assert!(app.signs_out().is_empty());
    assert_eq!(*app.unsent(), says("sign_out", &["alice"]));
    app.pass(GUARD_MS);
    let did = app.signs_out();
    signed_out(&mut app, &did);

    // From the list of the homes, which is there again where they stay.
    let mut app = App::live();
    app.writes("half a");
    for stays in [true, false] {
        if stays {
            app.app(&host(1, "homes"));
        }
        app.submits(&json!({"page": "homes", "act": {"sign_out": {}}}));
        assert_eq!(*app.unsent(), says("sign_out", &["alice"]));
        assert!(app.homes.is_signed_in());
        app.did();
        if stays {
            app.closes();
            assert_eq!(app.shown["page"]["page"], "homes");
        } else {
            app.submits(&json!({"page": "unsent"}));
            let did = app.did();
            signed_out(&mut app, &did);
        }
    }

    // That they were told of the one is no word of the other.
    let mut app = App::live();
    app.writes("half a");
    app.quits();
    app.pass(GUARD_MS);
    assert!(app.signs_out().is_empty());
    assert_eq!(*app.unsent(), says("sign_out", &["alice"]));
    app.pass(GUARD_MS);
    assert!(app.quits().is_empty());
    assert_eq!(*app.unsent(), says("quit", &["alice"]));
}

/// What stands there is there again after it. A form's document has what is
/// typed in it, so that stands, and says it itself.
#[test]
fn it_is_said_before_whatever_stands_there() {
    let mut app = App::live();
    app.writes("half a");
    app.card("alice", &line(1));
    assert_eq!(app.shown["card"]["title"], "Send a request");
    assert!(app.quits().is_empty());
    assert_eq!(*app.unsent(), says("quit", &["alice"]));
    app.closes();
    assert_eq!(app.shown["card"]["title"], "Send a request");

    let mut app = App::live();
    app.writes("half a");
    opens(&mut app, "secret_form");
    app.did();
    let form = app.shown.clone();
    assert_eq!(app.quits(), ["say \"unsent\""]);
    assert_eq!(app.shown, form, "with all that is typed in it");
    app.pass(GUARD_MS - 1);
    assert!(app.quits().is_empty());
    // Whoever goes on with the form is told once more, later.
    app.pass(10_000);
    assert_eq!(app.quits(), ["say \"unsent\""]);
    app.pass(GUARD_MS);
    assert_eq!(app.quits(), ["quit"]);
}

/// Nobody is kept by a window that does not come.
#[test]
fn a_program_that_cannot_say_it_is_left() {
    let quits = |app: &mut App| {
        let now = app.now();
        app.homes.quits(now)
    };
    let is_quit = |acts: &[Act]| matches!(acts, [Act::Quit { failed: false }]);
    let mut app = App::live();
    app.writes("half a");
    // Its window is asked for, and nothing is heard of it.
    let asked = quits(&mut app);
    assert!(matches!(asked[..], [Act::CreateSystem { .. }]), "{asked:?}");
    app.clock.pass(2_999);
    assert!(quits(&mut app).is_empty());
    app.clock.pass(1);
    assert!(
        quits(&mut app)
            .iter()
            .any(|it| matches!(it, Act::Quit { failed: false }))
    );

    // Or it cannot be made, however often that is tried.
    let mut app = App::live();
    app.writes("half a");
    let mut asked = quits(&mut app);
    while !app.homes.surface.is_unmade() {
        let made = asked.iter().find_map(|act| match act {
            Act::CreateSystem { instance } => Some(*instance),
            _ => None,
        });
        if let Some(instance) = made {
            let now = app.now();
            app.homes.system_failed(instance, now);
        }
        app.clock.pass(1_000);
        let now = app.now();
        asked = app.homes.tick(now);
    }
    assert!(is_quit(&quits(&mut app)));
}
