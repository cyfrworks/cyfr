// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whoever signs gets what they signed for, or is told that they do not,
//! whatever ended between: the session, the application's page, or the way
//! the answer comes by.

use super::*;

/// How long a card waits at a home, and how long a signature is good for.
const WAITS_MS: Millis = 300_000;
const USE_MS: Millis = 120_000;

/// How far a home gets with what it is sent.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Way {
    Whole,
    /// What it is sent never comes there.
    Cut,
    /// It does what it is sent, and nobody hears its answer.
    Mute,
}

/// Alice's home, which asks for a signature as a real one does (`sanctum`,
/// `a_call_is_signed_for_in_one_session_and_made_again_in_the_next`). A card
/// is of a person and of one very call, and of no session. A call that names
/// its card is done once that was signed, once under its key, and any other is
/// answered with the card that waits for it.
struct Signing {
    way: Way,
    cards: Vec<Waits>,
    /// What was done, by the key it was asked under.
    done: Vec<Json>,
    /// The readings of its cards that were shown them.
    shown: Vec<Json>,
    /// What it answers what was signed for with.
    answer: Json,
}

struct Waits {
    of: [Json; 2],
    until: Millis,
    signed: Option<Millis>,
    is_spent: bool,
}

impl Signing {
    fn new() -> Self {
        Self {
            way: Way::Whole,
            cards: Vec::new(),
            done: Vec::new(),
            shown: Vec::new(),
            answer: json!({"ok": {"stored": {}}}),
        }
    }

    fn nth_of(card: &Json) -> usize {
        let is_it = |nth: &u8| *card == card_id(*nth).to_string();
        usize::from((1..=9).find(is_it).expect("a card of this home")) - 1
    }

    /// Takes everything the app sent, until there is nothing more.
    fn serves(&mut self, app: &mut App) {
        loop {
            let now = app.now().wall;
            let sub = app.sent["alice"].iter().rfind(|it| it["stream"] == CARDS);
            if let Some(id) = sub.map(|it| it["id"].clone())
                && self.way == Way::Whole
                && !self.shown.contains(&id)
            {
                self.shown.push(id);
                let waits = |it: &Waits| it.signed.is_none() && now < it.until;
                for nth in 1..=self.cards.len() {
                    if waits(&self.cards[nth - 1]) {
                        self.shows(app, nth);
                    }
                }
            }
            let sent = app.sent.get_mut("alice").unwrap();
            let Some(at) = sent.iter().position(|it| it["t"] == "call") else {
                return;
            };
            let call = sent.remove(at).unwrap();
            if self.way == Way::Cut {
                continue;
            }
            let before = self.cards.len();
            let mut ret = json!({"t": "ret", "id": call["id"]});
            for (member, value) in self.answers(&call, now).as_object().unwrap() {
                ret[member] = value.clone();
            }
            if self.way == Way::Whole {
                app.says("alice", &ret);
                for nth in before + 1..=self.cards.len() {
                    self.shows(app, nth);
                }
            }
        }
    }

    fn shows(&self, app: &mut App, nth: usize) {
        let mut card = confirmation("alice", u8::try_from(nth).unwrap());
        card["deadline"] = self.cards[nth - 1].until.into();
        app.card("alice", &card);
    }

    fn answers(&mut self, call: &Json, now: Millis) -> Json {
        if call["op"] == "system.settle" {
            let card = &mut self.cards[Self::nth_of(&call["args"]["card"])];
            if call["args"]["verdict"] == "sign" {
                assert!(call["args"]["signed"].is_string());
                card.signed = Some(now);
            }
            return json!({"ok": {"settled": {}}});
        }
        if self.done.contains(&call["idem"]) {
            return self.answer.clone();
        }
        let of = [call["op"].clone(), call["args"].clone()];
        if call["confirmation"].is_string() {
            let card = &mut self.cards[Self::nth_of(&call["confirmation"])];
            let is_good = card.signed.is_some_and(|at| now < at + USE_MS);
            if card.of == of && is_good && !card.is_spent {
                card.is_spent = true;
                self.done.push(call["idem"].clone());
                return self.answer.clone();
            }
        }
        let waits = |it: &Waits| it.of == of && it.signed.is_none() && now < it.until;
        let nth = self.cards.iter().position(waits).unwrap_or_else(|| {
            self.cards.push(Waits {
                of: of.clone(),
                until: now + WAITS_MS,
                signed: None,
                is_spent: false,
            });
            self.cards.len() - 1
        });
        needs(u8::try_from(nth + 1).unwrap())
    }
}

impl App {
    /// The device is locked for `ms`, and is there again under the `nth`
    /// session.
    fn locks_for(&mut self, ms: Millis, nth: u8) {
        for state in [DeviceState::Locked, DeviceState::Unlocked] {
            self.watch.enter(state);
            let now = self.now();
            let acts = self.homes.device(state, now);
            self.done(acts);
            if state == DeviceState::Locked {
                self.sent.get_mut("alice").unwrap().clear();
                self.pass(ms);
            }
        }
        self.connects("alice", ACT, nth);
    }

    /// Alice has typed a credential and sent it to `home`, which takes it as
    /// far as its way goes.
    fn asks(home: &mut Signing) -> Self {
        let mut app = Self::live();
        opens(&mut app, "secret_form");
        app.calls(1, "vault.put", &stores());
        home.serves(&mut app);
        app
    }

    /// The person signs the card that is presented.
    fn signs_it(&mut self) {
        assert_eq!(self.shown["card"]["title"], "Store this credential");
        self.verdict("sign");
        self.attends();
    }

    /// What the page that is presented says was stored.
    fn is_stored(&self) -> bool {
        self.shown["page"]["done"]["ok"] == json!({"stored": {}})
    }
}

/// The find: a card that comes back after a lock took its signature, and
/// nothing was stored and nothing said.
#[test]
fn what_waits_for_a_signature_is_signed_after_a_lock() {
    let mut home = Signing::new();
    let mut app = App::asks(&mut home);
    let before = app.shown.clone();
    assert_eq!(before["own"], true);
    app.locks_for(60_000, 2);
    home.serves(&mut app);
    assert_ne!(app.shown, before, "it is asked anew");
    assert_eq!(app.shown["own"], true, "and is this app's own still");
    app.signs_it();
    home.serves(&mut app);
    assert!(app.is_stored(), "{}", app.shown);
    assert_eq!((home.done.len(), home.cards.len()), (1, 1));
    assert!(is_told_signed(&mut app));

    // Twice locked, it is the same.
    let mut home = Signing::new();
    let mut app = App::asks(&mut home);
    for nth in [2, 3] {
        app.locks_for(1_000, nth);
        home.serves(&mut app);
    }
    app.signs_it();
    home.serves(&mut app);
    assert!(app.is_stored());
    assert_eq!(home.done.len(), 1);
}

/// The lock falls between any two steps from the press in the form to the
/// answer: what was signed for is done once, and said.
#[test]
fn a_lock_between_any_two_steps_loses_nothing_that_was_signed_for() {
    // What the home gets of the form's call, of the signature, and of the
    // call that is made again for it.
    for at in 0..3 {
        for way in [Way::Cut, Way::Mute] {
            let mut home = Signing::new();
            let set = |home: &mut Signing, step: usize| {
                home.way = if step == at { way } else { Way::Whole };
            };
            set(&mut home, 0);
            let mut app = App::asks(&mut home);
            if at > 0 {
                app.signs_it();
                if at == 1 {
                    set(&mut home, 1);
                } else {
                    // The home takes the signature, and the call after it
                    // goes where `way` says.
                    let settles = app.sent["alice"].iter().rfind(|it| it["t"] == "call");
                    let settles = settles.unwrap().clone();
                    app.sent
                        .get_mut("alice")
                        .unwrap()
                        .retain(|it| *it != settles);
                    let now = app.now().wall;
                    home.answers(&settles, now);
                    app.says("alice", &json!({"t": "ret", "id": settles["id"], "ok": {}}));
                    set(&mut home, 2);
                }
                home.serves(&mut app);
            }
            home.way = Way::Whole;
            app.locks_for(1_000, 2);
            home.serves(&mut app);
            if !app.is_stored() {
                app.signs_it();
                home.serves(&mut app);
            }
            assert!(app.is_stored(), "{at}: {}", app.shown);
            assert_eq!(home.done.len(), 1, "{at}: it is done once");
            // Nobody signs twice for what the home has their signature of.
            let signed = home.cards.iter().filter(|it| it.signed.is_some());
            assert_eq!(signed.count(), 1, "{at}");
        }
    }
}

/// What nobody signed in time is not done, and its person is told.
#[test]
fn a_card_whose_time_was_over_behind_a_lock_is_said_to_be() {
    let mut home = Signing::new();
    let mut app = App::asks(&mut home);
    app.locks_for(2 * WAITS_MS, 2);
    home.serves(&mut app);
    let page = json!({"page": "notice", "notice": "card", "title": "Store this credential", "why": "expired"});
    assert_eq!(app.shown["page"], page);
    assert_eq!(app.shown["showing"]["home"]["name"], "alice");
    app.closes();
    assert!(!app.homes.surface.is_open());
    assert_eq!(
        (home.done.len(), home.cards.len()),
        (0, 1),
        "nobody is asked anew"
    );
    // It is said once, and kept no longer than to the next end of a session.
    app.locks_for(1_000, 3);
    home.serves(&mut app);
    assert!(!app.homes.surface.is_open());
    let at = app.homes.at(&origin("alice")).unwrap();
    assert!(app.homes.homes[at].held.is_empty());
}

/// A signature that lay too long lets nothing on. It is asked for again, by a
/// card that says that nothing was done.
#[test]
fn a_signature_that_is_too_old_after_a_lock_is_asked_for_again() {
    let mut home = Signing::new();
    let mut app = App::asks(&mut home);
    app.signs_it();
    home.way = Way::Mute;
    home.serves(&mut app);
    home.way = Way::Whole;
    app.locks_for(2 * USE_MS, 2);
    home.serves(&mut app);
    assert_eq!(
        (&app.shown["own"], &app.shown["again"]),
        (&json!(true), &json!(true))
    );
    app.signs_it();
    home.serves(&mut app);
    assert!(app.is_stored());
    assert_eq!(home.done.len(), 1);
}

/// The application's own call is done as well, though the page or the session
/// it was made in is over: whoever shows its home reads anew, and what the
/// home did not do is said to its person.
#[test]
fn what_the_application_asked_for_is_done_though_its_page_is_gone() {
    let goes: [fn(&mut App); 3] = [
        |app| app.locks_for(1_000, 2),
        |app| app.listens(),
        |app| {
            app.shows("bob");
            app.shows("alice");
        },
    ];
    for (nth, goes) in goes.into_iter().enumerate() {
        for refused in [false, true] {
            let mut home = Signing::new();
            if refused {
                home.answer = refuses("not_now");
            }
            let mut app = App::live();
            app.app(&op(1, "message.send"));
            home.serves(&mut app);
            goes(&mut app);
            home.serves(&mut app);
            app.told.clear();
            app.signs_it();
            home.serves(&mut app);
            assert_eq!(home.done.len(), 1, "{nth}");
            let told = app.told();
            assert_eq!(
                told.iter().any(|it| it["signed"] == true),
                !refused,
                "{nth}"
            );
            // No call of the page there is now is told an answer of this one's.
            assert!(
                !told.iter().any(|it| it["msg"]["t"] == "ret"),
                "{nth}: {told:?}"
            );
            if refused {
                let page = &app.shown["page"];
                assert_eq!(
                    (&page["notice"], &page["title"], &page["refusal"]["reason"]),
                    (
                        &json!("undone"),
                        &json!("Store this credential"),
                        &json!("not_now")
                    )
                );
            } else {
                assert!(!app.homes.surface.is_open(), "{nth}");
            }
        }
    }
}

/// What is made once at the most is not made again: nobody knows whether it
/// was done, and that is said.
#[test]
fn what_is_made_once_is_not_made_again_after_a_lock() {
    let mut home = Signing::new();
    home.way = Way::Mute;
    let mut app = App::live();
    opens(&mut app, "pair_form");
    app.calls(1, "channel.create", &json!({"label": "A script"}));
    home.serves(&mut app);
    home.way = Way::Whole;
    app.locks_for(1_000, 2);
    home.serves(&mut app);
    assert_eq!(app.shown["page"]["done"]["refusal"]["reason"], "uncertain");
    assert_eq!(home.cards.len(), 1);
}

/// It is carried for whoever is signed in, and for nobody after them.
#[test]
fn nothing_is_carried_to_whoever_signs_in_next() {
    let mut home = Signing::new();
    let mut app = App::asks(&mut home);
    app.signs_it();
    let now = app.now();
    let acts = app.homes.sign_out(now);
    app.done(acts);
    assert!(
        app.homes
            .homes
            .iter()
            .all(|it| it.held.is_empty() && it.owed.is_empty())
    );

    let mut app = App::asks(&mut Signing::new());
    let now = app.now();
    let acts = app.homes.remove(&origin("alice"), now);
    app.done(acts);
    assert!(app.homes.at(&origin("alice")).is_none());
}
