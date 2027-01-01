// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whoever signs gets what they signed for, or is told that they do not,
//! whatever ended between: the session, the application's page, or the way
//! the answer comes by.

use prima::Stage;
use prima::op::Replay;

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
    /// It answers, and has yet to show its cards.
    Unshown,
    /// It shows its cards, and answers only once it is asked something more.
    Late,
}

/// Alice's home, which asks for a signature as a real one does (`sanctum`,
/// `a_call_is_signed_for_in_one_session_and_made_again_in_the_next` and
/// `what_is_made_once_asks_for_its_card_as_often_as_it_is_called`). A card is
/// of a person and of one very call, and of no session. A call that names its
/// card is done once that was signed, once under its key, and any other is
/// answered with the card that waits for it. A new reading of its cards is told
/// of those that wait and of no other, and one that goes on of each change.
///
/// In trouble of its own it takes no call, and says so of each. What it began
/// it does to the end, whether or not anybody waits, and says meanwhile that it
/// is at it.
struct Signing {
    way: Way,
    cards: Vec<Waits>,
    /// What was done, by the key it was asked under.
    done: Vec<Json>,
    /// The same of what was begun and is not done.
    begun: Vec<Json>,
    /// It takes a while for what it does.
    is_slow: bool,
    /// What it cannot take a call for just now.
    trouble: Option<Class>,
    /// The answers that are late, each with the reading of its cards there was.
    late: Vec<(Option<Json>, Json)>,
    /// It does what it is asked without a signature.
    is_open: bool,
    /// What it answers what it does with. Every fifth call of the application's
    /// comes to nothing, and it says so.
    answer: Json,
}

/// What happens to an app and at its home.
type Happens = fn(&mut App, &mut Signing);

struct Waits {
    of: [Json; 2],
    until: Millis,
    signed: Option<Millis>,
    is_spent: bool,
    is_refused: bool,
    /// The reading that was told that it waits.
    told_in: Option<Json>,
}

impl Waits {
    fn waits(&self, now: Millis) -> bool {
        self.signed.is_none() && !self.is_refused && now < self.until
    }
}

fn title(nth: usize) -> String {
    format!("Thing {nth}")
}

impl Signing {
    fn new() -> Self {
        Self {
            way: Way::Whole,
            cards: Vec::new(),
            done: Vec::new(),
            begun: Vec::new(),
            is_slow: false,
            trouble: None,
            late: Vec::new(),
            is_open: false,
            answer: json!({"ok": {"stored": {}}}),
        }
    }

    fn nth_of(card: &Json) -> usize {
        let is_it = |nth: &u8| *card == card_id(*nth).to_string();
        usize::from((1..=250).find(is_it).expect("a card of this home")) - 1
    }

    /// The last reading of its cards that the app began.
    fn reading(app: &App) -> Option<Json> {
        let mut sent = app.sent["alice"].iter().rev();
        let reading = sent.find(|it| it["stream"] == CARDS)?;
        Some(reading["id"].clone())
    }

    /// Takes everything the app sent, until there is nothing more.
    fn serves(&mut self, app: &mut App) {
        // An answer comes over the line it was asked on, or not at all.
        for (reading, ret) in std::mem::take(&mut self.late) {
            if reading == Self::reading(app) {
                app.says("alice", &ret);
            }
        }
        loop {
            if matches!(self.way, Way::Whole | Way::Late) {
                self.shows(app);
            }
            let sent = app.sent.get_mut("alice").unwrap();
            let Some(at) = sent.iter().position(|it| it["t"] == "call") else {
                return;
            };
            let call = sent.remove(at).unwrap();
            if self.way == Way::Cut {
                continue;
            }
            let Some(answer) = self.answers(&call, app.now().wall) else {
                continue;
            };
            let mut ret = json!({"t": "ret", "id": call["id"]});
            for (member, value) in answer.as_object().unwrap() {
                ret[member] = value.clone();
            }
            match self.way {
                Way::Cut | Way::Mute => {}
                Way::Late => self.late.push((Self::reading(app), ret)),
                Way::Whole | Way::Unshown => app.says("alice", &ret),
            }
        }
    }

    /// Time goes by at a home that is there: it says so, and takes what it is
    /// sent meanwhile.
    fn rests(&mut self, app: &mut App, ms: Millis) {
        for _ in 0..ms.div_ceil(2_000) {
            app.pass(2_000);
            app.says("alice", &json!({"t": "ping"}));
            self.serves(app);
        }
    }

    /// What it began is done.
    fn ends(&mut self) {
        self.done.append(&mut self.begun);
    }

    /// Tells the reading of its cards there is now what it was not told yet.
    fn shows(&mut self, app: &mut App) {
        let (reading, now) = (Self::reading(app), app.now().wall);
        if reading.is_none() {
            return;
        }
        for nth in 1..=self.cards.len() {
            let it = &mut self.cards[nth - 1];
            let (waits, is_told) = (it.waits(now), it.told_in == reading);
            if waits == is_told {
                continue;
            }
            let mut card = confirmation("alice", u8::try_from(nth).unwrap());
            card["title"] = title(nth).into();
            card["deadline"] = it.until.into();
            if waits {
                it.told_in.clone_from(&reading);
            } else {
                it.told_in = None;
                card["state"] = "expired".into();
                if it.signed.is_some() || it.is_refused {
                    card["state"] = "settled".into();
                    card["verdict"] = if it.is_refused { "cancel" } else { "sign" }.into();
                }
            }
            app.card("alice", &card);
        }
    }

    /// What it answers, or nothing while it is at it.
    fn answers(&mut self, call: &Json, now: Millis) -> Option<Json> {
        if let Some(class) = self.trouble {
            return Some(trouble(class));
        }
        if call["op"] == SETTLE {
            let card = &mut self.cards[Self::nth_of(&call["args"]["card"])];
            if !card.waits(now) {
                return Some(refuses("card_settled"));
            }
            if call["args"]["verdict"] == "cancel" {
                card.is_refused = true;
                return Some(json!({"ok": {"settled": {}}}));
            }
            assert!(call["args"]["signed"].is_string());
            card.signed = Some(now);
            return Some(json!({"ok": {"settled": {}}}));
        }
        if self.begun.contains(&call["idem"]) {
            let still = Refusal::new(Class::Unavailable, STILL_AT_WORK, "Still at it.");
            return Some(refusal(still.at(Stage::Once)));
        }
        if self.done.contains(&call["idem"]) {
            let op = Catalog::GENERATED.operation(call["op"].as_str().unwrap());
            if op.unwrap().replay == Replay::Never {
                return Some(refuses("already_answered"));
            }
            return Some(self.says_of(call));
        }
        let of = [call["op"].clone(), call["args"].clone()];
        let named = call.get("confirmation").map(Self::nth_of);
        if named.is_some_and(|nth| self.cards[nth].is_refused) {
            let no = Refusal::new(Class::Forbidden, CARD_REFUSED, "It was refused.");
            return Some(refusal(no.at(Stage::Fresh)));
        }
        let is_signed = named.is_some_and(|nth| {
            let card = &mut self.cards[nth];
            assert_eq!(card.of, of, "a call names the card of another");
            let is_good = card.signed.is_some_and(|at| now < at + USE_MS);
            is_good && !std::mem::replace(&mut card.is_spent, is_good)
        });
        if is_signed || self.is_open {
            if self.is_slow {
                self.begun.push(call["idem"].clone());
                return None;
            }
            self.done.push(call["idem"].clone());
            return Some(self.says_of(call));
        }
        let its = |it: &Waits| it.of == of && it.waits(now);
        let nth = self.cards.iter().position(its).unwrap_or_else(|| {
            self.cards.push(Waits {
                of: of.clone(),
                until: now + WAITS_MS,
                signed: None,
                is_spent: false,
                is_refused: false,
                told_in: None,
            });
            self.cards.len() - 1
        });
        Some(needs(u8::try_from(nth + 1).unwrap()))
    }

    fn says_of(&self, call: &Json) -> Json {
        if is_for_nothing(&call["args"]["n"]) {
            return for_nothing();
        }
        self.answer.clone()
    }

    /// Everything that was asked is done, once, for the one card there was.
    fn did_it_once(&self) {
        assert_eq!((self.done.len(), self.cards.len()), (1, 1));
    }
}

fn refusal(why: Refusal) -> Json {
    json!({"refusal": GateRejection::from(why)})
}

/// What a home in trouble of its own says of a call that it did not take.
fn trouble(class: Class) -> Json {
    refusal(Refusal::new(class, Reason::new("not_now"), "Not now.").at(Stage::Room))
}

/// What the owner of a call says of one that came to nothing, though its class
/// is one of trouble.
fn for_nothing() -> Json {
    let reason = Reason::new("signature_not_published");
    refusal(Refusal::new(
        Class::Unavailable,
        reason,
        "It is public, and its signature is not.",
    ))
}

fn is_for_nothing(n: &Json) -> bool {
    n.as_u64().is_some_and(|n| n % 5 == 0)
}

/// A call of the application's that is signed for.
fn asks(id: u64) -> Json {
    json!({"t": "op", "id": id, "op": "program.create", "args": {"n": id}, "idem": format!("k{id}")})
}

impl App {
    fn enters(&mut self, state: DeviceState) {
        self.watch.enter(state);
        let now = self.now();
        let acts = self.homes.device(state, now);
        self.done(acts);
        self.prompts.clear();
        if state != DeviceState::Unlocked {
            self.sent.get_mut("alice").unwrap().clear();
        }
    }

    /// The device is locked for `ms`, and is there again under the `nth`
    /// session.
    fn locks_for(&mut self, ms: Millis, nth: u8) {
        self.enters(DeviceState::Locked);
        self.is_back_after(ms, nth);
    }

    fn is_back_after(&mut self, ms: Millis, nth: u8) {
        self.pass(ms);
        self.enters(DeviceState::Unlocked);
        self.connects("alice", ACT, nth);
    }

    /// Alice has typed a credential and sent it to `home`, which takes it as
    /// far as its way goes.
    fn stores(home: &mut Signing) -> Self {
        let mut app = Self::live();
        opens(&mut app, "secret_form");
        app.calls(1, "vault.put", &stores());
        home.serves(&mut app);
        app
    }

    /// Alice has asked `home` for a token of a script of hers, which is made
    /// once at the most.
    fn makes_once(home: &mut Signing) -> Self {
        Self::makes_once_by(home, "channel.create", &json!({"label": "A script"}))
    }

    fn makes_once_by(home: &mut Signing, op: &str, args: &Json) -> Self {
        let mut app = Self::live();
        opens(&mut app, "pair_form");
        app.calls(1, op, args);
        home.serves(&mut app);
        app
    }

    /// The person signs the card that is presented.
    fn signs_it(&mut self) {
        assert!(self.shown["card"].is_object(), "{}", self.shown);
        self.verdict("sign");
        self.attends();
    }

    /// The application asked `home` for what is signed for.
    fn creates(home: &mut Signing) -> Self {
        let mut app = Self::live();
        app.app(&asks(1));
        home.serves(&mut app);
        app
    }

    /// The person signs the card that is presented, and the home takes that and
    /// no more.
    fn signs_for(&mut self, home: &mut Signing) {
        self.signs_it();
        let settles = self.frame("alice", "call");
        let answer = home.answers(&settles, self.now().wall).unwrap();
        assert_eq!(answer, json!({"ok": {"settled": {}}}));
        self.says("alice", &json!({"t": "ret", "id": settles["id"], "ok": {}}));
    }

    /// How many calls alice's home has yet to say something of.
    fn owes(&self) -> usize {
        let alices = &self.homes.homes[self.homes.at(&origin("alice")).unwrap()];
        alices.owed.len() + alices.errands.len()
    }

    /// What the page that is presented says was stored.
    fn is_stored(&self) -> bool {
        self.shown["page"]["done"]["ok"] == json!({"stored": {}})
    }

    /// The card that is presented is this app's own, and whether it is in the
    /// place of one that was signed here.
    fn is_own(&self) -> bool {
        assert_eq!(self.shown["own"], true, "{}", self.shown);
        self.shown["again"] == true
    }

    /// The card that is presented goes with what was filled in to a form.
    fn is_filled_in(&self) -> bool {
        self.shown["filled"] == true
    }
}

/// From a form to what came of what it sent there is one window: the form,
/// the card that is signed for it, and the page that says how it ended. None
/// is taken away and none is made between them, and nothing says that it is at
/// work, which is over before anybody could read that.
#[test]
fn from_a_form_to_what_came_of_it_there_is_one_window() {
    let mut home = Signing::new();
    let mut app = App::stores(&mut home);
    assert_eq!(app.seen, ["form", "card"]);
    app.signs_it();
    home.serves(&mut app);
    assert!(app.is_stored(), "{}", app.shown);
    assert_eq!(app.seen, ["form", "card", "form"]);
    assert_eq!(app.windows, [1, 0], "none is made, and none taken away");
    home.did_it_once();
    app.closes();
    assert_eq!(app.windows, [1, 1]);
    // The same where the home shows its card only after it has answered, and
    // where it does before.
    for way in [Way::Unshown, Way::Late] {
        let mut home = Signing::new();
        home.way = way;
        let mut app = App::stores(&mut home);
        home.way = Way::Whole;
        home.serves(&mut app);
        app.signs_it();
        home.serves(&mut app);
        assert!(app.is_stored(), "{}", app.shown);
        assert_eq!(app.seen, ["form", "card", "form"]);
        assert_eq!(app.windows, [1, 0]);
    }
}

/// Alice has signed for what she sent, and her home has the signature and
/// takes its time for the rest: it says so by the card itself, and answers as
/// it is served next.
fn signed_and_at_it(home: &mut Signing) -> App {
    let mut app = App::stores(home);
    app.signs_it();
    home.way = Way::Late;
    home.serves(&mut app);
    assert!(app.shown["card"].is_object(), "{}", app.shown);
    assert!(!app.homes.surface.is_open(), "which asks nothing any more");
    app
}

/// A home that takes its time is said to be at work once it has for a moment:
/// in the window that the card stood in, where what came of it is said as
/// well.
#[test]
fn what_takes_long_is_said_to_be_at_work_where_its_card_stood() {
    let mut home = Signing::new();
    let mut app = signed_and_at_it(&mut home);
    app.pass(system::CARRIED_MS - 1);
    assert!(app.shown["card"].is_object(), "{}", app.shown);
    app.pass(1);
    assert_eq!(app.shown["page"], json!({"page": "works"}));
    home.serves(&mut app);
    assert!(app.is_stored(), "{}", app.shown);
    assert_eq!(app.seen, ["form", "card", "works", "form"]);
    assert_eq!(app.windows, [1, 0]);
    home.did_it_once();
}

/// Whoever closes the window of a card they signed is told all the same what
/// it is at and how it ended, in a window of its own, and is not asked again.
#[test]
fn what_was_signed_for_is_said_after_its_window_was_closed() {
    let mut home = Signing::new();
    let mut app = signed_and_at_it(&mut home);
    app.dismisses();
    assert!(app.homes.surface.instance().is_none());
    app.pass(system::CARRIED_MS);
    assert_eq!(app.shown["page"], json!({"page": "works"}));
    home.serves(&mut app);
    assert!(app.is_stored(), "{}", app.shown);
    assert_eq!(app.seen, ["form", "card", "works", "form"]);
    assert_eq!(app.windows, [2, 0], "and that window stays for both");
    home.did_it_once();
}

/// What waits of another home is another matter: it takes the place of nothing
/// that stands for something of alice's, and is asked once that is over.
#[test]
fn another_homes_card_takes_no_place_that_stands_for_alices() {
    let mut home = Signing::new();
    let mut app = App::live();
    opens(&mut app, "secret_form");
    app.card("bob", &line(7));
    assert_eq!(app.seen, ["form"], "it waits behind the form");
    app.calls(1, "vault.put", &stores());
    home.serves(&mut app);
    assert_eq!(app.shown["showing"]["home"]["name"], "alice");
    assert_eq!(app.shown["card"]["title"], title(1));
    app.signs_it();
    home.serves(&mut app);
    assert!(app.is_stored(), "{}", app.shown);
    assert_eq!(app.seen, ["form", "card", "form"]);
    assert_eq!(app.windows, [1, 0]);
    home.did_it_once();
    // She is done with how it ended, and bob's is asked.
    app.closes();
    assert_eq!(app.shown["showing"]["home"]["name"], "bob");
}

/// A card that comes while a signed one only stands calls its person as any
/// other, and is asked once that one is over.
#[test]
fn a_card_that_comes_while_a_signed_one_stands_calls_its_person() {
    let mut home = Signing::new();
    let mut app = signed_and_at_it(&mut home);
    app.called.clear();
    app.card("bob", &line(7));
    assert_eq!(app.called, [Some(Calls::Card)]);
    assert_eq!(app.shown["showing"]["home"]["name"], "alice");
    home.serves(&mut app);
    assert!(
        app.is_stored(),
        "what she signed for takes its place: {}",
        app.shown
    );
    assert_eq!(app.windows, [1, 0]);
}

/// Whoever quits with something unsent while a signed card only stands reads
/// so on a page of its own: the card is over by that, and the words do not go
/// with it.
#[test]
fn quitting_with_something_unsent_ends_what_only_stands() {
    let mut home = Signing::new();
    let mut app = signed_and_at_it(&mut home);
    app.app(&json!({"t": "draft", "draft": "half a"}));
    app.did();
    let now = app.now();
    let acts = app.homes.quits(now);
    app.done(acts);
    assert_eq!(app.shown["page"]["page"], "unsent", "{}", app.shown);
    app.pass(system::CARRIED_MS);
    assert_eq!(app.shown["page"]["page"], "unsent");
    assert!(app.homes.surface.is_open());
}

/// A lock takes nothing from a card that was signed: the call is made again
/// once the device is back, and what came of it is said.
#[test]
fn a_lock_over_a_card_that_was_signed_loses_nothing() {
    let mut home = Signing::new();
    let mut app = signed_and_at_it(&mut home);
    home.way = Way::Whole;
    app.locks_for(60_000, 2);
    home.serves(&mut app);
    assert!(app.is_stored(), "{}", app.shown);
    home.did_it_once();
}

/// What the application itself asked for and its person signed is the
/// application's to show: the card goes as the call is answered, and no page
/// of the host's follows it.
#[test]
fn a_card_of_the_applications_own_call_goes_as_that_is_answered() {
    let mut home = Signing::new();
    let mut app = App::creates(&mut home);
    app.signs_it();
    home.serves(&mut app);
    assert!(!app.homes.surface.is_open());
    assert_eq!(app.seen, ["card"]);
    assert_eq!(app.windows, [1, 1]);
    home.did_it_once();
}

/// The find: a card that comes back after a lock took its signature, and
/// nothing was stored and nothing said.
#[test]
fn what_waits_for_a_signature_is_signed_after_a_lock() {
    for locks in 1..=2 {
        let mut home = Signing::new();
        let mut app = App::stores(&mut home);
        let before = app.shown.clone();
        assert!(!app.is_own());
        for nth in 1..=locks {
            app.locks_for(60_000, nth + 1);
            home.serves(&mut app);
        }
        assert_ne!(app.shown, before, "it is asked anew");
        assert!(!app.is_own(), "and is this app's own still");
        assert!(app.is_filled_in(), "and goes with what was typed for it");
        app.signs_it();
        home.serves(&mut app);
        assert!(app.is_stored(), "{}", app.shown);
        home.did_it_once();
        assert!(is_told_signed(&mut app));
    }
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
            if at == 0 {
                home.way = way;
            }
            let mut app = App::stores(&mut home);
            if at > 0 {
                app.signs_it();
            }
            if at == 1 {
                home.way = way;
            }
            if at == 2 {
                // The home takes the signature, and the call after it goes
                // where `way` says.
                let settles = app.frame("alice", "call");
                home.answers(&settles, app.now().wall).unwrap();
                app.says("alice", &json!({"t": "ret", "id": settles["id"], "ok": {}}));
                home.way = way;
            }
            home.serves(&mut app);
            home.way = Way::Whole;
            app.locks_for(1_000, 2);
            home.serves(&mut app);
            if !app.is_stored() {
                app.signs_it();
                home.serves(&mut app);
            }
            assert!(app.is_stored(), "{at}: {}", app.shown);
            home.did_it_once();
        }
    }
}

/// An end is said more often than a session ends: a laptop is locked and then
/// sleeps, or is locked again before it has found its home or heard of it.
#[test]
fn an_end_that_is_said_again_loses_nothing() {
    let ends: [fn(&mut App); 4] = [
        |app| {
            app.enters(DeviceState::Locked);
            app.enters(DeviceState::Suspended);
        },
        |app| {
            app.enters(DeviceState::Locked);
            app.enters(DeviceState::Unlocked);
            app.enters(DeviceState::Locked);
        },
        |app| {
            app.says("alice", &json!({"t": "revoke", "reason": "expired"}));
            app.enters(DeviceState::Locked);
        },
        |app| {
            app.locks_for(1_000, 2);
            app.enters(DeviceState::Locked);
        },
    ];
    for (nth, ends) in ends.into_iter().enumerate() {
        // The card is there to be signed, it was not shown yet, and what was
        // signed is on its way.
        for before in [Way::Whole, Way::Unshown, Way::Mute] {
            let mut home = Signing::new();
            if before == Way::Unshown {
                home.way = before;
            }
            let mut app = App::stores(&mut home);
            if before == Way::Mute {
                app.signs_it();
                home.way = before;
                home.serves(&mut app);
            }
            home.way = Way::Whole;
            ends(&mut app);
            app.is_back_after(60_000, 3);
            home.serves(&mut app);
            if before != Way::Mute {
                assert!(!app.is_own(), "{nth}");
                app.signs_it();
                home.serves(&mut app);
            }
            assert!(app.is_stored(), "{nth}: {}", app.shown);
            home.did_it_once();
        }
    }
}

/// Whether the time of a card is over its home says, by the card it answers
/// with: what was asked for waits for that one then. It is in the place of one
/// that was signed only where that was signed here.
#[test]
fn a_card_whose_time_is_over_after_a_lock_is_asked_for_again() {
    for is_signed in [false, true] {
        let mut home = Signing::new();
        let mut app = App::stores(&mut home);
        if is_signed {
            app.signs_it();
            home.way = Way::Mute;
            home.serves(&mut app);
            home.way = Way::Whole;
        }
        app.locks_for(2 * WAITS_MS, 2);
        home.serves(&mut app);
        assert_eq!(app.is_own(), is_signed);
        assert_eq!(app.shown["card"]["title"], title(2));
        app.signs_it();
        home.serves(&mut app);
        assert!(app.is_stored());
        assert_eq!((home.done.len(), home.cards.len()), (1, 2));
    }
}

/// So is one whose time is over while its call waits for a home in trouble, that
/// never had the signature. Whoever lets the next one's time pass as well is
/// asked no more.
#[test]
fn a_card_whose_time_is_over_as_its_call_waits_is_asked_for_again() {
    let mut home = Signing::new();
    let mut app = App::stores(&mut home);
    app.signs_it();
    home.trouble = Some(Class::Unavailable);
    app.locks_for(5_000, 2);
    home.serves(&mut app);
    home.rests(&mut app, WAITS_MS);
    home.trouble = None;
    home.rests(&mut app, 40_000);
    assert_eq!(app.shown["page"]["why"], "expired", "{}", app.shown);
    app.closes();
    assert_eq!(app.shown["card"]["title"], title(2));
    assert!(app.is_own());
    home.rests(&mut app, 2 * WAITS_MS);
    assert_eq!(app.shown["page"]["why"], "expired", "{}", app.shown);
    app.closes();
    assert!(!app.homes.surface.is_open(), "{}", app.shown);
    assert_eq!((app.owes(), home.cards.len()), (0, 2));
}

/// A person signs on another of their devices while this one is locked. What
/// they signed for is made here, where it waits; and where that was too long
/// ago, they are asked again.
#[test]
fn what_was_signed_elsewhere_behind_a_lock_is_made_here() {
    for is_late in [false, true] {
        let mut home = Signing::new();
        let mut app = App::live();
        app.app(&asks(1));
        home.serves(&mut app);
        app.enters(DeviceState::Locked);
        home.cards[0].signed = Some(app.now().wall);
        app.is_back_after(if is_late { USE_MS } else { 5_000 }, 2);
        home.serves(&mut app);
        if is_late {
            assert!(!app.is_own(), "nobody signed for it here");
            app.signs_it();
            home.serves(&mut app);
        }
        assert_eq!(home.done.len(), 1);
        assert!(is_told_signed(&mut app));
        assert!(!app.homes.surface.is_open());
    }
}

/// A no stands wherever it was given, and whether or not this app heard that the
/// home has it: nobody is asked for the same again, nor told what they know.
#[test]
fn what_was_refused_is_not_asked_for_again_after_a_lock() {
    let refuses: [Happens; 3] = [
        // On another device, behind the lock.
        |app, home| {
            app.enters(DeviceState::Locked);
            home.cards[0].is_refused = true;
        },
        // Here, and the home's word of it was not heard.
        |app, home| {
            app.verdict("cancel");
            home.way = Way::Mute;
            home.serves(app);
            home.way = Way::Whole;
            app.enters(DeviceState::Locked);
        },
        // On another device, while the home is in trouble here.
        |app, home| {
            home.trouble = Some(Class::Unavailable);
            app.locks_for(1_000, 2);
            home.serves(app);
            home.cards[0].is_refused = true;
            home.trouble = None;
            app.enters(DeviceState::Locked);
        },
    ];
    let begins: [fn(&mut Signing) -> App; 2] = [App::stores, App::creates];
    for (nth, refuses) in refuses.into_iter().enumerate() {
        for begins in begins {
            let mut home = Signing::new();
            let mut app = begins(&mut home);
            refuses(&mut app, &mut home);
            app.is_back_after(5_000, 3);
            home.serves(&mut app);
            assert!(!app.homes.surface.is_open(), "{nth}: {}", app.shown);
            assert_eq!((home.done.len(), home.cards.len()), (0, 1), "{nth}");
            assert_eq!(app.owes(), 0, "{nth}");
        }
    }
}

/// Whoever signed here before the computer was locked, with the home having
/// nothing of it, is told that the card was refused on another device, however
/// that is heard. Nobody asked them again.
#[test]
fn what_was_signed_here_and_refused_elsewhere_is_said_to_be_refused() {
    let refuses: [Happens; 5] = [
        // Behind the lock.
        |app, home| {
            home.cards[0].is_refused = true;
            app.is_back_after(5_000, 2);
        },
        // Behind the lock, and the home is in trouble at first.
        |app, home| {
            home.cards[0].is_refused = true;
            home.trouble = Some(Class::Unavailable);
            app.is_back_after(5_000, 2);
            home.serves(app);
        },
        // While the call waits to be made again.
        |app, home| {
            home.trouble = Some(Class::Unavailable);
            app.is_back_after(5_000, 2);
            home.serves(app);
            home.cards[0].is_refused = true;
            home.shows(app);
        },
        // While the call is on its way, to a home in trouble.
        |app, home| {
            home.trouble = Some(Class::Unavailable);
            app.is_back_after(5_000, 2);
            home.shows(app);
            home.cards[0].is_refused = true;
            home.serves(app);
        },
        // Before the answer is there that asks for the card again.
        |app, home| {
            home.way = Way::Late;
            app.is_back_after(5_000, 2);
            home.serves(app);
            home.way = Way::Whole;
            home.cards[0].is_refused = true;
            home.shows(app);
        },
    ];
    let begins: [fn(&mut Signing) -> App; 2] = [App::stores, App::creates];
    for (nth, refuses) in refuses.into_iter().enumerate() {
        for (by_app, begins) in [false, true].into_iter().zip(begins) {
            let mut home = Signing::new();
            let mut app = begins(&mut home);
            app.signs_it();
            app.enters(DeviceState::Locked);
            refuses(&mut app, &mut home);
            home.trouble = None;
            home.serves(&mut app);
            home.rests(&mut app, 10_000);
            // The card came again meanwhile, and one line says that it is over.
            if app.shown["page"]["notice"] == "card" {
                app.closes();
            }
            let page = &app.shown["page"];
            let (said, title_said) = if by_app {
                assert_eq!(page["notice"], "undone", "{nth}: {}", app.shown);
                (&page["refusal"], &page["title"])
            } else {
                (&page["done"]["refusal"], &page["done"]["title"])
            };
            assert_eq!(said["reason"], "card_refused", "{nth}: {}", app.shown);
            assert_eq!(*title_said, title(1), "{nth}");
            assert_eq!((home.done.len(), home.cards.len()), (0, 1), "{nth}");
            assert_eq!(app.owes(), 0, "{nth}");
            app.closes();
            assert!(!app.homes.surface.is_open(), "{nth}: {}", app.shown);
        }
    }
}

/// The application's own call is done as well, though the page or the session
/// it was made in is over, and whether or not its card was known by then.
/// Whoever shows its home reads anew, and what the home did not do is said to
/// its person.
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
        for (way, refused) in [
            (Way::Whole, false),
            (Way::Whole, true),
            (Way::Cut, false),
            (Way::Mute, false),
        ] {
            let mut home = Signing::new();
            home.way = way;
            if refused {
                home.answer = refuses("not_now");
            }
            let mut app = App::live();
            app.app(&asks(1));
            home.serves(&mut app);
            home.way = Way::Whole;
            goes(&mut app);
            home.serves(&mut app);
            app.told();
            assert!(!app.is_own());
            app.signs_it();
            home.serves(&mut app);
            home.did_it_once();
            let told = app.told();
            let is_signed = told.iter().any(|it| it["signed"] == true);
            assert_eq!(is_signed, !refused, "{nth}");
            // No call of the page there is now is told an answer of this one's.
            assert!(
                !told.iter().any(|it| it["msg"]["t"] == "ret"),
                "{nth}: {told:?}"
            );
            if refused {
                let page = &app.shown["page"];
                assert_eq!(
                    (&page["notice"], &page["title"]),
                    (&json!("undone"), &json!(title(1)))
                );
                assert_eq!(page["refusal"]["reason"], "not_now");
            } else {
                assert!(!app.homes.surface.is_open(), "{nth}");
            }
        }
    }
}

/// What is made once is made again for its card as any other: the home does it
/// once, and where it had, says so. Of what nobody signs for, nobody knows.
#[test]
fn what_is_made_once_is_made_once_whatever_the_lock_took_with_it() {
    // What the home gets of the form's call, of the signature, and of the call
    // that is made again for it.
    for at in 0..3 {
        for way in [Way::Cut, Way::Mute] {
            let mut home = Signing::new();
            if at == 0 {
                home.way = way;
            }
            let mut app = App::makes_once(&mut home);
            if at > 0 {
                app.signs_it();
            }
            if at == 1 {
                home.way = way;
            }
            if at == 2 {
                let settles = app.frame("alice", "call");
                home.answers(&settles, app.now().wall).unwrap();
                app.says("alice", &json!({"t": "ret", "id": settles["id"], "ok": {}}));
                home.way = way;
            }
            home.serves(&mut app);
            home.way = Way::Whole;
            app.locks_for(1_000, 2);
            home.serves(&mut app);
            if app.shown["card"].is_object() {
                assert_eq!(app.is_own(), at == 1);
                app.signs_it();
                home.serves(&mut app);
            }
            home.did_it_once();
            let refusal = &app.shown["page"]["done"]["refusal"]["reason"];
            if (at, way) == (2, Way::Mute) {
                assert_eq!(refusal, "already_answered");
            } else {
                assert!(app.is_stored(), "{at}: {}", app.shown);
            }
            app.closes();
            assert!(!app.homes.surface.is_open(), "nothing is left to sign");
        }
    }

    let mut home = Signing::new();
    (home.is_open, home.way) = (true, Way::Mute);
    let mut app = App::live();
    opens(&mut app, "security");
    app.calls(1, "invitation.create", &json!({}));
    home.serves(&mut app);
    home.way = Way::Whole;
    app.locks_for(1_000, 2);
    home.serves(&mut app);
    let done = &app.shown["page"]["done"];
    assert_eq!(done["refusal"]["reason"], "uncertain", "{}", app.shown);
    assert_eq!((done.get("title"), home.done.len()), (None, 1));
}

/// Trouble of the home's own, and that it is still at it, say nothing of what
/// became of a call. It is asked again, and the card it has is this app's own
/// meanwhile: signed, it is made at once. It goes with what was filled in for
/// it as before.
#[test]
fn an_answer_that_says_nothing_of_a_call_does_not_end_it() {
    type Begins = fn(&mut Signing) -> App;
    let begins: [(Begins, bool); 2] = [(App::stores, true), (App::creates, false)];
    let troubles = Class::ALL.into_iter().filter(|it| it.is_trouble());
    for (class, (begins, fills)) in troubles.flat_map(|class| begins.map(|it| (class, it))) {
        let mut home = Signing::new();
        let mut app = begins(&mut home);
        home.trouble = Some(class);
        app.locks_for(1_000, 2);
        home.serves(&mut app);
        assert!(!app.is_own(), "{class:?}");
        assert_eq!(app.is_filled_in(), fills, "{class:?}");
        home.trouble = None;
        app.signs_for(&mut home);
        home.trouble = Some(class);
        home.serves(&mut app);
        // One line says so, and nobody that it was not done.
        let line = json!({"page": "works", "later": true});
        assert_eq!(app.shown["page"], line, "{class:?}");
        app.told();
        home.rests(&mut app, 60_000);
        assert_eq!((app.owes(), home.done.len()), (1, 0));
        assert_eq!(app.shown["page"], line, "{class:?}");
        home.trouble = None;
        home.rests(&mut app, 30_000);
        home.did_it_once();
        assert_eq!(app.owes(), 0);
        assert!(is_told_signed(&mut app) && !app.shown["page"]["notice"].is_string());
    }
}

/// It is asked again after a while that grows, and in ten minutes not more
/// often than a home that is busy can bear.
#[test]
fn what_is_asked_again_is_asked_later_each_time() {
    let mut home = Signing::new();
    let mut app = App::stores(&mut home);
    app.signs_for(&mut home);
    let mut asked = Vec::new();
    for second in 0..600_u64 {
        app.pass(1_000);
        app.says("alice", &json!({"t": "ping"}));
        let sent = app.sent.get_mut("alice").unwrap();
        let is_call = |it: &Json| it["t"] == "call";
        let (calls, rest): (VecDeque<_>, _) = std::mem::take(sent).into_iter().partition(is_call);
        *sent = rest;
        for call in calls {
            asked.push(second);
            let mut ret = trouble(Class::RateLimited);
            (ret["t"], ret["id"]) = ("ret".into(), call["id"].clone());
            app.says("alice", &ret);
        }
    }
    let waits: Vec<_> = asked.windows(2).map(|it| it[1] - it[0]).collect();
    assert!((20..45).contains(&asked.len()), "{waits:?}");
    let mut last = waits.iter().rev().take(5);
    assert!(last.all(|it| (14..=31).contains(it)), "{waits:?}");
}

/// A home does what it began though nobody waits, and is asked until it says
/// what became of it: a lock in the middle of a publication ends nothing.
#[test]
fn what_the_home_is_still_at_is_asked_again_until_it_is_done() {
    let begins: [fn(&mut Signing) -> App; 2] = [App::stores, App::creates];
    for (by_app, begins) in [false, true].into_iter().zip(begins) {
        let mut home = Signing::new();
        let mut app = begins(&mut home);
        home.is_slow = true;
        app.signs_it();
        home.serves(&mut app);
        assert_eq!(home.begun.len(), 1);
        app.locks_for(1_000, 2);
        home.serves(&mut app);
        assert_eq!(app.shown["page"], json!({"page": "works"}));
        home.rests(&mut app, 120_000);
        assert_eq!((app.owes(), home.done.len()), (1, 0));
        home.ends();
        app.told();
        home.rests(&mut app, 60_000);
        home.did_it_once();
        assert!(is_told_signed(&mut app) && app.owes() == 0);
        assert_eq!(app.homes.surface.is_open(), !by_app);
        assert!(by_app || app.is_stored());
    }
}

/// What the owner of a call says is the last word on it, whatever its class: a
/// version that is public without its signature is said to be that, once.
#[test]
fn what_the_owner_of_a_call_refused_is_not_asked_again() {
    let mut home = Signing::new();
    home.answer = for_nothing();
    let mut app = App::stores(&mut home);
    app.signs_it();
    home.serves(&mut app);
    let done = &app.shown["page"]["done"]["refusal"];
    assert_eq!(done["reason"], "signature_not_published");
    assert_eq!(app.owes(), 0);

    // The same of a call whose page is gone.
    let mut home = Signing::new();
    home.answer = for_nothing();
    let mut app = App::creates(&mut home);
    app.locks_for(1_000, 2);
    home.serves(&mut app);
    app.signs_it();
    home.serves(&mut app);
    let page = &app.shown["page"];
    assert_eq!(page["notice"], "undone");
    assert_eq!(page["refusal"]["reason"], "signature_not_published");
    assert_eq!(app.owes(), 0);
}

/// Whoever signed for what cannot be done just now lets go of it, and the home
/// is well from then on: it is asked no more, whether the call waited for its
/// turn or in a line that had fallen. Of one that was on its way, now, over a
/// line that fell since or in the session before, it is said that it may have
/// been done, once.
#[test]
fn what_cannot_be_done_just_now_is_let_go_of() {
    let trouble = Some(Class::Unavailable);
    // What becomes of the call until it is let go of, and whether it may have
    // been done by then.
    let goes: [(bool, Happens); 5] = [
        // It is asked again soon at first, and then after seconds.
        (false, |app, home| home.rests(app, 20_000)),
        // The home restarts: the call is made into a line that is not there.
        (false, |app, _| {
            app.loses("alice");
            app.pass(31_000);
        }),
        (true, |app, _| app.pass(GUARD_MS)),
        // The home did it, and the computer was locked before it said so.
        (true, |app, home| {
            home.trouble = None;
            home.way = Way::Mute;
            home.rests(app, 20_000);
            home.did_it_once();
            home.way = Way::Whole;
            home.trouble = Some(Class::Unavailable);
            app.locks_for(1_000, 2);
            home.serves(app);
            home.rests(app, 20_000);
        }),
        // The home did it, and the line fell before it said so.
        (true, |app, home| {
            home.trouble = None;
            home.way = Way::Mute;
            home.rests(app, 20_000);
            home.did_it_once();
            home.way = Way::Whole;
            home.trouble = Some(Class::Unavailable);
            app.loses("alice");
            app.finds("alice", ACT, 1);
            home.serves(app);
            home.rests(app, 20_000);
        }),
    ];
    let begins: [fn(&mut Signing) -> App; 2] = [App::stores, App::creates];
    for (nth, (may_be_done, goes)) in goes.into_iter().enumerate() {
        for (by_app, begins) in [false, true].into_iter().zip(begins) {
            let mut home = Signing::new();
            let mut app = begins(&mut home);
            app.signs_for(&mut home);
            home.trouble = trouble;
            home.serves(&mut app);
            goes(&mut app, &mut home);
            // The page the application had asked from is gone with a session.
            let is_there = by_app && nth != 3;
            app.told();
            let done = home.done.len();
            assert_eq!(
                app.shown["page"],
                json!({"page": "works", "later": true}),
                "{nth}"
            );
            app.submits(&json!({"page": "works", "act": {"let_go": {}}}));
            assert_eq!(app.owes(), 0);
            let is_sent = app.sent["alice"].iter().any(|it| it["t"] == "call");
            let told = app.told();
            let ret = told.iter().find(|it| it["msg"]["t"] == "ret");
            let reason = ret.map(|it| it["msg"]["refusal"]["reason"].as_str().unwrap());
            let why = if may_be_done { "uncertain" } else { "not_now" };
            assert_eq!(reason, is_there.then_some(why), "{nth}");
            // Nobody else says it of a call that has no page.
            assert_eq!(
                app.homes.surface.is_open(),
                may_be_done && !is_there,
                "{nth}"
            );
            if may_be_done && !is_there {
                let page = &app.shown["page"];
                assert_eq!(
                    (&page["notice"], &page["title"]),
                    (&json!("undone"), &json!(title(1)))
                );
                assert_eq!(page["refusal"]["class"], "uncertain");
            }
            home.trouble = None;
            if nth == 1 {
                app.finds("alice", ACT, 1);
            }
            home.serves(&mut app);
            home.rests(&mut app, 60_000);
            assert_eq!(home.done.len(), done.max(usize::from(is_sent)), "{nth}");
            assert!(
                may_be_done || home.done.is_empty(),
                "{nth}: it is done all the same"
            );
        }
    }
}

/// The line is closed, and stays so: it is asked again all the same, and how it
/// ended is said.
#[test]
fn a_line_that_was_closed_comes_back_with_how_it_ended_alone() {
    let mut home = Signing::new();
    let mut app = App::stores(&mut home);
    app.signs_for(&mut home);
    home.trouble = Some(Class::Unavailable);
    home.serves(&mut app);
    app.closes();
    home.rests(&mut app, 40_000);
    assert!(!app.homes.surface.is_open());
    home.trouble = None;
    home.rests(&mut app, 60_000);
    assert!(app.is_stored(), "{}", app.shown);
}

/// The card is there before the answer that names it. It waits aside until
/// then as one of a call that was begun elsewhere, and may be taken up and
/// signed by then, or refused.
#[test]
fn a_card_that_is_over_before_its_call_is_answered_is_not_lost() {
    for is_signed in [true, false] {
        let mut home = Signing::new();
        home.way = Way::Late;
        let mut app = App::creates(&mut home);
        app.takes_up();
        if is_signed {
            app.signs_for(&mut home);
        } else {
            app.verdict("cancel");
            app.answers("alice", SETTLE, &json!({"ok": {}}));
            home.cards[0].is_refused = true;
        }
        home.way = Way::Whole;
        app.told();
        home.serves(&mut app);
        assert_eq!(home.done.len(), usize::from(is_signed));
        assert_eq!(app.owes(), 0);
        let told = app.told();
        assert!(told.iter().any(|it| it["msg"]["t"] == "ret"));
    }
}

/// It is kept for whoever is signed in at a home that lets them in, and for
/// nobody after them: let in again, they are asked for nothing and nothing is
/// made.
#[test]
fn nothing_is_kept_for_whoever_signs_in_next() {
    for is_signed in [false, true] {
        let mut home = Signing::new();
        let mut app = App::stores(&mut home);
        if is_signed {
            app.signs_it();
        }
        // The home puts this device out, and has it back.
        app.is_put_out_by("alice");
        let alices = &app.homes.homes[0];
        assert_eq!(alices.home, origin("alice"));
        assert!(alices.owed.is_empty() && alices.errands.is_empty() && alices.due.is_none());
        app.sent.get_mut("alice").unwrap().clear();
        app.connects("alice", ACT, 2);
        let calls = app.sent["alice"].iter().filter(|it| it["t"] == "call");
        assert_eq!(calls.count(), 0);
    }

    let gone: [fn(&mut App) -> Vec<Act>; 2] = [
        |app| app.homes.sign_out(app.now()),
        |app| app.homes.remove(&origin("alice"), app.now()),
    ];
    for gone in gone {
        let mut app = App::stores(&mut Signing::new());
        let acts = gone(&mut app);
        app.done(acts);
        assert!(app.homes.at(&origin("alice")).is_none());
    }
}

/// Numbers that look like chance, and are the same each time.
struct Dice(u64);

impl Dice {
    fn of(&mut self, sides: u64) -> u64 {
        for (left, by) in [(true, 13), (false, 7), (true, 17)] {
            self.0 ^= if left { self.0 << by } else { self.0 >> by };
        }
        self.0 % sides
    }

    fn nth(&mut self, of: usize) -> usize {
        usize::try_from(self.of(of as u64)).unwrap()
    }
}

impl App {
    fn is_there(&self) -> bool {
        self.homes.surface.is_open() && self.homes.surface.instance().is_some()
    }

    fn is_asked(&self) -> bool {
        self.is_there() && self.shown["card"].is_object()
    }

    /// The person signs what they are shown, where it still stands there once
    /// the guard is over, and is there for it where `attends` says so. Answers
    /// what the card is called whose signature is on its way.
    fn tries_to_sign(&mut self, attends: bool) -> Option<Json> {
        self.pass(GUARD_MS);
        if self.is_asked() {
            let signs = json!({"t": "verdict", "verdict": "sign"});
            self.says_by(Command::SystemVerdict, signs);
        }
        if attends && !self.prompts.is_empty() {
            self.attends();
        }
        let alices = &self.homes.homes[self.homes.at(&origin("alice")).unwrap()];
        let mut errands = alices.errands.values();
        errands.find_map(|(errand, _)| match errand {
            Errands::Settle {
                verdict: Verdict::Sign,
                title,
                ..
            } => Some(title.clone().into()),
            _ => None,
        })
    }

    /// A home that fell silent is there again at once.
    fn stays_in(&mut self, session: u8) {
        let at = self.homes.at(&origin("alice")).unwrap();
        if self.homes.homes[at].sync.state() != State::Live {
            self.sent.get_mut("alice").unwrap().clear();
            self.finds("alice", ACT, session);
        }
    }

    /// Reads what the application is told by now, the calls that were answered,
    /// and where its person `reads` what stands there, what a notice is of.
    fn hears(&mut self, heard: &mut Vec<Json>, reads: bool) {
        let told = self.told().into_iter();
        let rets = told.filter(|it| it["msg"]["t"] == "ret");
        heard.extend(rets.map(|it| it["msg"]["id"].clone()));
        if reads && self.is_there() && self.shown["page"]["notice"].is_string() {
            heard.push(self.shown["page"]["title"].clone());
            self.pass(GUARD_MS);
            self.says_by(Command::SystemClosed, json!({"t": "closed"}));
        }
    }
}

/// Every order of what may happen between a press and what becomes of it, and
/// then a calm in which whoever is asked signs. Nothing is done twice, and
/// what was signed for is done or is said not to be.
#[test]
fn in_every_order_what_was_signed_for_is_done_once_or_spoken_of() {
    const LOCKS: [DeviceState; 3] = [
        DeviceState::Locked,
        DeviceState::Suspended,
        DeviceState::KeyLocked,
    ];
    let troubles: Vec<_> = Class::ALL
        .into_iter()
        .filter(|it| it.is_trouble())
        .collect();
    let mut signed = 0;
    for seed in 1..=350_u64 {
        let mut dice = Dice(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1);
        let (mut home, mut app) = (Signing::new(), App::live());
        let (mut session, mut asked, mut heard) = (1, 0, Vec::new());
        let (mut is_in, mut is_alice, mut here) = (true, true, Vec::new());
        for _ in 0..50 {
            match dice.of(18) {
                0 | 1 if is_in && is_alice && asked < 12 => {
                    let epoch = app.homes.realm().unwrap().bridge.epoch();
                    let generation = app.homes.generation;
                    if app.posts_as(generation, epoch, &asks(asked + 1)).is_ok() {
                        asked += 1;
                    }
                }
                2..=4 if is_in => home.serves(&mut app),
                5 if is_in => {
                    home.way = [Way::Cut, Way::Mute, Way::Late][dice.nth(3)];
                    home.serves(&mut app);
                    home.way = Way::Whole;
                }
                6 | 7 if is_in => here.extend(app.tries_to_sign(dice.of(5) > 0)),
                8 if is_in => {
                    app.enters(LOCKS[dice.nth(3)]);
                    is_in = false;
                }
                8 => app.enters(DeviceState::Suspended),
                9 | 10 if !is_in => {
                    session += 1;
                    app.is_back_after(0, session);
                    is_in = true;
                }
                11 => app.pass(dice.of(90_000)),
                12 if is_in && is_alice => match dice.of(3) {
                    0 => app.listens(),
                    1 => {
                        app.shows("bob");
                        is_alice = false;
                    }
                    _ => app.reconnects("alice", ACT, session),
                },
                12 if is_in => {
                    app.shows("alice");
                    is_alice = true;
                }
                13 if is_in && dice.of(3) == 0 => {
                    app.says("alice", &json!({"t": "revoke", "reason": "expired"}));
                    app.sent.get_mut("alice").unwrap().clear();
                    session += 1;
                    app.connects("alice", ACT, session);
                }
                // On another device of the same person's.
                13 => {
                    let now = app.now().wall;
                    if let Some(card) = home.cards.iter_mut().find(|it| it.waits(now)) {
                        card.signed = Some(now);
                    }
                }
                // On another device as well.
                17 => {
                    let now = app.now().wall;
                    if let Some(card) = home.cards.iter_mut().find(|it| it.waits(now)) {
                        card.is_refused = true;
                    }
                }
                // As often as not it is well.
                14 => home.trouble = troubles.get(dice.nth(16)).copied(),
                15 => home.is_slow = !home.is_slow,
                16 => home.ends(),
                _ => {}
            }
            if is_in {
                app.stays_in(session);
            }
            // Whoever is away for a while reads it later.
            app.hears(&mut heard, dice.of(3) == 0);
        }
        if !is_in {
            session += 1;
            app.is_back_after(0, session);
        }
        // An answer that was lost comes over a new connection alone.
        app.reconnects("alice", ACT, session);
        (home.trouble, home.is_slow) = (None, false);
        home.ends();
        let mut still = 0;
        for _ in 0..90 {
            app.stays_in(session);
            home.rests(&mut app, 2_000);
            app.hears(&mut heard, true);
            here.extend(app.tries_to_sign(true));
            still = if app.homes.surface.is_open() || app.homes.homes[0].due.is_some() {
                0
            } else {
                still + 1
            };
            if still > 5 {
                break;
            }
        }
        for id in 1..=asked {
            let times = home
                .done
                .iter()
                .filter(|it| **it == format!("k{id}"))
                .count();
            assert!(times <= 1, "{seed}: {id} is done {times} times");
            let its = |(_, it): &(usize, &Waits)| it.of[1]["n"] == id;
            let cards: Vec<_> = (1..).zip(&home.cards).filter(its).collect();
            let is_told = heard.contains(&id.into())
                || cards
                    .iter()
                    .any(|(nth, _)| heard.contains(&title(*nth).into()));
            // Signed here, whether or not the home ever had that. What came to
            // nothing is said there.
            let was_here = |nth: usize| here.contains(&title(nth).into());
            let is_here = cards.iter().any(|(nth, _)| was_here(*nth));
            // It was asked for again, with a card that nobody signed here, and
            // that refused.
            let is_refused = cards
                .iter()
                .any(|(nth, it)| it.is_refused && !was_here(*nth));
            let is_signed = is_here || cards.iter().any(|(_, it)| it.signed.is_some());
            let is_done = times == 1 && !(is_here && is_for_nothing(&id.into()));
            assert!(
                !is_signed || is_done || is_told || is_refused,
                "{seed}: {id} was signed for, and nothing is said of it"
            );
            signed += usize::from(is_signed);
        }
    }
    assert!(
        signed > 350,
        "too little is signed to say anything: {signed}"
    );
}

/// What a call of the Security page comes to that nobody signs for, and the
/// call: the link of an invitation, which is said this once, and a sign-in that
/// is over.
fn plain() -> [(&'static str, Json, Json); 2] {
    [
        (
            "invitation.create",
            json!({"label": "Sam"}),
            json!({"invited": {"code": "K7Q2M", "expires_at": 9}}),
        ),
        ("session.end", json!({"session": "x"}), json!({"ended": {}})),
    ]
}

/// A form's page ends by itself while a call of it is under way. The page that
/// comes back says that it is at work and then how it ended, and nobody asks a
/// second time. The answer may be there before that page is.
#[test]
fn what_a_form_asked_for_is_said_on_the_page_that_comes_back() {
    let works = json!({"page": "works"});
    let no = refusal(Refusal::new(Class::Forbidden, Reason::new("no"), "No."));
    for (op, args, gives) in plain() {
        for answer in [json!({"ok": gives}), no.clone()] {
            for is_early in [false, true] {
                let mut app = App::live();
                opens(&mut app, "security");
                app.calls(1, "vault.list", &json!({}));
                app.calls(2, op, &args);
                app.asking_falls();
                if is_early {
                    app.answers("alice", op, &answer);
                    app.pass(250);
                } else {
                    app.pass(250);
                    assert_eq!(app.shown["page"], works, "{op}");
                    app.answers("alice", op, &answer);
                }
                let mut done = json!({"op": op, "args": args});
                for (member, value) in answer.as_object().unwrap() {
                    done[member] = value.clone();
                }
                assert_eq!(app.shown["page"]["form"], "security");
                assert_eq!(app.shown["page"]["done"], done, "{op}, {is_early}");
                assert!(app.heard.is_empty(), "the list is read again");
                // Whoever opened the form hears whether something was changed.
                app.told();
                app.closes();
                let changed = answer.get("ok").is_some();
                let state = if changed { "done" } else { "closed" };
                assert_eq!(form_state(&mut app), Some(state.into()), "{op}");
                let calls = app.sent["alice"].iter().filter(|it| it["op"] == op);
                assert_eq!(calls.count(), 0, "it was asked for once");
            }
        }
    }
}

/// The link of an invitation stands on the form's own page, which ends then. It
/// is there again, as it is said this once, and the form is where nothing of the
/// kind was said.
#[test]
fn what_is_said_once_is_said_again_where_its_page_ended() {
    // The application's page may end, which had asked for the form.
    let (op, args, gives) = plain().into_iter().next().unwrap();
    let mut app = App::live();
    opens(&mut app, "security");
    app.calls(1, op, &args);
    app.answers("alice", op, &json!({"ok": gives}));
    app.falls();
    assert_eq!(app.shown["page"]["done"]["ok"], gives);
    app.closes();
    assert!(!app.homes.surface.is_open());

    for (op, args, gives) in plain() {
        let mut app = App::live();
        opens(&mut app, "security");
        let form = app.shown["page"].clone();
        app.calls(1, op, &args);
        app.answers("alice", op, &json!({"ok": gives}));
        assert_eq!(app.heard.pop().unwrap()["ok"], gives);
        assert_eq!(app.shown["page"], form, "its own document says it");
        app.asking_falls();
        app.pass(250);
        let mut there = form;
        if op == "invitation.create" {
            there["done"] = json!({"op": op, "args": args, "ok": gives});
        }
        assert_eq!(app.shown["page"], there, "{op}");
    }
}

/// A call that is under way goes on where the window is made anew for another
/// reason, as the application's is, and where it is given up: how it ended is
/// said then as soon as there is a window for it.
#[test]
fn what_a_form_asked_for_outlasts_every_window_it_had() {
    let [(op, args, gives), _] = plain();
    let asks = || {
        let mut app = App::live();
        opens(&mut app, "security");
        app.calls(1, op, &args);
        app
    };
    // A form that the application opened goes with its page, and one from the
    // app's menu stands over the next.
    for by_menu in [false, true] {
        let mut app = if by_menu { App::live() } else { asks() };
        if by_menu {
            let acts = app.homes.pressed(Entry::Security, app.now());
            app.done(acts);
            app.calls(1, op, &args);
        }
        app.falls();
        assert_eq!(app.homes.surface.is_open(), by_menu);
        if by_menu {
            assert_eq!(app.shown["page"], json!({"page": "works"}));
        }
        app.answers("alice", op, &json!({"ok": gives}));
        assert!(app.homes.surface.is_open());
        assert_eq!(app.shown["page"]["done"]["ok"], gives);
    }

    let mut app = asks();
    while app.homes.surface.instance().is_some() {
        app.asking_falls();
        if let Some(due) = app.homes.surface.due() {
            app.pass(due - app.now().steady);
        }
    }
    assert!(!app.homes.surface.is_open());
    app.answers("alice", op, &json!({"ok": gives}));
    assert!(app.homes.surface.is_open());
    assert_eq!(app.shown["page"]["done"]["ok"], gives);

    // Its session ends too: it is made once, and nobody knows what became of it.
    let mut app = asks();
    app.asking_falls();
    app.pass(250);
    app.reconnects("alice", ACT, 2);
    let done = &app.shown["page"]["done"];
    assert_eq!(done["refusal"]["class"], "uncertain", "{}", app.shown);
    assert!(!app.sent["alice"].iter().any(|it| it["op"] == op));
}

/// Its person closes the form while it asks. They hear how that ended, over
/// nothing that they went on to: the link, and why something was not done. Of a
/// good end that has no words nothing opens.
#[test]
fn whoever_closes_a_form_that_asks_hears_how_it_ended() {
    let no = refusal(Refusal::new(Class::Forbidden, Reason::new("no"), "No."));
    for close in [App::closes, App::dismisses] {
        for (op, args, gives) in plain() {
            for answer in [json!({"ok": gives}), no.clone()] {
                for goes_on in [false, true] {
                    let mut app = App::live();
                    opens(&mut app, "security");
                    app.calls(1, op, &args);
                    close(&mut app);
                    assert_eq!(form_state(&mut app), Some("closed".into()));
                    assert!(!app.homes.surface.is_open());
                    if goes_on {
                        app.app(&host(2, "homes"));
                    }
                    app.answers("alice", op, &answer);
                    let is_done = answer.get("ok").is_some();
                    assert_eq!(is_told_signed(&mut app), is_done, "{op}");
                    if goes_on {
                        assert_eq!(app.shown["page"]["page"], "homes");
                        app.closes();
                    }
                    let is_said = !is_done || op == "invitation.create";
                    assert_eq!(app.homes.surface.is_open(), is_said, "{op}");
                    if is_said {
                        let done = &app.shown["page"]["done"];
                        assert_eq!(done["op"], op);
                        assert_eq!(done.get("ok"), answer.get("ok"));
                        app.closes();
                        assert!(!app.homes.surface.is_open());
                    }
                }
            }
        }
    }
    // One of two waits for a signature, which ends the form they were asked
    // from: the other is said all the same.
    let mut app = App::live();
    opens(&mut app, "security");
    let [(op, args, gives), _] = plain();
    app.calls(1, op, &args);
    app.calls(2, "pairing.readmit", &json!({"device": "x"}));
    app.answers("alice", "pairing.readmit", &needs(1));
    app.answers("alice", op, &json!({"ok": gives}));
    // The form stands for its card, and for nothing else: what the other came
    // to is said once the form is over.
    assert_eq!(app.shown["page"]["done"], Json::Null);
    app.pass(system::CARRIED_MS);
    assert_eq!(app.shown["page"]["done"]["ok"], gives);
}

/// Two of them under way: each says how it ended. One that waits for a
/// signature has its card asked, as ever, and what only reads is asked for by
/// the page that comes back.
#[test]
fn each_call_of_a_form_that_ends_is_accounted_for() {
    let mut app = App::live();
    opens(&mut app, "security");
    for (id, (op, args, _)) in (1..).zip(plain()) {
        app.calls(id, op, &args);
    }
    app.asking_falls();
    app.pass(250);
    let [(invites, _, gives), (ends, ..)] = plain();
    let no = Refusal::new(Class::Forbidden, Reason::new("no"), "No.");
    app.answers("alice", ends, &refusal(no));
    app.answers("alice", invites, &json!({"ok": gives}));
    let mut said = Vec::new();
    while app.homes.surface.is_open() {
        said.push(app.shown["page"]["done"]["op"].clone());
        app.closes();
    }
    said.sort_by_key(ToString::to_string);
    assert_eq!(said, ["invitation.create", "session.end"]);

    let mut app = App::live();
    opens(&mut app, "secret_form");
    app.calls(1, "vault.put", &stores());
    app.asking_falls();
    app.pass(250);
    app.answers("alice", "vault.put", &needs(1));
    assert_eq!(form_state(&mut app), Some("signing".into()));
    app.signs(1);
    app.answers("alice", "vault.put", &json!({"ok": {"stored": {}}}));
    assert_eq!(app.shown["page"]["done"]["title"], "Store this credential");

    let mut app = App::live();
    opens(&mut app, "secret_form");
    let form = app.shown["page"].clone();
    app.calls(1, "vault.list", &json!({}));
    app.asking_falls();
    app.pass(250);
    assert_eq!(app.shown["page"], form);
}

/// An app, and the page in it that says how something ended.
type Told = (App, Json);

/// Everything there is that says how something ended, each as it stands there
/// before its person.
const ENDS: [fn() -> Told; 10] = [
    // A call of the application's, whose page is gone.
    || {
        let mut home = Signing::new();
        home.answer = for_nothing();
        let mut app = App::creates(&mut home);
        app.locks_for(1_000, 2);
        home.serves(&mut app);
        app.signs_it();
        home.serves(&mut app);
        assert_eq!(app.shown["page"]["notice"], "undone");
        app.says_now()
    },
    // One of a form's that may have been done, and nobody waits for it.
    || {
        let mut home = Signing::new();
        let mut app = App::stores(&mut home);
        app.signs_for(&mut home);
        home.trouble = Some(Class::Unavailable);
        home.serves(&mut app);
        app.pass(GUARD_MS);
        app.submits(&json!({"page": "works", "act": {"let_go": {}}}));
        assert_eq!(app.shown["page"]["refusal"]["class"], "uncertain");
        app.says_now()
    },
    // What came of a form's, not done and done.
    || App::stored(for_nothing()),
    || App::stored(json!({"ok": {"stored": {}}})),
    // What is said this once, by the form's own document.
    || {
        let (op, args, gives) = plain().into_iter().next().unwrap();
        let mut app = App::live();
        opens(&mut app, "security");
        app.calls(1, op, &args);
        app.answers("alice", op, &json!({"ok": gives}));
        let mut page = app.shown["page"].clone();
        page["done"] = json!({"op": op, "args": args, "ok": gives});
        (app, page)
    },
    || App::given_once("channel.create", &json!({"token": "t0ken"})),
    || App::given_once("channel.pair", &json!({"code": "c0de"})),
    // An answer to a card that was over, and a card that went.
    || {
        let mut app = App::live();
        app.card("alice", &line(1));
        app.verdict("deny");
        let over = Reason::new("card_settled");
        let over = refusal(Refusal::new(Class::Conflict, over, "It has expired."));
        app.answers("alice", SETTLE, &over);
        assert_eq!(app.shown["page"]["notice"], "late");
        app.says_now()
    },
    || {
        let mut app = App::live();
        app.card("alice", &line(1));
        let mut over = line(1);
        over["state"] = "expired".into();
        app.card("alice", &over);
        assert_eq!(app.shown["page"]["why"], "expired");
        app.says_now()
    },
    // A provider's page that led back to nothing, which is of no home.
    || {
        let mut app = App::live();
        app.comes_back_to_nothing();
        assert_eq!(app.shown["page"]["notice"], "not_finished");
        app.says_now()
    },
];

/// What a provider's page leads back to that nobody asked for here.
const TO_NOTHING: &str =
    "run.cyfr.app:/oauth?state=n.AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8&code=c0de";

impl App {
    /// Alice's credential was sent and signed for, and that came to `answer`.
    fn stored(answer: Json) -> Told {
        let mut home = Signing::new();
        home.answer = answer;
        let mut app = Self::stores(&mut home);
        app.signs_it();
        home.serves(&mut app);
        assert!(app.shown["page"]["done"].is_object(), "{}", app.shown);
        app.says_now()
    }

    fn comes_back_to_nothing(&mut self) {
        let acts = self.homes.returned(TO_NOTHING, self.now());
        self.done(acts);
    }

    /// Alice signed for what the home gives once, as the token of a script.
    fn given_once(op: &str, gives: &Json) -> Told {
        let mut home = Signing::new();
        home.answer = json!({"ok": {"made": gives}});
        let mut app = Self::makes_once_by(&mut home, op, &json!({"label": "A script"}));
        app.signs_it();
        home.serves(&mut app);
        assert_eq!(app.shown["page"]["done"]["ok"]["made"], *gives);
        app.says_now()
    }

    fn says_now(self) -> Told {
        let page = self.shown["page"].clone();
        (self, page)
    }

    /// Whether anything stands or waits that says how something ended.
    fn is_told_of_an_end(&self) -> bool {
        self.homes.surface.page(Page::says_an_end).is_some()
    }

    /// Nothing is shown of what waits, by any window.
    fn is_dark(&self) -> bool {
        let surface = &self.homes.surface;
        !surface.is_open() && surface.instance().is_none() && self.shown.is_null()
    }
}

/// What `page` says after a lock: the same, but for what was shown once.
fn after_a_lock(mut page: Json) -> Json {
    let once = ["channel.create", "channel.pair", "invitation.create"];
    if let Some(done) = page.get_mut("done").and_then(Json::as_object_mut)
        && once.contains(&done["op"].as_str().unwrap())
        && done.remove("ok").is_some()
    {
        let no_more = form::shown_no_more();
        done.insert("refusal".to_owned(), serde_json::to_value(no_more).unwrap());
    }
    page
}

/// Whether the `nth` of `ENDS` is of alice's home. The last is of the app.
const fn is_of_alices(nth: usize) -> bool {
    nth + 1 != ENDS.len()
}

/// Whoever leaves before they read how something ended finds it as they come
/// back, until they close it. Nothing of it is shown while the device is locked,
/// nor before its home has them signed in again, and no session that ends or
/// begins takes it from them.
#[test]
fn how_something_ended_is_said_until_its_person_closes_it() {
    let locks = [
        DeviceState::Locked,
        DeviceState::Suspended,
        DeviceState::Unknown,
    ];
    for (state, (nth, tells)) in locks
        .into_iter()
        .flat_map(|it| (0..).zip(ENDS).map(move |tells| (it, tells)))
    {
        let (mut app, page) = tells();
        app.shown = Json::Null;
        app.enters(state);
        assert!(app.is_dark(), "{state:?}, {nth}: {}", app.shown);
        app.pass(3_600_000);
        app.enters(DeviceState::Suspended);
        assert!(app.is_dark(), "{state:?}, {nth}: {}", app.shown);
        app.enters(DeviceState::Unlocked);
        assert_eq!(app.is_dark(), is_of_alices(nth), "{state:?}, {nth}");
        app.connects("alice", ACT, 7);
        let page = after_a_lock(page);
        assert_eq!(app.shown["page"], page, "{state:?}, {nth}");
        let revoke = json!({"t": "revoke", "reason": "expired"});
        app.says("alice", &revoke);
        app.sent.get_mut("alice").unwrap().clear();
        app.connects("alice", ACT, 8);
        assert!(app.homes.surface.is_open());
        assert_eq!(app.shown["page"], page, "{state:?}, {nth}");
        app.closes();
        app.locks_for(1_000, 9);
        assert!(!app.homes.surface.is_open(), "{state:?}, {nth}: twice");
        assert!(!app.is_told_of_an_end(), "{state:?}, {nth}");
    }
}

/// It goes with whoever is signed in, in the app or at that home, and with the
/// home: whoever is there next is told nothing, whether it stood there or waited
/// behind a lock. What is of another home stays.
#[test]
fn how_something_ended_is_said_to_nobody_else() {
    let put_out = |app: &mut App, name: &str| {
        let socket = app.homes.homes[app.homes.at(&origin(name)).unwrap()].socket(Line::Device);
        let why = Closed {
            code: Close::StandingEnded.code(),
            reason: String::new(),
        };
        app.homes
            .closed(&origin(name), socket, Some(&why), app.now())
    };
    for (nth, tells) in (0..).zip(ENDS) {
        let is_of_alices = is_of_alices(nth);
        for is_locked in [false, true] {
            for (goes, stays_for_alice) in [("out", false), ("alice", !is_of_alices), ("bob", true)]
            {
                let (mut app, page) = tells();
                if is_locked {
                    app.enters(DeviceState::Locked);
                }
                let acts = match goes {
                    "out" => app.homes.sign_out(app.now()),
                    name => app.homes.remove(&origin(name), app.now()),
                };
                app.done(acts);
                assert_eq!(app.is_told_of_an_end(), stays_for_alice, "{nth}, {goes}");
                app.shown = Json::Null;
                app.enters(DeviceState::Unlocked);
                if is_locked && goes == "bob" {
                    app.connects("alice", ACT, 7);
                }
                if is_locked && stays_for_alice {
                    let page = after_a_lock(page);
                    assert_eq!(app.shown["page"], page, "{nth}, {goes}");
                }
            }
        }
        for (name, stays) in [("alice", !is_of_alices), ("bob", true)] {
            let (mut app, _) = tells();
            let acts = put_out(&mut app, name);
            app.done(acts);
            assert_eq!(app.is_told_of_an_end(), stays, "{nth}, put out by {name}");
        }
    }
}

/// A keyring that is locked ends every session and is no locked device: its
/// person is there, and how something ended stands before them. They are back
/// also where nobody told that the device is open again.
#[test]
fn a_locked_keyring_hides_nothing_of_how_something_ended() {
    for (nth, tells) in (0..).zip(ENDS) {
        let (mut app, page) = tells();
        let stood = app.shown.clone();
        app.enters(DeviceState::KeyLocked);
        assert!(app.homes.surface.is_open(), "{nth}");
        assert_eq!(app.shown, stood, "{nth}: it stands as it stood");
        app.shown = Json::Null;
        app.enters(DeviceState::Locked);
        assert!(app.is_dark(), "{nth}: {}", app.shown);
        app.watch.set(DeviceState::KeyLocked);
        app.pass(1);
        // Nobody is signed in at a home before the keyring is open.
        assert_eq!(app.is_dark(), is_of_alices(nth), "{nth}");
        app.enters(DeviceState::Unlocked);
        app.connects("alice", ACT, 7);
        assert_eq!(app.shown["page"], after_a_lock(page), "{nth}");
        app.closes();
        assert!(!app.is_told_of_an_end(), "{nth}");
    }
}

/// A device that its person takes off a home while it is locked, as one that was
/// stolen, shows nothing of what stood there: not while it is kept offline, and
/// not once the home says so.
#[test]
fn a_device_that_was_put_out_behind_a_lock_shows_nothing_of_that_home() {
    for (nth, tells) in (0..).zip(ENDS).filter(|(nth, _)| is_of_alices(*nth)) {
        let (mut app, _) = tells();
        app.shown = Json::Null;
        app.enters(DeviceState::Locked);
        app.pass(3_600_000);
        app.enters(DeviceState::Unlocked);
        app.pass(60_000);
        assert!(app.is_dark(), "{nth}: {}", app.shown);
        let socket = app.homes.homes[0].socket(Line::Device);
        let why = Closed {
            code: Close::StandingEnded.code(),
            reason: String::new(),
        };
        let acts = app
            .homes
            .closed(&origin("alice"), socket, Some(&why), app.now());
        app.done(acts);
        assert!(!app.is_told_of_an_end(), "{nth}");
    }
}

/// What came to an end while the device was locked is said once its person is
/// back, also where the app started behind the lock. What says that nothing can
/// be written is this computer's: it stays whoever signs out.
#[test]
fn what_ends_behind_a_lock_is_said_after_it() {
    let mut app = App::behind_a_lock();
    let acts = app
        .homes
        .begin(Ok(Kept::default()), Some(TO_NOTHING), app.now());
    app.done(acts);
    assert!(app.is_dark(), "{}", app.shown);
    app.enters(DeviceState::Unlocked);
    assert_eq!(app.shown["page"]["notice"], "not_finished");

    let mut app = App::live();
    app.enters(DeviceState::Locked);
    app.shown = Json::Null;
    app.comes_back_to_nothing();
    assert!(app.is_dark(), "{}", app.shown);
    // It was unlocked, and is locked again by the time that is heard.
    let acts = app.homes.device(DeviceState::Unlocked, app.now());
    app.done(acts);
    assert!(app.is_dark(), "{}", app.shown);
    app.enters(DeviceState::Unlocked);
    assert_eq!(app.shown["page"]["notice"], "not_finished");

    let mut app = App::live();
    let acts = app.homes.was_kept(false, app.now());
    app.done(acts);
    let page = json!({"page": "notice", "notice": "not_kept"});
    assert_eq!(app.shown["page"], page);
    let acts = app.homes.sign_out(app.now());
    app.done(acts);
    assert_eq!(app.shown["page"], page);
}

/// Whoever goes on from how something ended has read it: the form is one as any
/// other then, and closes with its session. Whoever had opened one hears that it
/// is over as the session ends, and what its page says stands on.
#[test]
fn a_form_that_goes_on_from_an_end_closes_with_its_session() {
    let (mut app, _) = App::stored(for_nothing());
    app.calls(1, "vault.list", &json!({}));
    app.locks_for(1_000, 2);
    assert!(!app.homes.surface.is_open(), "{}", app.shown);

    // Nor does one stay that has no words for a good end.
    let [_, (op, args, gives)] = plain();
    let mut app = App::live();
    opens(&mut app, "security");
    app.calls(1, op, &args);
    app.asking_falls();
    app.pass(250);
    app.answers("alice", op, &json!({"ok": gives}));
    assert_eq!(app.shown["page"]["done"]["op"], op);
    app.locks_for(1_000, 2);
    assert!(!app.homes.surface.is_open(), "{}", app.shown);

    // Whoever was away begins again from there in the session there is, and
    // that one's end closes the form.
    let (mut app, _) = App::stored(for_nothing());
    app.locks_for(1_000, 2);
    app.calls(1, "vault.list", &json!({}));
    app.answers("alice", "vault.list", &json!({"ok": {}}));
    assert_eq!(app.heard.pop().unwrap()["ok"], json!({}));
    app.locks_for(1_000, 3);
    assert!(!app.homes.surface.is_open(), "{}", app.shown);

    let (mut app, page) = ENDS[4]();
    app.told();
    app.locks_for(1_000, 2);
    assert_eq!(form_state(&mut app), Some("done".into()));
    assert_eq!(app.shown["page"], after_a_lock(page));
    app.closes();
    assert_eq!(form_state(&mut app), None, "it was told already");
}

/// What is said this once stands on where the page ends that says it, also while
/// another call of that page is under way: that is said on a page of its own.
#[test]
fn what_is_said_once_gives_way_to_nothing_that_is_at_work() {
    let [(invites, args, gives), (ends, session, _)] = plain();
    let mut app = App::live();
    opens(&mut app, "security");
    app.calls(1, ends, &session);
    app.calls(2, invites, &args);
    app.answers("alice", invites, &json!({"ok": gives}));
    app.asking_falls();
    app.pass(250);
    assert_eq!(app.shown["page"]["done"]["ok"], gives);
    let no = Refusal::new(Class::Forbidden, Reason::new("no"), "No.");
    app.answers("alice", ends, &refusal(no));
    let mut said = Vec::new();
    while app.homes.surface.is_open() {
        said.push(app.shown["page"]["done"]["op"].clone());
        app.closes();
    }
    said.sort_by_key(ToString::to_string);
    assert_eq!(said, [invites, ends]);
}
