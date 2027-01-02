// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use serde_json::{Value as Json, json};

use super::page::{HomeRow, SignInPage};
use super::port::AccountFace;
use super::*;
use crate::keys::{ATTENDED_MS, Holder as _, HolderError, Presence as _};
use crate::lock::DeviceState;
use crate::outside::Clock as _;
use crate::sync::State;
use crate::testkit::{
    FakeClock, FakeDraw, FakeHolder, FakeLockWatch, FakePresence, confirm_signing, signed_in,
    wait_for,
};

fn home(name: &str) -> Home {
    Home::parse(&format!("https://{name}.example")).unwrap()
}

fn place(name: &str) -> Place {
    Place {
        home: home(name),
        at: home(name),
        epoch: 1,
        face: HomeFace {
            name: name.to_owned(),
            origin: format!("https://{name}.example"),
            account: AccountFace {
                id: "per_1".to_owned(),
                name: Some("alice".to_owned()),
            },
        },
    }
}

fn card_id(nth: u8) -> CardId {
    CardId::mint(1, [nth; 10])
}

fn card_of(nth: u8, change: Json) -> Card {
    let mut card = json!({"card": card_id(nth).to_string(), "revision": 0, "kind": "line",
        "state": "open", "title": format!("Card {nth}"), "facts": [],
        "verdicts": ["deny", "allow_once"]});
    for (name, value) in change.as_object().unwrap() {
        card[name] = value.clone();
    }
    Card::read(&prima::json::read(card.to_string().as_bytes()).unwrap()).unwrap()
}

fn line(nth: u8) -> Card {
    card_of(nth, json!({}))
}

/// A card alice's home asks a signature with.
fn confirmation(nth: u8) -> Card {
    let signing = confirm_signing(&home("alice"), "Store", nth);
    let kind = "fresh_confirmation";
    card_of(
        nth,
        json!({"kind": kind, "verdicts": ["cancel", "sign"], "signing": signing}),
    )
}

/// A surface whose window has the front as it is there, and whose document listens,
/// with a device and its person.
struct Desk {
    surface: Surface,
    clock: Arc<FakeClock>,
    watch: Arc<FakeLockWatch>,
    holder: Arc<FakeHolder>,
    presence: FakePresence,
    keys: Keys,
    instance: u64,
    /// The last presentation's, as its document was told it.
    token: String,
    /// The last arming it was told of.
    arm: u64,
    /// What the last presentation shows, as its document was told it.
    shown: Json,
    /// Every prompt that was asked for.
    prompts: Vec<CardFace>,
    /// Whose card it was that was answered last.
    answered: Option<Home>,
}

impl Desk {
    fn new() -> Self {
        let clock = Arc::new(FakeClock::at(1_000));
        let watch = Arc::new(FakeLockWatch::unlocked());
        let holder = Arc::new(FakeHolder::new([3; 32], watch.clone()));
        let keys = signed_in(&holder, &watch);
        Self {
            surface: Surface::new(Arc::new(FakeDraw::default())),
            presence: FakePresence::new(clock.clone()),
            clock,
            watch,
            holder,
            keys,
            instance: 0,
            token: String::new(),
            arm: 0,
            shown: Json::Null,
            prompts: Vec::new(),
            answered: None,
        }
    }

    /// With `card` of alice's presented. One to sign is of a call made in
    /// this app: begun elsewhere it would wait to be taken up.
    fn showing(card: Card) -> Self {
        let mut desk = Self::new();
        if card.is_signed() {
            let now = desk.now();
            assert!(
                desk.surface
                    .own(&home("alice"), card.id, Waits::default(), now)
                    .is_empty()
            );
        }
        assert_eq!(desk.card("alice", card), ["shown"]);
        desk
    }

    fn now(&self) -> Steady {
        self.clock.now().steady
    }

    /// What `acts` came to, each in a word, once its document listens.
    fn heard(&mut self, acts: Vec<Act>) -> Vec<String> {
        let mut heard = Vec::new();
        for act in acts {
            let word = match act {
                Act::Begins => "begins".to_owned(),
                Act::Create(instance) => {
                    self.instance = instance;
                    let now = self.now();
                    assert!(self.surface.has_front(true, now).is_none());
                    let acts = self.surface.listen(instance, now);
                    heard.extend(self.heard(acts));
                    continue;
                }
                // The platform says so, and whatever waited is shown then.
                Act::Destroy(instance) => {
                    heard.push("destroyed".to_owned());
                    let now = self.now();
                    let acts = self.surface.gone(instance, now);
                    heard.extend(self.heard(acts));
                    continue;
                }
                Act::Unmade => "unmade".to_owned(),
                Act::Tell(told) => match self.told(&told) {
                    Some(word) => word,
                    None => continue,
                },
                Act::Open(_) => continue,
                Act::Settle(settle) => {
                    self.answered = Some(settle.home.clone());
                    let signed = if settle.signed.is_some() {
                        " signed"
                    } else {
                        ""
                    };
                    format!("settle {:?}{signed}", settle.verdict)
                }
                Act::Prompt(face) => {
                    self.prompts.push(face);
                    "prompt".to_owned()
                }
                Act::EndPrompt(_) => "end prompt".to_owned(),
                Act::Submitted { submit, .. } => format!("submitted {submit:?}"),
                Act::Call { op, .. } => format!("call {op}"),
                Act::Looks { name, .. } => format!("looks {name}"),
                Act::Copy { .. } => "copy".to_owned(),
                Act::Visit { .. } => "visit".to_owned(),
                Act::SignOut { .. } => "sign out".to_owned(),
                Act::Remove { device, .. } => format!("remove {device}"),
                Act::Answered { yes, .. } => format!("answered {yes}"),
                Act::Closed { .. } => "unanswered".to_owned(),
                Act::Anew { .. } => continue,
            };
            heard.push(word);
        }
        heard
    }

    fn told(&mut self, told: &ToSystem) -> Option<String> {
        let written: Json = serde_json::from_str(&told.write()).unwrap();
        Some(match told {
            ToSystem::Card { showing, .. }
            | ToSystem::Page { showing, .. }
            | ToSystem::Ask { showing, .. } => {
                self.token.clone_from(&showing.token);
                self.arm = 0;
                self.shown = written;
                "shown".to_owned()
            }
            ToSystem::Arm { token, nth } => {
                assert_eq!(*token, self.token);
                assert_eq!(*nth, self.arm + 1);
                self.arm = *nth;
                "armed".to_owned()
            }
            ToSystem::Hold { token } => {
                assert_eq!(*token, self.token);
                "held".to_owned()
            }
            ToSystem::Wait { .. } => "wait".to_owned(),
            ToSystem::Signed { .. } => "signed".to_owned(),
            ToSystem::Leaves { .. } => "leaves".to_owned(),
            ToSystem::Say { field, refusal, .. } => match field {
                Some(field) => format!("say {field}"),
                None => format!("say: {}", refusal.refusal().reason.as_str()),
            },
            ToSystem::Ret { id, came, .. } => match came {
                form::Came::Ok { .. } => format!("ret {id}"),
                form::Came::Refused { refusal } => {
                    format!("ret {id}: {}", refusal.refusal().reason.as_str())
                }
            },
            ToSystem::Changes { lost, .. } => format!("changes {lost}"),
            ToSystem::Close { why, .. } => {
                let why = serde_json::to_value(why).unwrap();
                let why = why.as_str().unwrap();
                (why != "replaced").then(|| format!("closed {why}"))?
            }
        })
    }

    fn card(&mut self, name: &str, card: Card) -> Vec<String> {
        let now = self.now();
        let acts = self.surface.card(place(name), card, now);
        self.heard(acts)
    }

    fn pass(&mut self, ms: Millis) -> Vec<String> {
        self.clock.pass(ms);
        let now = self.now();
        let acts = self.surface.tick(now);
        self.heard(acts)
    }

    fn arm(&mut self) {
        assert_eq!(self.pass(GUARD_MS), ["armed"]);
    }

    /// Its window moved, was sized or covered.
    fn disturbed(&mut self) -> Option<String> {
        let told = self.surface.disturbed(self.now())?;
        self.told(&told)
    }

    /// Its window has the front now, or another has it.
    fn has_front(&mut self, is: bool) -> Option<String> {
        let told = self.surface.has_front(is, self.now())?;
        self.told(&told)
    }

    /// The document says so, under the last arming it was told of where it says none.
    fn respond(&mut self, mut message: Json) -> Vec<String> {
        if message.get("arm").is_none() {
            message["arm"] = self.arm.into();
        }
        let (instance, now) = (self.instance, self.now());
        let command = match message["t"].as_str().unwrap() {
            "verdict" => Command::SystemVerdict,
            "submit" => Command::SystemSubmit,
            "answer" => Command::SystemAnswer,
            "call" | "typed" => Command::SystemCall,
            _ => Command::SystemClosed,
        };
        let text = Zeroizing::new(message.to_string());
        let acts = self.surface.respond(instance, command, text, now);
        self.heard(acts)
    }

    /// The surface ends by itself.
    fn falls(&mut self) -> Vec<String> {
        let (instance, now) = (self.instance, self.now());
        let acts = self.surface.gone(instance, now);
        self.heard(acts)
    }

    /// The person closes its window, which goes by that.
    fn dismisses(&mut self) -> Vec<String> {
        let acts = self.surface.dismissed(self.instance, self.now());
        let mut heard = self.heard(acts);
        heard.extend(self.falls());
        heard
    }

    /// The document says `closed` of what is presented.
    fn closed(&mut self) -> Vec<String> {
        let token = self.token.clone();
        self.respond(json!({"t": "closed", "token": token}))
    }

    fn verdict(&mut self, verdict: &str) -> Vec<String> {
        let token = self.token.clone();
        self.respond(json!({"t": "verdict", "token": token, "verdict": verdict}))
    }

    fn submit(&mut self, submit: Json) -> Vec<String> {
        let token = self.token.clone();
        self.respond(json!({"t": "submit", "token": token, "submit": submit}))
    }

    /// The person's answer to the last prompt.
    fn attends(&mut self) -> Vec<String> {
        let face = self.prompts.pop().unwrap();
        let presence = wait_for(self.presence.confirm(&face));
        let now = self.now();
        let acts = self
            .surface
            .decided(face.decision, presence, &self.keys, now);
        self.heard(acts)
    }

    fn settled(&mut self, nth: u8, came: Result<(), GateRejection>) -> Vec<String> {
        let now = self.now();
        let of = self.answered.clone().unwrap_or_else(|| home("alice"));
        let acts = self.surface.settled(&of, card_id(nth), came, now);
        self.heard(acts)
    }

    fn locks(&mut self) -> Vec<String> {
        self.watch.enter(DeviceState::Locked);
        assert!(!self.keys.is_unlocked());
        let now = self.now();
        let mut acts = self.surface.locked(true, now);
        acts.extend(self.surface.undecided(now));
        self.heard(acts)
    }

    fn page(&mut self, page: Page) -> u64 {
        let now = self.now();
        let (number, acts) = self.surface.queue_page(None, page, now);
        assert_eq!(self.heard(acts), ["shown"]);
        number
    }
}

#[test]
fn a_verdict_settles_the_card_that_was_shown() {
    let mut desk = Desk::showing(line(1));
    desk.arm();
    assert_eq!(desk.verdict("allow_once"), ["settle AllowOnce"]);
    // Its token is spent.
    assert!(desk.verdict("allow_once").is_empty());
    assert!(desk.verdict("deny").is_empty());
    assert_eq!(desk.settled(1, Ok(())), ["closed answered", "destroyed"]);
    assert!(!desk.surface.is_open());
}

#[test]
fn nothing_counts_until_the_guard_has_passed() {
    let mut desk = Desk::showing(line(1));
    assert!(desk.verdict("allow_once").is_empty());
    assert!(desk.pass(GUARD_MS - 1).is_empty());
    assert!(desk.verdict("allow_once").is_empty());
    assert_eq!(desk.pass(1), ["armed"]);
    // What was dropped spent nothing.
    assert_eq!(desk.verdict("allow_once"), ["settle AllowOnce"]);
}

#[test]
fn a_transition_disarms() {
    let mut desk = Desk::showing(line(1));
    desk.pass(GUARD_MS - 1);
    assert_eq!(desk.disturbed(), None);
    assert!(desk.pass(GUARD_MS - 1).is_empty());
    assert_eq!(desk.pass(1), ["armed"]);
    assert_eq!(desk.disturbed().as_deref(), Some("held"));
    assert_eq!(desk.disturbed(), None, "it is told once");
    assert!(desk.verdict("deny").is_empty());
    desk.arm();
    assert_eq!(desk.verdict("deny"), ["settle Deny"]);
}

#[test]
fn nothing_counts_while_another_window_is_in_front() {
    let mut desk = Desk::showing(line(1));
    // It went before the guard was over, and after.
    for held in [None, Some("held")] {
        assert_eq!(desk.has_front(false).as_deref(), held);
        assert!(desk.pass(60_000).is_empty());
        assert!(desk.verdict("allow_once").is_empty());
        assert_eq!(desk.surface.due(), None, "no time arms it");
        // What changes meanwhile arms it no sooner.
        assert_eq!(desk.disturbed(), None);
        assert!(desk.pass(GUARD_MS).is_empty());
        assert_eq!(desk.has_front(true), None);
        assert!(desk.pass(GUARD_MS - 1).is_empty());
        assert!(desk.verdict("allow_once").is_empty());
        assert_eq!(desk.pass(1), ["armed"]);
    }
    // However short it was away.
    assert_eq!(desk.has_front(false).as_deref(), Some("held"));
    assert_eq!(desk.has_front(true), None);
    assert!(desk.verdict("allow_once").is_empty());
    desk.arm();
    // Nothing is set aside either, and what comes next is held too.
    desk.has_front(false);
    desk.card("bob", line(2));
    assert!(desk.closed().is_empty());
    desk.has_front(true);
    desk.arm();
    assert_eq!(desk.closed(), ["closed answered", "shown"]);
    assert_eq!(desk.has_front(false), None);
    assert!(desk.pass(60_000).is_empty());
    assert!(desk.verdict("allow_once").is_empty());
    desk.has_front(true);
    desk.arm();
    assert_eq!(desk.verdict("allow_once"), ["settle AllowOnce"]);
}

/// What happens next to a card that is asked.
#[derive(Debug, Clone, Copy)]
enum Happens {
    /// Another window comes to the front, and the host hears of it.
    Goes,
    /// Its own has the front again.
    Comes,
    /// The guard's time passes.
    Passes,
    /// The next thing that the host said comes to the document.
    Hears,
    /// Its person presses, and the document sends that where it may.
    Presses,
    /// The next thing that the document said comes to the host.
    Arrives,
}

const HAPPENS: [Happens; 6] = [
    Happens::Goes,
    Happens::Comes,
    Happens::Passes,
    Happens::Hears,
    Happens::Presses,
    Happens::Arrives,
];

/// A card and its person, with all that is on its way between the host and the
/// document.
struct OnTheWay {
    surface: Surface,
    instance: u64,
    now: Steady,
    token: String,
    /// Since when its window has the front, in truth.
    since: Option<Steady>,
    told: VecDeque<ToSystem>,
    said: VecDeque<(String, bool)>,
    /// What the document knows: under which arming it may answer, and the last there
    /// was.
    is_armed: bool,
    arm: u64,
    /// Whether the press was one to count whose answer the host took.
    taken: Option<bool>,
}

impl OnTheWay {
    /// One that may be answered, as its document knows.
    fn new() -> Self {
        let mut surface = Surface::new(Arc::new(FakeDraw::default()));
        let acts = surface.card(place("alice"), line(1), 0);
        let [Act::Create(instance)] = acts[..] else {
            panic!("{acts:?}");
        };
        surface.has_front(true, 0);
        let acts = surface.listen(instance, 0);
        let [.., Act::Tell(ToSystem::Card { showing, .. })] = &acts[..] else {
            panic!("{acts:?}");
        };
        let mut it = Self {
            token: showing.token.clone(),
            surface,
            instance,
            now: 0,
            since: Some(0),
            told: VecDeque::new(),
            said: VecDeque::new(),
            is_armed: false,
            arm: 0,
            taken: None,
        };
        it.goes_on(Happens::Passes);
        it.goes_on(Happens::Hears);
        assert!(it.is_armed);
        it
    }

    fn goes_on(&mut self, next: Happens) {
        match next {
            Happens::Goes | Happens::Comes => {
                let is = matches!(next, Happens::Comes);
                if is != self.since.is_some() {
                    self.since = is.then_some(self.now);
                    self.told.extend(self.surface.has_front(is, self.now));
                }
            }
            Happens::Passes => {
                self.now += GUARD_MS;
                let acts = self.surface.tick(self.now);
                self.told.extend(acts.into_iter().map(|act| match act {
                    Act::Tell(told) => told,
                    other => panic!("{other:?}"),
                }));
            }
            Happens::Hears => match self.told.pop_front() {
                Some(ToSystem::Arm { nth, .. }) => (self.is_armed, self.arm) = (true, nth),
                Some(ToSystem::Hold { .. }) => self.is_armed = false,
                Some(other) => panic!("{other:?}"),
                None => {}
            },
            Happens::Presses if self.is_armed => {
                let counts = self.since.is_some_and(|at| self.now >= at + GUARD_MS);
                let (token, arm) = (&self.token, self.arm);
                let said = json!({"t": "verdict", "token": token, "arm": arm, "verdict": "deny"});
                self.said.push_back((said.to_string(), counts));
            }
            Happens::Presses => {}
            Happens::Arrives => {
                if let Some((said, counts)) = self.said.pop_front() {
                    let command = Command::SystemVerdict;
                    let text = Zeroizing::new(said);
                    let acts = self.surface.respond(self.instance, command, text, self.now);
                    let is_taken = matches!(acts[..], [Act::Settle(_)]);
                    assert!(is_taken || acts.is_empty(), "{acts:?}");
                    self.taken = self.taken.or(is_taken.then_some(counts));
                }
            }
        }
    }
}

/// However late anything arrives: an answer counts where its person pressed on a card
/// that had stood before them, and there is always one that they can give.
#[test]
fn no_press_counts_too_early_in_any_order_and_one_always_can() {
    const MANY: u32 = 6;
    let every = HAPPENS.len().pow(MANY);
    for nth in 0..every {
        let order = (0..MANY).map(|at| HAPPENS[nth / HAPPENS.len().pow(at) % HAPPENS.len()]);
        let order: Vec<Happens> = order.collect();
        let mut card = OnTheWay::new();
        for next in &order {
            card.goes_on(*next);
        }
        assert_ne!(
            card.taken,
            Some(false),
            "it was pressed too early: {order:?}"
        );
        // All that is on its way arrives, and they press once more.
        card.goes_on(Happens::Comes);
        card.goes_on(Happens::Passes);
        while !card.told.is_empty() {
            card.goes_on(Happens::Hears);
        }
        card.goes_on(Happens::Presses);
        while !card.said.is_empty() {
            card.goes_on(Happens::Arrives);
        }
        assert!(card.taken.is_some(), "nobody can answer: {order:?}");
    }
}

/// A window that was made just now is in front once the system says so.
#[test]
fn another_window_has_not_the_front_of_the_one_before() {
    for is_closed in [false, true] {
        let mut desk = Desk::showing(line(1));
        desk.arm();
        let instance = desk.instance;
        let now = desk.now();
        if is_closed {
            desk.surface.dismissed(instance, now);
        }
        let acts = desk.surface.gone(instance, now);
        assert!(!desk.surface.is_in_front());
        let Some(Act::Create(instance)) = acts.into_iter().next_back() else {
            continue;
        };
        desk.instance = instance;
        let acts = desk.surface.listen(instance, now);
        assert_eq!(desk.heard(acts), ["shown"]);
        assert!(desk.pass(60_000).is_empty());
        assert!(desk.verdict("allow_once").is_empty());
        desk.has_front(true);
        desk.arm();
    }
}

#[test]
fn a_press_counts_whole_and_while_armed() {
    use Input::{Down, Up};
    use Verdict::{AllowOnce, Deny};
    let down = |on| Down { on, repeats: false };
    let repeat = |on| Down { on, repeats: true };
    let pressed = |before: &[Input], after: &[Input]| {
        let mut desk = Desk::showing(line(1));
        before.iter().for_each(|it| desk.surface.input(*it));
        desk.arm();
        after.iter().for_each(|it| desk.surface.input(*it));
        !desk.verdict("allow_once").is_empty()
    };
    assert!(pressed(&[], &[down(AllowOnce), Up { on: AllowOnce }]));
    assert!(pressed(
        &[],
        &[down(AllowOnce), repeat(AllowOnce), Up { on: AllowOnce }]
    ));
    // One that was spoiled can be made again.
    let again = [Up { on: AllowOnce }, down(AllowOnce), Up { on: AllowOnce }];
    assert!(pressed(&[down(AllowOnce)], &again));
    for (why, before, after) in [
        ("held as it armed", &[down(AllowOnce)][..], &[][..]),
        (
            "begun before it armed",
            &[down(AllowOnce)],
            &[Up { on: AllowOnce }],
        ),
        (
            "a key that repeats",
            &[],
            &[repeat(AllowOnce), Up { on: AllowOnce }],
        ),
        (
            "a held key that repeats",
            &[down(AllowOnce)],
            &[repeat(AllowOnce), Up { on: AllowOnce }],
        ),
        ("not let go", &[], &[down(AllowOnce)]),
        ("let go elsewhere", &[], &[down(AllowOnce), Up { on: Deny }]),
        ("begun elsewhere", &[], &[down(Deny), Up { on: AllowOnce }]),
        ("of another control", &[], &[down(Deny), Up { on: Deny }]),
    ] {
        assert!(!pressed(before, after), "{why}");
    }
    // One that spans a transition is none, though the guard has passed again.
    let mut desk = Desk::showing(line(1));
    desk.arm();
    desk.surface.input(down(AllowOnce));
    desk.disturbed();
    desk.arm();
    desk.surface.input(Up { on: AllowOnce });
    assert!(desk.verdict("allow_once").is_empty());
}

#[test]
fn a_response_is_held_to_its_presentation() {
    let mut desk = Desk::showing(line(1));
    desk.arm();
    let token = desk.token.clone();
    let verdict = json!({"t": "verdict", "token": token, "arm": 1, "verdict": "deny"});
    for (why, message) in [
        (
            "a token that is none",
            json!({"t": "verdict", "token": "x", "verdict": "deny"}),
        ),
        ("no token", json!({"t": "verdict", "verdict": "deny"})),
        (
            "a verdict it does not offer",
            json!({"t": "verdict", "token": token, "verdict": "allow_always"}),
        ),
        (
            "a sign it does not offer",
            json!({"t": "verdict", "token": token, "verdict": "sign"}),
        ),
        (
            "a word that is none",
            json!({"t": "verdict", "token": token, "verdict": "yes"}),
        ),
        (
            "more than it says",
            json!({"t": "verdict", "token": token, "verdict": "deny", "card": 1}),
        ),
        (
            "a question's answer",
            json!({"t": "answer", "token": token, "yes": true}),
        ),
        (
            "a page's",
            json!({"t": "submit", "token": token, "submit": {}}),
        ),
    ] {
        assert!(desk.respond(message).is_empty(), "{why}");
    }
    // Another document's, with the very token.
    let now = desk.now();
    let text = || Zeroizing::new(verdict.to_string());
    let other = desk.instance + 1;
    assert!(
        desk.surface
            .respond(other, Command::SystemVerdict, text(), now)
            .is_empty()
    );
    // By a command that is not its own, with the very token.
    let instance = desk.instance;
    for command in [Command::SystemSubmit, Command::SystemClosed] {
        let acts = desk.surface.respond(instance, command, text(), now);
        assert!(acts.is_empty(), "{command:?}");
    }
    assert_eq!(desk.respond(verdict.clone()), ["settle Deny"]);
    // A token of the presentation before is good for nothing in the next.
    desk.card("alice", line(2));
    assert_eq!(desk.settled(1, Ok(())), ["closed answered", "shown"]);
    desk.arm();
    assert_ne!(desk.token, token);
    assert!(desk.respond(verdict).is_empty());
}

#[test]
fn a_sign_is_made_once_with_its_person_there() {
    let mut desk = Desk::showing(confirmation(1));
    desk.arm();
    assert_eq!(desk.verdict("sign"), ["wait", "prompt"]);
    // The token is spent: neither it nor another verdict does anything.
    assert!(desk.verdict("sign").is_empty());
    assert!(desk.verdict("cancel").is_empty());
    assert_eq!(desk.disturbed(), None);
    let now = desk.now();
    let face = desk.prompts.pop().unwrap();
    assert_eq!((&*face.title, &*face.called()), ("Card 1", "“Card 1”"));
    let (one, two) = (Attended::granted(&face, now), Attended::granted(&face, now));
    let acts = desk
        .surface
        .decided(face.decision, Ok(one), &desk.keys, now);
    let [Act::Tell(ToSystem::Signed { .. }), Act::Settle(settle)] = &acts[..] else {
        panic!("{acts:?}");
    };
    assert_eq!(
        (settle.card, settle.revision, settle.verdict),
        (card_id(1), 0, Verdict::Sign)
    );
    assert_eq!((&settle.home, settle.epoch), (&home("alice"), 1));
    let signed = settle.signed.as_ref().unwrap();
    assert!(prima::identity::sign_in::parse_fragment(signed).is_ok());
    // Consumed: a second presence, or the same decision again, signs nothing.
    assert!(
        desk.surface
            .decided(face.decision, Ok(two), &desk.keys, now)
            .is_empty()
    );
    let late = Attended::granted(&face, now);
    let record = ConfirmRecord::read(&confirm_signing(&home("alice"), "Store", 1), &home("alice"));
    assert_eq!(
        late.spend(&record.unwrap(), now),
        Err(HolderError::Cancelled)
    );
    // A call of this app waits for it: it stands for what comes of that.
    assert!(desk.settled(1, Ok(())).is_empty());
    assert_eq!(desk.pass(CARRIED_MS), ["closed answered", "destroyed"]);
}

#[test]
fn a_prompt_that_fails_shows_the_card_anew_and_says_why() {
    for (error, says) in [
        (PresenceError::Cancelled, "say: not_answered"),
        (PresenceError::Failed, "say: not_recognized"),
        (PresenceError::LockedOut, "say: locked_out"),
        (PresenceError::Unavailable, "say: no_presence"),
    ] {
        let mut desk = Desk::showing(confirmation(1));
        desk.arm();
        desk.verdict("sign");
        let spent = desk.token.clone();
        desk.presence.fails(error);
        assert_eq!(desk.attends(), ["shown", says], "{error:?}");
        assert_ne!(desk.token, spent);
        assert!(desk.verdict("sign").is_empty(), "it is guarded again");
        desk.arm();
        assert_eq!(desk.verdict("sign"), ["wait", "prompt"]);
        assert_eq!(desk.attends(), ["signed", "settle Sign signed"]);
    }
}

/// Nobody is sent to a browser that has no way there.
#[test]
fn where_to_sign_instead_is_where_the_home_is_reached() {
    let says = |home: &str| {
        unattended(PresenceError::Unavailable, home)
            .refusal()
            .message
            .clone()
    };
    assert!(says("https://alice.example").contains("in your browser"));
    let linked = says("http://h-g4hdczs3qsndbmrid2bgpe6mfp.localhost:4000");
    assert!(linked.contains("another device") && !linked.contains("browser"));
}

#[test]
fn a_key_that_does_not_open_shows_the_card_anew_and_says_so() {
    let mut desk = Desk::showing(confirmation(1));
    desk.arm();
    desk.verdict("sign");
    desk.holder.destroy_device().unwrap();
    assert_eq!(desk.attends(), ["shown", "say: key_not_opened"]);
}

/// Whatever ends a decision, a presence that comes after signs nothing.
#[test]
fn a_decision_that_is_over_never_signs() {
    type Ends = fn(&mut Desk) -> Vec<String>;
    let state = |state: &'static str| {
        move |desk: &mut Desk| {
            let card = card_of(1, json!({"revision": 1, "state": state, "verdicts": []}));
            desk.card("alice", card)
        }
    };
    let (settled, expired, withdrawn) = (state("settled"), state("expired"), state("withdrawn"));
    let over: Ends = |desk| {
        let now = desk.now();
        let acts = desk.surface.over(&home("alice"), true, now);
        desk.heard(acts)
    };
    let gone: Ends = |desk| {
        let now = desk.now();
        let acts = desk.surface.gone(desk.instance, now);
        desk.heard(acts)
    };
    type End<'a> = &'a dyn Fn(&mut Desk) -> Vec<String>;
    let cases: [(&str, End<'_>, &[&str]); 6] = [
        (
            "settled elsewhere",
            &settled,
            &["end prompt", "closed settled_elsewhere", "shown"],
        ),
        (
            "expired",
            &expired,
            &["end prompt", "closed expired", "shown"],
        ),
        (
            "withdrawn",
            &withdrawn,
            &["end prompt", "closed withdrawn", "shown"],
        ),
        ("revoked", &over, &["end prompt", "closed revoked", "shown"]),
        ("the surface is gone", &gone, &["end prompt"]),
        (
            "locked",
            &Desk::locks,
            &["end prompt", "shown", "say: not_answered"],
        ),
    ];
    for (why, end, heard) in cases {
        let mut desk = Desk::showing(confirmation(1));
        desk.arm();
        desk.verdict("sign");
        assert_eq!(end(&mut desk), heard, "{why}");
        desk.watch.enter(DeviceState::Unlocked);
        assert!(desk.attends().is_empty(), "{why}");
    }
}

/// Its home alone says that a card is over. Until then whoever takes their
/// time over the system's prompt has it before them.
#[test]
fn a_person_takes_as_long_as_the_card_may_be_answered() {
    let mut desk = Desk::showing(confirmation(1));
    desk.arm();
    desk.verdict("sign");
    assert_eq!(desk.surface.due(), None);
    assert!(desk.pass(5 * 60_000).is_empty());
    assert_eq!(desk.attends(), ["signed", "settle Sign signed"]);
}

/// The presence itself is good for a while and no longer, as where the device
/// slept before the host was told of it.
#[test]
fn a_presence_that_is_told_too_late_signs_nothing_and_that_is_said() {
    let mut desk = Desk::showing(confirmation(1));
    desk.arm();
    desk.verdict("sign");
    let face = desk.prompts.pop().unwrap();
    let there = Attended::granted(&face, desk.now());
    desk.clock.pass(ATTENDED_MS);
    let now = desk.now();
    let acts = desk
        .surface
        .decided(face.decision, Ok(there), &desk.keys, now);
    assert_eq!(desk.heard(acts), ["shown", "say: presence_expired"]);
}

/// What became of the prompt is said by the card however often it is
/// presented anew, until its person answers it.
#[test]
fn a_card_says_that_nobody_answered_until_it_is_answered() {
    let mut desk = Desk::showing(confirmation(1));
    desk.arm();
    desk.verdict("sign");
    desk.presence.fails(PresenceError::Cancelled);
    assert_eq!(desk.attends(), ["shown", "say: not_answered"]);
    // Its surface ends by itself, and another is made.
    let now = desk.now();
    let acts = desk.surface.gone(desk.instance, now);
    assert!(desk.heard(acts).is_empty());
    let until = desk.surface.due().unwrap();
    assert_eq!(desk.pass(until - now), ["shown", "say: not_answered"]);
    // Whoever does not find the system's window closes this one, and has the
    // card again.
    desk.arm();
    desk.verdict("sign");
    let again = ["end prompt", "shown", "say: not_answered"];
    assert_eq!(desk.dismisses(), again);
    desk.arm();
    assert_eq!(desk.verdict("sign"), ["wait", "prompt"]);
    assert_eq!(desk.attends(), ["signed", "settle Sign signed"]);
    let busy = Err(refused(Class::Unavailable, "busy", "Not now."));
    assert_eq!(desk.settled(1, busy), ["shown", "say: busy"]);
}

#[test]
fn a_card_says_that_what_was_filled_in_goes_with_it() {
    let mut desk = Desk::new();
    let waits = Waits {
        filled: true,
        ..Waits::default()
    };
    let now = desk.now();
    let acts = desk.surface.own(&home("alice"), card_id(1), waits, now);
    assert!(desk.heard(acts).is_empty());
    assert_eq!(desk.card("alice", confirmation(1)), ["shown"]);
    assert_eq!(desk.shown["filled"], true);
    // One in its place that was asked for by nothing filled in does not.
    let expired = json!({"revision": 1, "state": "expired", "verdicts": []});
    desk.card("alice", card_of(1, expired));
    let desk = Desk::showing(confirmation(2));
    assert_eq!(desk.shown.get("filled"), None);
}

#[test]
fn a_presence_that_comes_as_the_device_locks_signs_nothing() {
    let mut desk = Desk::showing(confirmation(1));
    desk.arm();
    desk.verdict("sign");
    // Nobody has told the surface yet: the key itself refuses.
    desk.watch.set(DeviceState::Locked);
    assert_eq!(desk.attends(), ["shown"]);
}

#[test]
fn a_card_is_signed_for_the_home_that_asks_alone() {
    // Alice's record, on a card of bob's home.
    let mut desk = Desk::new();
    assert!(desk.card("bob", confirmation(1)).is_empty());
    let now = desk.now();
    let acts = desk.surface.resume(now);
    assert_eq!(desk.heard(acts), ["shown"]);
    desk.arm();
    assert_eq!(desk.verdict("sign"), ["say: unreadable_record"]);
    assert!(desk.prompts.is_empty());
    assert_eq!(desk.verdict("cancel"), ["settle Cancel"]);
    // One that names something to sign that is no record. One that names
    // nothing, and a kind that is not signed, are no cards (`card`).
    let change =
        json!({"kind": "fresh_confirmation", "verdicts": ["sign"], "signing": "eyJhIjoxfQ"});
    let mut desk = Desk::showing(card_of(1, change));
    desk.arm();
    assert_eq!(desk.verdict("sign"), ["say: unreadable_record"]);
}

#[test]
fn a_card_that_offers_no_answer_here_is_not_asked() {
    let mut desk = Desk::new();
    let unanswerable = |nth| card_of(nth, json!({"kind": "news", "verdicts": []}));
    assert!(desk.card("alice", unanswerable(1)).is_empty());
    assert_eq!(desk.surface.waiting(&home("alice")), 0);
    // Nor any longer, once it offers none.
    let mut desk = Desk::showing(line(1));
    let answerless = card_of(1, json!({"verdicts": [], "revision": 1}));
    assert_eq!(
        desk.card("alice", answerless),
        ["closed withdrawn", "shown"]
    );
    assert_eq!(desk.shown["page"]["notice"], "card");
}

/// A card that goes as its person looks at it says where it was answered, with
/// what, and what is so still. What they answered here they know.
#[test]
fn a_card_that_was_called_off_elsewhere_says_where_and_what_is_so_still() {
    let undone = "\u{201c}tomas-pc\u{201d} is still not let in here.";
    let on = json!({"kind": "device", "name": "home-pc"});
    let over = json!({"revision": 1, "state": "settled", "verdicts": [], "verdict": "deny",
        "answered_on": on, "undone": undone});
    let mut desk = Desk::showing(line(1));
    let ends = desk.card("alice", card_of(1, over.clone()));
    assert_eq!(ends, ["closed settled_elsewhere", "shown"]);
    let page = &desk.shown["page"];
    assert_eq!(
        (&page["notice"], &page["why"]),
        (&json!("card"), &json!("settled_elsewhere"))
    );
    assert_eq!(
        (&page["verdict"], &page["answered_on"], &page["undone"]),
        (&json!("deny"), &on, &json!(undone))
    );

    let mut desk = Desk::showing(line(1));
    desk.arm();
    desk.verdict("deny");
    assert_eq!(
        desk.card("alice", card_of(1, over)),
        ["closed answered", "destroyed"]
    );
}

/// Whatever else is at work may ask as much as it likes: what a call made here
/// waits for is asked next.
#[test]
fn ones_own_card_is_asked_before_what_anything_else_asks() {
    let mut desk = Desk::showing(line(1));
    for nth in 2..40 {
        desk.card("alice", line(nth));
    }
    let now = desk.now();
    let own = confirmation(40);
    let acts = desk
        .surface
        .own(&home("alice"), own.id, Waits::default(), now);
    assert!(desk.heard(acts).is_empty());
    assert!(
        desk.card("alice", own).is_empty(),
        "nothing is taken from under a hand"
    );
    desk.arm();
    desk.verdict("deny");
    desk.settled(1, Ok(()));
    assert_eq!(desk.shown["card"]["card"], card_id(40).to_string());
    desk.arm();
    desk.verdict("cancel");
    desk.settled(40, Ok(()));
    assert_eq!(desk.shown["card"]["card"], card_id(2).to_string());
}

#[test]
fn cards_come_one_at_a_time_in_their_order() {
    let mut desk = Desk::showing(line(1));
    assert!(desk.card("bob", line(2)).is_empty());
    assert!(desk.card("alice", line(3)).is_empty());
    assert_eq!(
        (
            desk.surface.waiting(&home("alice")),
            desk.surface.waiting(&home("bob"))
        ),
        (2, 1)
    );
    // The same item again, after a reconnect, is the same card.
    assert!(desk.card("alice", line(1)).is_empty());
    assert!(desk.card("alice", line(3)).is_empty());
    assert_eq!(desk.surface.waiting(&home("alice")), 2);
    desk.arm();
    desk.verdict("deny");
    assert_eq!(desk.settled(1, Ok(())), ["closed answered", "shown"]);
    // The next begins under its own guard.
    assert!(desk.verdict("deny").is_empty());
    let Some(shown) = &desk.surface.shown else {
        panic!("a card is shown");
    };
    assert_eq!(shown.item.place.as_ref().unwrap().face.name, "bob");
    // One that is over before it was shown never is.
    desk.card(
        "alice",
        card_of(3, json!({"state": "settled", "verdicts": []})),
    );
    assert_eq!(desk.surface.waiting(&home("alice")), 0);
}

#[test]
fn a_revision_is_another_question() {
    let mut desk = Desk::showing(line(1));
    desk.arm();
    let before = desk.token.clone();
    assert_eq!(
        desk.card("alice", card_of(1, json!({"revision": 1}))),
        ["shown"]
    );
    assert_ne!(desk.token, before);
    assert!(desk.verdict("deny").is_empty());
    // Nothing replaces one that is settling: its next revision waits.
    desk.arm();
    desk.verdict("deny");
    assert!(
        desk.card("alice", card_of(1, json!({"revision": 2})))
            .is_empty()
    );
    // The home says that it changed: what it became is asked, and nothing
    // is said of an answer that was nobody's.
    let changed = || Err(refused(Class::Stale, "card_changed", "It changed."));
    assert_eq!(desk.settled(1, changed()), ["shown"]);
    assert_eq!(desk.shown["card"]["revision"], 2);
    // Until what it became has come, the card stands as it was.
    let mut desk = Desk::showing(line(1));
    desk.arm();
    desk.verdict("deny");
    assert_eq!(desk.settled(1, changed()), ["shown"]);
    assert_eq!(desk.shown["card"]["revision"], 0);
    assert_eq!(
        desk.card("alice", card_of(1, json!({"revision": 1}))),
        ["shown"]
    );
    assert_eq!(desk.shown["card"]["revision"], 1);
}

#[test]
fn a_settlement_the_home_did_not_take_is_asked_again() {
    let mut desk = Desk::showing(line(1));
    desk.arm();
    desk.verdict("deny");
    let busy = refused(Class::Unavailable, "storage_depleted", "Not now.");
    assert_eq!(
        desk.settled(1, Err(busy)),
        ["shown", "say: storage_depleted"]
    );
    // The stream may say it before the answer does.
    let mut desk = Desk::showing(line(1));
    desk.arm();
    desk.verdict("deny");
    let over = |verdict: &str| json!({"state": "settled", "verdicts": [], "verdict": verdict});
    assert_eq!(
        desk.card("alice", card_of(1, over("deny"))),
        ["closed answered", "destroyed"]
    );
    assert!(desk.settled(1, Ok(())).is_empty());
    let mut desk = Desk::showing(line(1));
    desk.arm();
    desk.verdict("deny");
    let heard = desk.card("alice", card_of(1, over("allow_once")));
    assert_eq!(heard, ["closed settled_elsewhere", "shown"]);
}

#[test]
fn a_document_registers_once_and_without_a_token() {
    let mut surface = Surface::new(Arc::new(FakeDraw::default()));
    // Nothing is told to anybody before it has.
    let acts = surface.card(place("alice"), line(1), 0);
    let [Act::Create(instance)] = acts[..] else {
        panic!("{acts:?}");
    };
    assert!(!surface.is_open() && surface.busy() == Some(Busy::Card));
    assert!(surface.card(place("alice"), line(2), 0).is_empty());
    let acts = surface.listen(instance, 0);
    assert!(matches!(
        &acts[..],
        [Act::Open(true), Act::Tell(ToSystem::Card { .. })]
    ));
    // A second time tears the surface down, and its card waits for the next,
    // which is made once this one is gone and not before.
    let acts = surface.listen(instance, 0);
    assert!(
        matches!(acts[..], [Act::Open(false), Act::Destroy(old)] if old == instance),
        "{acts:?}"
    );
    assert_eq!(surface.instance(), None);
    for _ in 0..3 {
        assert!(surface.listen(instance, 0).is_empty(), "it is nobody now");
    }
    assert!(surface.card(place("alice"), line(3), 0).is_empty());
    assert_eq!(surface.waiting(&home("alice")), 3);
    assert!(surface.gone(instance + 1, 0).is_empty());
    let acts = surface.gone(instance, 0);
    let [Act::Create(new)] = acts[..] else {
        panic!("{acts:?}");
    };
    assert_ne!(new, instance);
    // So does another document than the one that was made.
    assert!(matches!(surface.listen(instance, 0)[..], [Act::Destroy(it)] if it == new));
    // Nor has a page closed by that.
    let mut surface = Surface::new(Arc::new(FakeDraw::default()));
    surface.queue_page(
        None,
        Page::Homes {
            homes: Vec::new(),
            account: None,
            first: false,
            adds: false,
            adding: None,
            offered: None,
            passkey: false,
            confirms: None,
            computer: None,
            elsewhere: false,
            named: false,
        },
        0,
    );
    let first = surface.instance().unwrap();
    surface.listen(first, 0);
    let acts = surface.listen(first, 0);
    assert!(
        matches!(acts[..], [Act::Anew { .. }, Act::Open(false), Act::Destroy(it)] if it == first),
        "{acts:?}"
    );
    assert!(matches!(surface.gone(first, 0)[..], [Act::Create(_)]));
    assert!(
        Surface::new(Arc::new(FakeDraw::default()))
            .listen(1, 0)
            .is_empty()
    );
}

/// A page closes and another opens before the platform has taken the first
/// one's window away.
#[test]
fn a_surface_is_made_only_once_the_last_is_gone() {
    let page = || {
        Page::SignIn(SignInPage::Start {
            accounts: "account.example".into(),
            passkey: false,
            first: false,
            offered: false,
            left: None,
            yours: None,
        })
    };
    let mut surface = Surface::new(Arc::new(FakeDraw::default()));
    let (number, acts) = surface.queue_page(None, page(), 0);
    let [Act::Create(first)] = acts[..] else {
        panic!("{acts:?}");
    };
    surface.listen(first, 0);
    let acts = surface.withdraw(number, 0);
    assert!(
        matches!(acts.last(), Some(Act::Destroy(it)) if *it == first),
        "{acts:?}"
    );
    // Whatever happens meanwhile, nothing is made.
    let (_, acts) = surface.queue_page(None, page(), 1);
    assert!(acts.is_empty(), "{acts:?}");
    assert!(surface.card(place("alice"), line(1), 1).is_empty());
    assert!(surface.tick(60_000).is_empty() && surface.wake(60_000).is_empty());
    assert_eq!((surface.instance(), surface.due()), (None, None));
    assert!(matches!(surface.gone(first, 60_000)[..], [Act::Create(it)] if it != first));
    // It is told once, and a second time is nobody's.
    assert!(surface.gone(first, 60_000).is_empty());
}

/// One that ends each time its document has spoken is given up as well. What
/// says that it may work now is not believed for a while, since its own end
/// brings that about.
#[test]
fn a_surface_that_ends_each_time_is_given_up() {
    let mut surface = Surface::new(Arc::new(FakeDraw::default()));
    let mut acts = surface.card(place("alice"), line(1), 0);
    let (mut now, mut made) = (0, 0);
    while let [Act::Create(instance)] = acts[..] {
        made += 1;
        assert!(made < 50, "it is made again for ever");
        surface.listen(instance, now);
        surface.gone(instance, now);
        assert!(surface.wake(now).is_empty());
        now = surface.due().unwrap_or(now);
        acts = surface.tick(now);
    }
    assert_eq!((made, surface.waiting(&home("alice"))), (5, 1));
    assert!(surface.wake(now + 59_999).is_empty());
    assert!(matches!(surface.wake(now + 60_000)[..], [Act::Create(_)]));
}

/// Whether the platform refuses the window or takes it away before its
/// document ever spoke, it is asked a few times, each after a wait, and never
/// in answer to the refusal itself.
#[test]
fn a_surface_that_cannot_be_made_is_given_up() {
    type Refuses = fn(&mut Surface, u64, Steady) -> Vec<Act>;
    let refusals: [Refuses; 2] = [Surface::failed, Surface::gone];
    for refuse in refusals {
        let mut surface = Surface::new(Arc::new(FakeDraw::default()));
        let mut acts = surface.card(place("alice"), line(1), 0);
        let form = Page::Homes {
            homes: Vec::new(),
            account: None,
            first: false,
            adds: false,
            adding: None,
            offered: None,
            passkey: false,
            confirms: None,
            computer: None,
            elsewhere: false,
            named: false,
        };
        let (form, _) = surface.queue_page(None, form, 0);
        let (mut now, mut made) = (0, 0);
        loop {
            let [Act::Create(instance)] = acts[..] else {
                panic!("{acts:?}");
            };
            made += 1;
            let came = refuse(&mut surface, instance, now);
            let Some(due) = surface.due() else {
                // Whoever asked is told, and the card is its home's still.
                assert!(
                    matches!(came[..], [Act::Unmade, Act::Closed { number }] if number == form),
                    "{came:?}"
                );
                break;
            };
            assert!(came.is_empty(), "nothing is made in answer: {came:?}");
            assert!(due > now && surface.tick(due - 1).is_empty());
            now = due;
            acts = surface.tick(now);
        }
        assert_eq!(made, 5);
        assert_eq!(surface.waiting(&home("alice")), 1);
        assert!(surface.card(place("alice"), line(2), now).is_empty());
        assert!(surface.tick(now + 1_000_000).is_empty());
        // Once something says that it may work now, it is asked again.
        let acts = surface.wake(now);
        let [Act::Create(instance)] = acts[..] else {
            panic!("{acts:?}");
        };
        assert!(surface.listen(instance, now).len() == 2 && surface.is_open());
    }
}

#[test]
fn a_surface_that_is_gone_answers_nothing() {
    let mut desk = Desk::showing(line(1));
    desk.arm();
    let (instance, token) = (desk.instance, desk.token.clone());
    let now = desk.now();
    let acts = desk.surface.gone(instance, now);
    assert!(desk.heard(acts).is_empty());
    assert_eq!(desk.pass(250), ["shown"]);
    let verdict = json!({"t": "verdict", "token": token, "verdict": "deny"}).to_string();
    assert!(
        desk.surface
            .respond(
                instance,
                Command::SystemVerdict,
                Zeroizing::new(verdict),
                now
            )
            .is_empty()
    );
    assert_ne!((desk.instance, &desk.token), (instance, &token));
}

/// Where a surface ends by itself whose card was answered, that answer stands.
/// The card is asked again only where its home does not take it.
#[test]
fn an_answer_on_its_way_outlives_its_surface() {
    let settling = || {
        let mut desk = Desk::showing(line(1));
        desk.arm();
        assert_eq!(desk.verdict("deny"), ["settle Deny"]);
        assert!(desk.falls().is_empty());
        assert!(desk.pass(60_000).is_empty(), "it is not asked meanwhile");
        desk
    };
    let mut desk = settling();
    assert!(desk.settled(1, Ok(())).is_empty());
    let over = json!({"revision": 1, "state": "settled", "verdict": "deny", "verdicts": []});
    assert!(desk.card("alice", card_of(1, over)).is_empty());
    assert_eq!(desk.surface.waiting(&home("alice")), 0);
    let mut desk = settling();
    assert_eq!(desk.settled(1, Err(Fault::Busy.rejection())), ["shown"]);
}

/// The person closes the window itself. That does what the document's own way
/// out would do, and one that says nothing any more keeps nobody.
#[test]
fn a_window_its_person_closes_is_a_way_out() {
    // A card is set aside, and the next one asked. The press that closes the
    // window took the focus from it.
    let mut desk = Desk::showing(line(1));
    desk.card("bob", line(2));
    desk.arm();
    desk.has_front(false);
    assert_eq!(desk.dismisses(), ["shown"]);
    assert_eq!(asked(&desk), Some(("bob", "Card 2")));
    assert_eq!(desk.surface.aside(), 1);
    // So is one to sign that was begun elsewhere and taken up here, whose
    // person is looked for, and nothing is signed.
    let mut desk = Desk::new();
    assert!(desk.card("alice", confirmation(1)).is_empty());
    let now = desk.now();
    let acts = desk.surface.resume(now);
    assert_eq!(desk.heard(acts), ["shown"]);
    desk.arm();
    desk.verdict("sign");
    assert_eq!(desk.dismisses(), ["end prompt"]);
    assert_eq!(desk.surface.aside(), 1);
    // One that a call of this app waits for is asked again.
    let mut desk = Desk::showing(line(1));
    let now = desk.now();
    let acts = desk
        .surface
        .own(&home("alice"), card_id(1), Waits::default(), now);
    desk.heard(acts);
    assert_eq!(desk.dismisses(), ["shown"]);
    assert_eq!(desk.surface.aside(), 0);
    // An answer that is on its way stays so.
    desk.arm();
    desk.verdict("deny");
    assert!(desk.dismisses().is_empty());
    assert_eq!(desk.settled(1, Err(Fault::Busy.rejection())), ["shown"]);
    // A page closes, also one whose submission is being carried out.
    let start = || {
        Page::SignIn(SignInPage::Start {
            accounts: "account.example".into(),
            passkey: false,
            first: false,
            offered: false,
            left: None,
            yours: None,
        })
    };
    for works in [false, true] {
        let mut desk = Desk::new();
        desk.page(start());
        if works {
            desk.arm();
            desk.submit(json!({"page": "sign_in", "act": {"start": {}}}));
        }
        assert_eq!(desk.dismisses(), ["unanswered"]);
        assert_eq!(desk.surface.instance(), None);
    }
    // So does one whose document never spoke. A card that nobody saw waits.
    let mut surface = Surface::new(Arc::new(FakeDraw::default()));
    surface.card(place("alice"), line(1), 0);
    let (page, _) = surface.queue_page(None, start(), 0);
    let instance = surface.instance().unwrap();
    assert!(surface.dismissed(instance + 1, 0).is_empty());
    let acts = surface.dismissed(instance, 0);
    assert!(
        matches!(acts[..], [Act::Closed { number }] if number == page),
        "{acts:?}"
    );
    assert!(surface.dismissed(instance, 0).is_empty());
    assert_eq!((surface.waiting(&home("alice")), surface.aside()), (1, 0));
}

#[test]
fn a_page_that_is_closed_is_over() {
    let mut desk = Desk::new();
    desk.page(Page::SignIn(SignInPage::Start {
        accounts: "account.example".into(),
        passkey: false,
        first: false,
        offered: false,
        left: None,
        yours: None,
    }));
    let heard = desk.closed();
    assert_eq!(heard, ["unanswered", "closed answered", "destroyed"]);
}

/// The home and the title of the card that is presented.
fn asked(desk: &Desk) -> Option<(&str, &str)> {
    let item = &desk.surface.shown.as_ref()?.item;
    let name = item.place.as_ref()?.face.name.as_str();
    Some((name, item.card()?.title.as_str()))
}

#[test]
fn a_card_that_is_set_aside_waits_until_it_is_taken_up_again() {
    let mut desk = Desk::showing(line(1));
    assert!(desk.card("bob", line(2)).is_empty());
    // It is said as an answer is: once the card has stood.
    assert!(desk.closed().is_empty());
    desk.arm();
    assert_eq!(desk.closed(), ["closed answered", "shown"]);
    assert_eq!(asked(&desk), Some(("bob", "Card 2")));
    // It waits as before, and is counted among what does.
    assert_eq!(
        (desk.surface.waiting(&home("alice")), desk.surface.aside()),
        (1, 1)
    );
    desk.arm();
    assert_eq!(desk.closed(), ["closed answered", "destroyed"]);
    // Nothing is asked now, and a page opens.
    assert_eq!(desk.surface.busy(), None);
    let now = desk.now();
    let (page, acts) = desk
        .surface
        .open_page(place("alice"), security(), now)
        .unwrap();
    assert_eq!(desk.heard(acts), ["shown"]);
    let acts = desk.surface.close(page, now);
    assert_eq!(desk.heard(acts), ["closed answered", "destroyed"]);
    // One that comes anew is asked as it comes, whatever was set aside.
    assert_eq!(desk.card("bob", line(3)), ["shown"]);
    desk.arm();
    desk.verdict("deny");
    assert_eq!(desk.settled(3, Ok(())), ["closed answered", "destroyed"]);
    // Taken up again, they are asked in the order they were set aside in.
    let acts = desk.surface.resume(now);
    assert_eq!(desk.heard(acts), ["shown"]);
    assert_eq!(
        (asked(&desk), desk.surface.aside()),
        (Some(("alice", "Card 1")), 0)
    );
    desk.arm();
    desk.verdict("deny");
    assert_eq!(desk.settled(1, Ok(())), ["closed answered", "shown"]);
    assert_eq!(asked(&desk), Some(("bob", "Card 2")));
}

#[test]
fn a_card_that_is_set_aside_is_so_until_it_is_over() {
    let mut desk = Desk::showing(line(1));
    desk.arm();
    assert_eq!(desk.closed(), ["closed answered", "destroyed"]);
    // What it became is set aside as it was.
    assert!(
        desk.card("alice", card_of(1, json!({"revision": 1})))
            .is_empty()
    );
    assert_eq!(desk.surface.aside(), 1);
    // Its home ends it, and nothing is said of it here.
    let settled = card_of(
        1,
        json!({"revision": 1, "state": "settled", "verdicts": []}),
    );
    assert!(desk.card("alice", settled).is_empty());
    assert_eq!(
        (desk.surface.waiting(&home("alice")), desk.surface.aside()),
        (0, 0)
    );
    // So does the end of its home's session.
    assert_eq!(desk.card("alice", line(2)), ["shown"]);
    desk.arm();
    desk.closed();
    let now = desk.now();
    assert!(desk.surface.over(&home("alice"), true, now).is_empty());
    assert_eq!(desk.surface.aside(), 0);
    assert_eq!(desk.card("alice", line(2)), ["shown"]);
}

#[test]
fn a_card_that_ends_before_its_persons_eyes_is_said_to_have() {
    for (state, why) in [
        ("settled", "settled_elsewhere"),
        ("expired", "expired"),
        ("withdrawn", "withdrawn"),
    ] {
        let mut desk = Desk::showing(line(1));
        let over = card_of(1, json!({"state": state, "verdicts": [], "revision": 1}));
        let closed = format!("closed {why}");
        assert_eq!(desk.card("alice", over), [closed.as_str(), "shown"]);
        // Under its home's own line, by what it was called.
        let notice = json!({"page": "notice", "notice": "card", "title": "Card 1", "why": why});
        assert_eq!(desk.shown["page"], notice);
        assert_eq!(desk.shown["showing"]["home"]["name"], "alice");
        // It is only read, and nothing is sent from it.
        desk.arm();
        assert_eq!(desk.submit(json!({"page": "notice"})), ["say page"]);
        assert_eq!(
            desk.closed(),
            ["unanswered", "closed answered", "destroyed"]
        );
    }
    // So is one whose answer came too late. One whose session is over goes
    // with all of its home's, and is not.
    let mut desk = Desk::showing(line(1));
    desk.arm();
    desk.verdict("deny");
    // An answer that came to a card that was over is told what the home
    // said became of it, in the home's words: nobody is said to have
    // answered where the card ran out or was taken back.
    for says in ["This card has expired.", "This card was withdrawn."] {
        let mut desk = Desk::showing(line(1));
        desk.arm();
        desk.verdict("deny");
        let late = Err(refused(Class::Conflict, "card_settled", says));
        assert_eq!(desk.settled(1, late), ["closed settled_elsewhere", "shown"]);
        let notice = json!({"page": "notice", "notice": "late", "title": "Card 1", "says": says});
        assert_eq!(desk.shown["page"], notice);
        assert_eq!(
            desk.closed(),
            ["unanswered", "closed answered", "destroyed"]
        );
    }
    // A session that ends takes its cards with it, and says so itself.
    let mut desk = Desk::showing(line(1));
    let now = desk.now();
    let acts = desk.surface.over(&home("alice"), true, now);
    assert_eq!(desk.heard(acts), ["closed revoked", "destroyed"]);
    // One that was never before its person goes unsaid, and so does one
    // that they answered.
    let mut desk = Desk::showing(line(1));
    assert!(desk.card("alice", line(2)).is_empty());
    let over = card_of(2, json!({"state": "expired", "verdicts": []}));
    assert!(desk.card("alice", over).is_empty());
    desk.arm();
    desk.verdict("deny");
    let settled = card_of(
        1,
        json!({"state": "settled", "verdicts": [], "verdict": "deny"}),
    );
    assert_eq!(
        desk.card("alice", settled),
        ["closed answered", "destroyed"]
    );
}

/// Has `home` be reached, or not.
fn reach(desk: &mut Desk, name: &str, is: bool) -> Vec<String> {
    let now = desk.now();
    let acts = desk.surface.reaches(&home(name), is, now);
    desk.heard(acts)
}

/// No window stands over the other homes for a home that cannot answer:
/// whatever its person was doing with the card, it goes, and is back when
/// its home is.
#[test]
fn a_card_goes_while_its_home_is_out_of_reach_and_is_asked_again_after() {
    // As it stands, before or after the guard.
    let mut desk = Desk::showing(line(1));
    assert!(reach(&mut desk, "bob", false).is_empty(), "another home's");
    assert_eq!(
        reach(&mut desk, "alice", false),
        ["closed withdrawn", "destroyed"]
    );
    assert_eq!(
        (desk.surface.busy(), desk.surface.waiting(&home("alice"))),
        (None, 1)
    );
    // Another home's is asked meanwhile, and a page opens.
    assert!(reach(&mut desk, "bob", true).is_empty());
    assert_eq!(desk.card("bob", line(2)), ["shown"]);
    desk.arm();
    desk.verdict("deny");
    assert_eq!(desk.settled(2, Ok(())), ["closed answered", "destroyed"]);
    // One that comes for the home that is away waits with the first.
    assert!(desk.card("alice", line(3)).is_empty());
    assert_eq!(reach(&mut desk, "alice", true), ["shown"]);
    assert_eq!(asked(&desk), Some(("alice", "Card 1")));

    // One this app itself waits for, which is not set aside.
    let mut desk = Desk::showing(line(1));
    let now = desk.now();
    let acts = desk
        .surface
        .own(&home("alice"), card_id(1), Waits::default(), now);
    desk.heard(acts);
    desk.arm();
    assert!(desk.closed().is_empty());
    assert_eq!(
        reach(&mut desk, "alice", false),
        ["closed withdrawn", "destroyed"]
    );
    assert_eq!(reach(&mut desk, "alice", true), ["shown"]);
    assert_eq!(desk.shown["own"], true);

    // One whose person is being asked whether they are there: nothing is
    // signed for it, then or later.
    let mut desk = Desk::showing(confirmation(1));
    desk.arm();
    desk.verdict("sign");
    // The prompt goes from before them, and what they type for it goes on: the
    // surface stands, and says why.
    assert_eq!(
        reach(&mut desk, "alice", false),
        ["end prompt", "closed withdrawn", "shown"]
    );
    let page = json!({"page": "notice", "notice": "lost", "title": "Card 1", "again": true});
    assert_eq!(desk.shown["page"], page);
    assert!(desk.attends().is_empty());
    assert!(reach(&mut desk, "alice", true).is_empty());
    assert_eq!(
        desk.closed(),
        [
            "unanswered",
            "closed answered",
            "shown",
            "say: not_answered"
        ]
    );

    // One whose answer is on its way is not asked again before that has
    // come to something.
    let mut desk = Desk::showing(line(1));
    desk.arm();
    assert_eq!(desk.verdict("deny"), ["settle Deny"]);
    assert_eq!(
        reach(&mut desk, "alice", false),
        ["closed withdrawn", "destroyed"]
    );
    assert!(reach(&mut desk, "alice", true).is_empty());
    assert_eq!(desk.surface.waiting(&home("alice")), 1);
    // The home took it, and says so by the card itself.
    assert!(desk.settled(1, Ok(())).is_empty());
    let settled = card_of(
        1,
        json!({"state": "settled", "verdicts": [], "verdict": "deny"}),
    );
    assert!(desk.card("alice", settled).is_empty());
    assert_eq!(desk.surface.waiting(&home("alice")), 0);
    // Or it did not, and the card is asked again.
    let mut desk = Desk::showing(line(1));
    desk.arm();
    desk.verdict("deny");
    reach(&mut desk, "alice", false);
    reach(&mut desk, "alice", true);
    let busy = Err(refused(Class::Unavailable, "busy", "Not now."));
    assert_eq!(desk.settled(1, busy), ["shown"]);
    assert_eq!(asked(&desk), Some(("alice", "Card 1")));

    // A page of a home that is away stands, and says so itself.
    let mut desk = Desk::new();
    reach(&mut desk, "alice", false);
    let now = desk.now();
    let (_, acts) = desk
        .surface
        .open_page(place("alice"), security(), now)
        .unwrap();
    assert_eq!(desk.heard(acts), ["shown"]);
}

#[test]
fn a_card_this_app_waits_for_is_not_set_aside() {
    let own = |told: &ToSystem| {
        let told: Json = serde_json::from_str(&told.write()).unwrap();
        told.get("own").cloned()
    };
    let mut desk = Desk::new();
    let now = desk.now();
    // The call came to wait before its card was here.
    assert!(
        desk.surface
            .own(&home("alice"), card_id(1), Waits::default(), now)
            .is_empty()
    );
    let acts = desk.surface.card(place("alice"), line(1), now);
    let [Act::Create(_)] = &acts[..] else {
        panic!("a surface is made: {acts:?}");
    };
    desk.heard(acts);
    desk.arm();
    assert!(desk.closed().is_empty());
    assert_eq!(asked(&desk), Some(("alice", "Card 1")));
    // Another home's card of that number is its own.
    assert!(desk.card("bob", line(1)).is_empty());
    desk.verdict("deny");
    let acts = desk
        .surface
        .settled(&home("alice"), card_id(1), Ok(()), desk.now());
    let [_, _, Act::Open(true), Act::Tell(told)] = &acts[..] else {
        panic!("the next card is shown: {acts:?}");
    };
    assert_eq!(own(told), None);
    desk.heard(acts);
    // A call comes to wait for a card that is presented: it is so anew, and
    // says that it cannot be set aside.
    desk.arm();
    let acts = desk
        .surface
        .own(&home("bob"), card_id(1), Waits::default(), desk.now());
    let [Act::Tell(ToSystem::Close { .. }), Act::Tell(told)] = &acts[..] else {
        panic!("it is presented anew: {acts:?}");
    };
    assert_eq!(own(told), Some(true.into()));
    assert!(
        desk.surface
            .own(&home("bob"), card_id(1), Waits::default(), desk.now())
            .is_empty()
    );
    // And for one that was set aside: it is asked again.
    let signed_before = Waits {
        again: true,
        ..Waits::default()
    };
    let mut desk = Desk::showing(line(1));
    desk.arm();
    desk.closed();
    let acts = desk
        .surface
        .own(&home("alice"), card_id(1), signed_before, desk.now());
    assert_eq!(desk.heard(acts), ["shown"]);
    assert_eq!(desk.surface.aside(), 0);
    // It is asked in the place of one that was signed, and says so.
    assert_eq!(
        (&desk.shown["own"], &desk.shown["again"]),
        (&true.into(), &true.into())
    );
}

#[test]
fn nothing_opens_over_what_is_presented() {
    let page = || Page::Homes {
        homes: Vec::new(),
        account: None,
        first: false,
        adds: false,
        adding: None,
        offered: None,
        passkey: false,
        confirms: None,
        computer: None,
        elsewhere: false,
        named: false,
    };
    let fact = || {
        vec![Fact {
            label: "To".into(),
            value: "example.com".into(),
            untrusted: true,
        }]
    };
    let mut desk = Desk::showing(line(1));
    let now = desk.now();
    assert_eq!(
        desk.surface.open_page(place("alice"), page(), now).err(),
        Some(Busy::Card)
    );
    let asked = desk
        .surface
        .ask(place("alice"), Asks::OpenLink, fact(), now);
    assert_eq!(asked.err(), Some(Busy::Card));
    // The host's own waits, and goes before the next card.
    desk.card("alice", line(2));
    let (_, acts) = desk.surface.queue_page(None, page(), now);
    assert!(acts.is_empty());
    desk.arm();
    desk.verdict("deny");
    desk.settled(1, Ok(()));
    assert_eq!(desk.surface.busy(), Some(Busy::Form));

    let mut desk = Desk::new();
    let now = desk.now();
    let (_, acts) = desk
        .surface
        .ask(place("alice"), Asks::Download, fact(), now)
        .unwrap();
    assert_eq!(desk.heard(acts), ["shown"]);
    assert_eq!(
        desk.surface.open_page(place("alice"), page(), now).err(),
        Some(Busy::Question)
    );
    let token = desk.token.clone();
    let yes = json!({"t": "answer", "token": token, "yes": true});
    assert!(desk.respond(yes.clone()).is_empty());
    desk.arm();
    assert_eq!(
        desk.respond(yes.clone()),
        ["answered true", "closed answered", "destroyed"]
    );
    assert!(desk.respond(yes).is_empty());
}

#[test]
fn a_submission_spends_the_token_only_when_it_is_taken() {
    let homes = vec![HomeRow {
        home: "https://alice.example".into(),
        name: "alice".into(),
        origin: "https://alice.example".into(),
        by_link: false,
        state: Some(State::Live),
        note: None,
        waiting: 0,
        is_new: false,
        shown: false,
    }];
    let mut desk = Desk::new();
    let number = desk.page(Page::Homes {
        homes,
        account: None,
        first: false,
        adds: false,
        adding: None,
        offered: None,
        passkey: false,
        confirms: None,
        computer: None,
        elsewhere: false,
        named: false,
    });
    let show = |home: &str| json!({"page": "homes", "act": {"show": {"home": home}}});
    assert!(
        desk.submit(show("https://alice.example")).is_empty(),
        "it is guarded"
    );
    desk.arm();
    assert_eq!(desk.submit(show("https://bob.example")), ["say home"]);
    assert_eq!(
        desk.submit(json!({"page": "sign_in", "act": {"start": {}}})),
        ["say page"]
    );
    assert_eq!(
        desk.submit(show("https://alice.example")),
        ["submitted a change of the homes"]
    );
    assert!(desk.submit(show("https://alice.example")).is_empty());
    // It was not done: the page is there again, and says why.
    let now = desk.now();
    let no = refused(Class::Unavailable, "not_reached", "It was not reached.");
    let acts = desk.surface.finish(number, no, now);
    assert_eq!(desk.heard(acts), ["shown", "say: not_reached"]);
    desk.arm();
    desk.submit(show("https://alice.example"));
    let acts = desk.surface.close(number, now);
    assert_eq!(desk.heard(acts), ["closed answered", "destroyed"]);
    assert!(desk.surface.close(number, now).is_empty());
}

/// What is said of a page that waits behind another is said once it is there.
#[test]
fn a_page_that_waits_says_why_it_was_not_done_as_it_comes() {
    let mut desk = Desk::new();
    let first = desk.page(Page::Notice(Notice::NotKept { browser: false }));
    let now = desk.now();
    let (second, acts) = (desk.surface).queue_page(None, Page::Notice(Notice::NotFinished), now);
    assert!(desk.heard(acts).is_empty());
    let no = refused(Class::Unavailable, "not_reached", "It was not reached.");
    let acts = desk.surface.finish(second, no, now);
    assert!(desk.heard(acts).is_empty());
    let acts = desk.surface.close(first, now);
    assert_eq!(
        desk.heard(acts),
        ["closed answered", "shown", "say: not_reached"]
    );
}

#[test]
fn a_page_that_says_something_else_is_presented_anew() {
    let mut desk = Desk::new();
    let number = desk.page(Page::SignIn(SignInPage::Start {
        accounts: "account.example".into(),
        passkey: false,
        first: false,
        offered: false,
        left: None,
        yours: None,
    }));
    desk.arm();
    desk.submit(json!({"page": "sign_in", "act": {"start": {}}}));
    let before = desk.token.clone();
    let waiting = Page::SignIn(SignInPage::Waiting {
        accounts: "account.example".into(),
    });
    let now = desk.now();
    let acts = desk.surface.replace_page(number, waiting, now);
    assert_eq!(desk.heard(acts), ["shown"]);
    assert_ne!(desk.token, before);
    desk.arm();
    assert_eq!(
        desk.submit(json!({"page": "sign_in", "act": {"start": {}}})),
        ["say act"]
    );
    let heard = desk.submit(json!({"page": "sign_in", "act": {"cancel": {}}}));
    assert_eq!(heard, ["submitted a step of a sign-in"]);
}

#[test]
fn a_session_that_is_over_closes_what_it_asked() {
    let mut desk = Desk::showing(line(1));
    desk.card("bob", line(2));
    desk.card("alice", line(3));
    let now = desk.now();
    let acts = desk.surface.over(&home("alice"), true, now);
    assert_eq!(desk.heard(acts), ["closed revoked", "shown"]);
    assert_eq!(
        (
            desk.surface.waiting(&home("alice")),
            desk.surface.waiting(&home("bob"))
        ),
        (0, 1)
    );
}

#[test]
fn the_document_is_told_what_the_port_says() {
    let mut desk = Desk::new();
    let now = desk.now();
    let card = confirmation(1);
    let whole: Json = serde_json::from_str(card.whole().as_str()).unwrap();
    assert!(desk.surface.card(place("alice"), card, now).is_empty());
    let acts = desk.surface.resume(now);
    let [Act::Create(instance)] = acts[..] else {
        panic!("{acts:?}");
    };
    let acts = desk.surface.listen(instance, now);
    let [Act::Open(true), Act::Tell(told)] = &acts[..] else {
        panic!("{acts:?}");
    };
    let told: Json = serde_json::from_str(&told.write()).unwrap();
    let token = told["showing"]["token"].as_str().unwrap();
    assert_eq!(prima::b64::decode_url(token).unwrap().len(), 32);
    let face = json!({"name": "alice", "origin": "https://alice.example", "account": {"id": "per_1", "name": "alice"}});
    let showing = json!({"token": token, "seq": told["showing"]["seq"], "home": face});
    assert_eq!(
        told,
        json!({"t": "card", "showing": showing, "card": whole})
    );

    let say = ToSystem::Say {
        token: "t".into(),
        field: Some("name"),
        refusal: Fault::Malformed.rejection(),
    };
    let refusal = json!({"class": "invalid_argument", "reason": "malformed",
        "message": "That request isn’t valid.", "stage": "surface"});
    let said: Json = serde_json::from_str(&say.write()).unwrap();
    assert_eq!(
        said,
        json!({"t": "say", "token": "t", "field": "name", "refusal": refusal})
    );
}

fn security() -> Page {
    Page::Form(Box::new(form::Shown {
        form: Form::Security,
        accounts: "account.example".into(),
        of: None,
        done: None,
    }))
}

/// A form's calls are of the presentation that made them: what is shown again
/// has none, and numbers its own from the first.
#[test]
fn a_forms_calls_go_with_its_presentation() {
    let mut desk = Desk::new();
    let page = desk.page(security());
    let asked = |desk: &Desk, id: u64| Asked {
        page,
        showing: desk.surface.shown.as_ref().unwrap().seq,
        id,
    };
    let answer = || Ok(Raw::of(&prima::json::object([])));
    let call = |desk: &Desk, id: u64, op: &str| json!({"t": "call", "token": desk.token, "id": id, "op": op, "args": {}});
    for id in 1..=32 {
        let call = call(&desk, id, "vault.list");
        assert_eq!(desk.respond(call), ["call vault.list"]);
    }
    let more = call(&desk, 33, "vault.list");
    assert_eq!(desk.respond(more), ["ret 33: busy"]);
    let (first, second) = (asked(&desk, 1), asked(&desk, 2));
    assert!(desk.surface.came(first, answer()).is_some());
    let more = call(&desk, 34, "vault.list");
    assert_eq!(desk.respond(more), ["call vault.list"]);
    // The window it stands over is another now, and it is shown anew.
    let now = desk.now();
    let acts = desk.surface.owned_anew(now);
    assert_eq!(desk.heard(acts), ["destroyed", "shown"]);
    for id in 1..=2 {
        let call = call(&desk, id, "vault.list");
        assert_eq!(desk.respond(call), ["call vault.list"]);
    }
    assert!(desk.surface.came(second, answer()).is_none());
    let second = asked(&desk, 2);
    assert!(desk.surface.came(second, answer()).is_some());
}

/// That something is at work is said while there is nothing else to show: it
/// is in nobody's way, and goes for good as anything comes.
#[test]
fn what_is_at_work_gives_way_to_whatever_comes() {
    let mut desk = Desk::new();
    desk.page(Page::Works { later: false });
    assert_eq!(desk.surface.busy(), None);
    assert_eq!(desk.card("bob", line(1)), ["unanswered", "shown"]);
    // One that was set aside is not asked, and is nothing to give way to.
    let mut desk = Desk::showing(line(1));
    desk.pass(GUARD_MS);
    let aside = json!({"t": "closed", "token": desk.token});
    assert_eq!(desk.respond(aside), ["closed answered", "destroyed"]);
    let now = desk.now();
    let (_, acts) = desk
        .surface
        .queue_page(None, Page::Works { later: false }, now);
    assert_eq!(desk.heard(acts), ["shown"]);
    // Nor does it come while something else is there.
    let mut desk = Desk::showing(line(1));
    let now = desk.now();
    let (_, acts) = desk
        .surface
        .queue_page(None, Page::Works { later: false }, now);
    assert_eq!(desk.heard(acts), ["unanswered"]);
    // It goes on being said in another window, and ends with its own.
    let mut desk = Desk::new();
    desk.page(Page::Works { later: false });
    let now = desk.now();
    let acts = desk.surface.owned_anew(now);
    assert_eq!(desk.heard(acts), ["destroyed", "shown"]);
    assert_eq!(desk.dismisses(), ["unanswered"]);
}

#[test]
fn a_request_that_is_given_up_takes_its_page_away() {
    let mut desk = Desk::new();
    let number = desk.page(Page::SignIn(SignInPage::Start {
        accounts: "account.example".into(),
        passkey: false,
        first: false,
        offered: false,
        left: None,
        yours: None,
    }));
    let now = desk.now();
    let (behind, acts) = desk.surface.queue_page(
        None,
        Page::Homes {
            homes: Vec::new(),
            account: None,
            first: false,
            adds: false,
            adding: None,
            offered: None,
            passkey: false,
            confirms: None,
            computer: None,
            elsewhere: false,
            named: false,
        },
        now,
    );
    assert!(acts.is_empty());
    let acts = desk.surface.withdraw(behind, now);
    assert_eq!(desk.heard(acts), ["unanswered"]);
    let acts = desk.surface.withdraw(number, now);
    assert_eq!(
        desk.heard(acts),
        ["unanswered", "closed withdrawn", "destroyed"]
    );
    assert!(desk.surface.withdraw(number, now).is_empty());
}

/// Whichever is made first, what the host asks ends up on a surface that was
/// made after the window it is modal to.
#[test]
fn a_surface_that_was_there_first_is_made_again() {
    let owned = |desk: &mut Desk| {
        let now = desk.now();
        let acts = desk.surface.owned_anew(now);
        desk.heard(acts)
    };
    // A card, and a page of the host's own, are shown again and guarded.
    let mut desk = Desk::showing(line(1));
    desk.arm();
    let (instance, token) = (desk.instance, desk.token.clone());
    assert_eq!(owned(&mut desk), ["destroyed", "shown"]);
    assert_ne!((desk.instance, &desk.token), (instance, &token));
    assert!(desk.verdict("deny").is_empty());
    desk.arm();
    assert_eq!(desk.verdict("deny"), ["settle Deny"]);
    let mut desk = Desk::new();
    let number = desk.page(Page::SignIn(SignInPage::Start {
        accounts: "account.example".into(),
        passkey: false,
        first: false,
        offered: false,
        left: None,
        yours: None,
    }));
    assert_eq!(owned(&mut desk), ["destroyed", "shown"]);
    desk.arm();
    desk.submit(json!({"page": "sign_in", "act": {"start": {}}}));
    // What is being carried out is not interrupted: it goes after.
    assert!(owned(&mut desk).is_empty());
    desk.card("alice", line(1));
    let instance = desk.instance;
    let now = desk.now();
    let acts = desk.surface.close(number, now);
    assert_eq!(desk.heard(acts), ["closed answered", "destroyed", "shown"]);
    assert_ne!(desk.instance, instance);
    // Nor is a decision, and what is shown again for it is shown there.
    let mut desk = Desk::showing(confirmation(1));
    desk.arm();
    desk.verdict("sign");
    assert!(owned(&mut desk).is_empty());
    desk.presence.fails(PresenceError::Cancelled);
    assert_eq!(desk.attends(), ["destroyed", "shown", "say: not_answered"]);
    desk.arm();
    desk.verdict("sign");
    assert_eq!(desk.attends(), ["signed", "settle Sign signed"]);
    // One that has not spoken yet was made too early all the same.
    let mut surface = Surface::new(Arc::new(FakeDraw::default()));
    let acts = surface.card(place("alice"), line(1), 0);
    let [Act::Create(first)] = acts[..] else {
        panic!("{acts:?}");
    };
    assert!(matches!(surface.owned_anew(0)[..], [Act::Destroy(it)] if it == first));
    assert!(
        surface.owned_anew(0).is_empty(),
        "the next is made after it"
    );
    assert!(matches!(surface.gone(first, 0)[..], [Act::Create(_)]));
    // With nothing to ask there is no surface to make.
    assert!(owned(&mut Desk::new()).is_empty());
}

/// Whoever types for the system's prompt as their home's session ends types on.
/// The window stays, with a page that is only read, and what that says of being
/// asked again is so.
#[test]
fn a_window_stays_before_whoever_types_for_a_prompt_that_is_gone() {
    let over = |desk: &mut Desk, again: bool| {
        let now = desk.now();
        let acts = desk.surface.over(&home("alice"), again, now);
        desk.heard(acts)
    };
    let lost = |again: bool| json!({"page": "notice", "notice": "lost", "title": "Card 1", "again": again});
    for again in [true, false] {
        let mut desk = Desk::showing(confirmation(1));
        desk.arm();
        desk.verdict("sign");
        assert_eq!(
            over(&mut desk, again),
            ["end prompt", "closed revoked", "shown"]
        );
        assert_eq!(
            (&desk.shown["page"], &desk.shown["showing"]["rests"]),
            (&lost(again), &true.into())
        );
        // The next session ends as well, before they have looked.
        assert_eq!(over(&mut desk, false), ["closed revoked", "shown"]);
        assert_eq!(desk.shown["page"], lost(false));
        // They close it: from then on they type for nothing else.
        assert_eq!(
            desk.closed(),
            ["unanswered", "closed answered", "destroyed"]
        );
    }
    // They put the prompt off, and the session ends a moment later.
    let mut desk = Desk::showing(confirmation(1));
    desk.arm();
    desk.verdict("sign");
    desk.presence.fails(PresenceError::Cancelled);
    desk.attends();
    assert_eq!(over(&mut desk, true), ["closed revoked", "shown"]);
    // Or once they have rested by any clock, or answered here: nothing is said.
    let mut desk = Desk::showing(confirmation(1));
    desk.arm();
    desk.verdict("sign");
    desk.presence.fails(PresenceError::Cancelled);
    desk.attends();
    desk.pass(TYPES_ON_MS);
    assert_eq!(over(&mut desk, true), ["closed revoked", "destroyed"]);
    let mut desk = Desk::showing(confirmation(1));
    desk.arm();
    desk.verdict("sign");
    desk.attends();
    assert_eq!(over(&mut desk, true), ["closed revoked", "destroyed"]);
}

/// What says how something ended stays over a session that another follows, as
/// it stands. It goes with one that ends for good, whose person may be another
/// next: at once, or where they may be typing for a prompt yet once they are
/// not, or as the device locks.
#[test]
fn what_stands_goes_with_a_session_that_ends_for_good_once_nobody_types() {
    let asked = || {
        let mut desk = Desk::showing(confirmation(1));
        desk.arm();
        desk.verdict("sign");
        desk
    };
    let ran_out = || {
        let mut desk = asked();
        let expired = json!({"revision": 2, "state": "expired", "verdicts": []});
        desk.card("alice", card_of(1, expired));
        assert_eq!(desk.shown["page"]["why"], "expired");
        desk
    };
    let over = |desk: &mut Desk, again: bool| {
        let now = desk.now();
        let acts = desk.surface.over(&home("alice"), again, now);
        desk.heard(acts)
    };
    let goes = ["unanswered", "closed revoked", "destroyed"];
    let begins: [(&dyn Fn() -> Desk, &str); 2] = [(&asked, "lost"), (&ran_out, "card")];
    for (begins, notice) in begins {
        let mut desk = begins();
        over(&mut desk, false);
        assert_eq!(desk.shown["page"]["notice"], notice);
        assert_eq!(desk.pass(TYPES_ON_MS - 1), ["armed"]);
        assert_eq!(desk.surface.due(), Some(desk.now() + 1));
        assert_eq!(desk.pass(1), goes, "{notice}");
        assert_eq!(desk.surface.due(), None);
        let mut desk = begins();
        over(&mut desk, false);
        let now = desk.now();
        let acts = desk.surface.locked(true, now);
        assert_eq!(desk.heard(acts), goes, "{notice}");
        let acts = desk.surface.locked(false, now);
        assert!(desk.heard(acts).is_empty(), "{notice}");
    }
    let mut desk = ran_out();
    assert!(over(&mut desk, true).is_empty());
    desk.pass(TYPES_ON_MS);
    assert_eq!(desk.shown["page"]["why"], "expired");
    assert_eq!(over(&mut desk, false), goes);
}

/// One that was begun elsewhere and taken up here is asked again in the next
/// session as it was, and not set aside anew: its person was at it.
#[test]
fn a_card_that_was_being_signed_is_asked_again_in_the_next_session() {
    for again in [true, false] {
        let mut desk = Desk::new();
        assert!(desk.card("alice", confirmation(1)).is_empty());
        let now = desk.now();
        let acts = desk.surface.resume(now);
        desk.heard(acts);
        desk.arm();
        desk.verdict("sign");
        // The end of a session may be told once more as the next begins.
        for _ in 0..2 {
            let now = desk.now();
            let acts = desk.surface.over(&home("alice"), again, now);
            desk.heard(acts);
        }
        assert!(desk.card("alice", confirmation(1)).is_empty());
        let comes: &[&str] = if again {
            &["shown", "say: not_answered"]
        } else {
            &["destroyed"]
        };
        let closes = ["unanswered", "closed answered"];
        assert_eq!(desk.closed(), [&closes, comes].concat());
        assert_eq!(desk.surface.aside(), usize::from(!again));
        if !again {
            // Taken up anew it is asked as if for the first time.
            let now = desk.now();
            let acts = desk.surface.resume(now);
            assert_eq!(desk.heard(acts), ["shown"]);
        }
    }
}

/// The document that heard of the prompt may be gone with what it knew.
#[test]
fn a_document_that_is_made_anew_after_a_prompt_is_told_to_rest() {
    let rests = |desk: &Desk| desk.shown["showing"].get("rests").is_some();
    let mut desk = Desk::showing(confirmation(1));
    assert!(!rests(&desk));
    desk.arm();
    desk.verdict("sign");
    // Its process ends during the prompt.
    let now = desk.now();
    let acts = desk.surface.gone(desk.instance, now);
    assert_eq!(desk.heard(acts), ["end prompt"]);
    let until = desk.surface.due().unwrap();
    assert_eq!(desk.pass(until - now), ["shown", "say: not_answered"]);
    assert!(rests(&desk));
    // The application's window is made anew after it.
    let now = desk.now();
    let acts = desk.surface.owned_anew(now);
    assert_eq!(
        desk.heard(acts),
        ["destroyed", "shown", "say: not_answered"]
    );
    assert!(rests(&desk));
    desk.pass(TYPES_ON_MS);
    let now = desk.now();
    let acts = desk.surface.owned_anew(now);
    desk.heard(acts);
    assert!(!rests(&desk), "nobody types for as long as that");
    // Nor does whoever pressed something here since.
    let mut desk = Desk::showing(confirmation(1));
    desk.arm();
    desk.verdict("sign");
    desk.presence.fails(PresenceError::Cancelled);
    desk.attends();
    assert!(rests(&desk));
    desk.arm();
    desk.verdict("cancel");
    let busy = Err(refused(Class::Unavailable, "busy", "Not now."));
    assert_eq!(desk.settled(1, busy), ["shown", "say: busy"]);
    assert!(!rests(&desk));
    // A computer that is locked has a screen of its own to type to. One whose
    // keyring alone is locked has not.
    for (hides, is) in [(true, false), (false, true)] {
        let mut desk = Desk::showing(confirmation(1));
        desk.arm();
        desk.verdict("sign");
        let now = desk.now();
        let mut acts = desk.surface.locked(hides, now);
        acts.extend(desk.surface.undecided(now));
        assert_eq!(
            desk.heard(acts),
            ["end prompt", "shown", "say: not_answered"]
        );
        assert_eq!(rests(&desk), is);
    }
}

/// A card of alice's that was signed for a call of this app, and her home has
/// the signature.
fn carried() -> Desk {
    let mut desk = Desk::showing(confirmation(1));
    desk.arm();
    assert_eq!(desk.verdict("sign"), ["wait", "prompt"]);
    assert_eq!(desk.attends(), ["signed", "settle Sign signed"]);
    assert!(desk.settled(1, Ok(())).is_empty(), "it stands");
    desk
}

/// What was signed for a call of this app stands until what came of the call
/// is shown, which takes its place in the same window, and for a moment at the
/// longest. It is answered: nothing is pressed on it, and it keeps nobody
/// from asking.
#[test]
fn a_card_that_was_signed_stands_for_what_comes_of_it() {
    let mut desk = carried();
    assert!(desk.surface.shown.is_some() && !desk.surface.is_open());
    assert_eq!(desk.surface.waiting(&home("alice")), 0);
    assert_eq!(desk.surface.busy(), None);
    assert_eq!(desk.surface.due(), Some(desk.now() + CARRIED_MS));
    assert!(desk.verdict("cancel").is_empty());
    assert!(desk.verdict("sign").is_empty());
    let now = desk.now();
    let alices = Some(place("alice"));
    let (number, acts) = desk.surface.queue_page(alices, security(), now);
    assert!(
        desk.heard(acts).is_empty(),
        "what only waits takes no place"
    );
    let (alice, came) = (home("alice"), Next::Page(number));
    // Of another card it is nothing, and of this one it takes the place.
    assert!(
        desk.surface
            .comes_of(&alice, card_id(2), came, now)
            .is_empty()
    );
    let acts = desk.surface.comes_of(&alice, card_id(1), came, now);
    assert_eq!(desk.heard(acts), ["shown"], "and no window goes");
    assert_eq!(desk.shown["page"]["page"], "form");
    // So does another card that is asked for the same, as it comes.
    let mut desk = carried();
    let now = desk.now();
    let waits = Waits::default();
    assert!(desk.surface.own(&alice, card_id(3), waits, now).is_empty());
    let acts = desk
        .surface
        .comes_of(&alice, card_id(1), Next::Card(card_id(3)), now);
    assert!(desk.heard(acts).is_empty(), "it is not here yet");
    assert_eq!(desk.card("alice", confirmation(3)), ["shown"]);
    assert_eq!(desk.shown["card"]["title"], "Card 3");
    // Nothing came in its time.
    let mut desk = carried();
    assert!(desk.pass(CARRIED_MS - 1).is_empty());
    assert_eq!(desk.pass(1), ["closed answered", "destroyed"]);
    // Its home may say by the card itself that it has the signature, before
    // the call that told it is answered.
    let mut desk = Desk::showing(confirmation(1));
    desk.arm();
    desk.verdict("sign");
    desk.attends();
    let over = json!({"revision": 1, "state": "settled", "verdict": "sign", "verdicts": []});
    assert!(desk.card("alice", card_of(1, over)).is_empty());
    assert!(desk.surface.shown.is_some());
    assert!(desk.settled(1, Ok(())).is_empty());
    assert_eq!(desk.pass(CARRIED_MS), ["closed answered", "destroyed"]);
    // One that was refused closes as its home takes that, and so does one
    // that no call of this app waits for.
    let mut desk = Desk::showing(confirmation(1));
    desk.arm();
    assert_eq!(desk.verdict("cancel"), ["settle Cancel"]);
    assert_eq!(desk.settled(1, Ok(())), ["closed answered", "destroyed"]);
    let mut desk = Desk::new();
    assert!(desk.card("alice", confirmation(1)).is_empty());
    let now = desk.now();
    let acts = desk.surface.resume(now);
    assert_eq!(desk.heard(acts), ["shown"]);
    desk.arm();
    desk.verdict("sign");
    desk.attends();
    assert_eq!(desk.settled(1, Ok(())), ["closed answered", "destroyed"]);
}

/// What stands for what comes after it holds nothing back, and is asked
/// nowhere again whatever ends it.
#[test]
fn what_stands_for_what_comes_after_it_is_over() {
    // Its person closes the window, or says on the document that they are
    // done with it.
    let mut desk = carried();
    assert!(desk.dismisses().is_empty());
    assert!(desk.surface.shown.is_none());
    assert!(desk.pass(60_000).is_empty(), "it is not asked again");
    let mut desk = carried();
    assert_eq!(desk.closed(), ["closed answered", "destroyed"]);
    // Nothing stands before a device that is locked.
    let mut desk = carried();
    assert_eq!(desk.locks(), ["closed answered", "destroyed"]);
    // Its home is out of reach, or the session is over: nothing comes of
    // that home now, and nothing is said of a prompt, since none was cut
    // short.
    let mut desk = carried();
    let gone = ["closed answered", "destroyed"];
    assert_eq!(reach(&mut desk, "alice", false), gone);
    assert!(reach(&mut desk, "alice", true).is_empty());
    for again in [true, false] {
        let mut desk = carried();
        let now = desk.now();
        let acts = desk.surface.over(&home("alice"), again, now);
        assert_eq!(desk.heard(acts), gone);
        assert!(desk.pass(60_000).is_empty());
    }
    // Whatever else waits is another matter. It takes no place that stands
    // for something else, and is shown as after anything that closed: a card
    // of another home, for which its person is called as for any, and what
    // the application opens.
    let mut desk = carried();
    assert!(desk.card("bob", line(2)).is_empty());
    assert_eq!(desk.shown["card"]["title"], "Card 1");
    assert_eq!((desk.surface.cards(), desk.surface.pages()), (1, 0));
    assert_eq!(desk.pass(CARRIED_MS), ["closed answered", "shown"]);
    assert_eq!(desk.shown["card"]["title"], "Card 2");
    let mut desk = carried();
    let now = desk.now();
    let (_, acts) = desk
        .surface
        .open_page(place("alice"), security(), now)
        .unwrap();
    assert!(desk.heard(acts).is_empty());
    assert_eq!((desk.surface.cards(), desk.surface.pages()), (0, 1));
    assert_eq!(desk.pass(CARRIED_MS), ["closed answered", "shown"]);
    assert_eq!(desk.shown["page"]["page"], "form");
    // What its person asks for before everything ends it at once.
    let mut desk = carried();
    let now = desk.now();
    let first = Page::Works { later: false };
    let (_, acts) = desk.surface.page_first(first, now).unwrap();
    assert_eq!(desk.heard(acts), ["closed answered", "shown"]);
    assert_eq!(desk.shown["page"]["page"], "works");
    // The document ends by itself: the card is not shown in another.
    let mut desk = carried();
    assert!(desk.falls().is_empty());
    assert!(desk.pass(60_000).is_empty());
    assert!(desk.surface.shown.is_none());
}

/// A form that ended for a card which its home has yet to send stands until
/// that card is here and takes its place, so that the window stays. Whoever
/// asked for the form was told how it ended, and nothing is heard of it again.
#[test]
fn a_page_that_ended_for_a_card_stands_until_the_card_is_here() {
    let ends = |desk: &mut Desk, page: u64| {
        let now = desk.now();
        let acts = desk.surface.yields(page, &home("alice"), card_id(1), now);
        desk.heard(acts)
    };
    let yields = || {
        let mut desk = Desk::new();
        let page = desk.page(security());
        assert!(ends(&mut desk, page).is_empty(), "it stands");
        desk
    };
    let mut desk = yields();
    assert!(desk.surface.shown.is_some() && !desk.surface.is_open());
    assert_eq!(desk.surface.busy(), None);
    let now = desk.now();
    let waits = Waits::default();
    let acts = desk.surface.own(&home("alice"), card_id(1), waits, now);
    assert!(acts.is_empty());
    assert_eq!(desk.card("alice", confirmation(1)), ["shown"]);
    assert!(desk.shown["card"].is_object());
    // None came in its time.
    let mut desk = yields();
    assert!(desk.pass(CARRIED_MS - 1).is_empty());
    assert_eq!(desk.pass(1), ["closed answered", "destroyed"]);
    // Nothing is sent from it any more, but that its person is done with it.
    let mut desk = yields();
    let call = json!({"t": "call", "token": desk.token, "id": 1, "op": "vault.list", "args": {}});
    assert!(desk.respond(call).is_empty());
    assert_eq!(desk.closed(), ["closed answered", "destroyed"]);
    let mut desk = yields();
    assert!(desk.dismisses().is_empty());
    // A card of another home that waited behind the form is another matter.
    // The form's own takes its place, though it came later, and the other is
    // asked after it.
    let mut desk = Desk::new();
    let page = desk.page(security());
    assert!(desk.card("bob", line(2)).is_empty());
    let now = desk.now();
    let waits = Waits::default();
    assert!(
        desk.surface
            .own(&home("alice"), card_id(1), waits, now)
            .is_empty()
    );
    assert!(desk.card("alice", confirmation(1)).is_empty());
    assert_eq!(ends(&mut desk, page), ["shown"]);
    assert_eq!(desk.shown["card"]["title"], "Card 1");
    assert_eq!(desk.surface.waiting(&home("bob")), 1);
    // Where the form's own never comes, the other is shown once the form is
    // over, as after anything that closed.
    let mut desk = Desk::new();
    let page = desk.page(security());
    assert!(desk.card("bob", line(2)).is_empty());
    assert!(ends(&mut desk, page).is_empty());
    assert_eq!(desk.shown["page"]["page"], "form");
    assert_eq!(desk.pass(CARRIED_MS), ["closed answered", "shown"]);
    assert_eq!(desk.shown["card"]["title"], "Card 2");
    // What came of the call that the card is for takes the form's place too.
    let mut desk = yields();
    let now = desk.now();
    let alices = Some(place("alice"));
    let (number, acts) = desk.surface.queue_page(alices, security(), now);
    assert!(desk.heard(acts).is_empty());
    let (alice, came) = (home("alice"), Next::Page(number));
    let acts = desk.surface.comes_of(&alice, card_id(1), came, now);
    assert_eq!(desk.heard(acts), ["shown"]);
}

/// Two homes have a card of one id, which each draws for itself. What came of
/// the one is nothing of the other, which waits for its own home's word.
#[test]
fn what_came_of_a_card_is_of_its_own_home_alone() {
    let mut desk = Desk::showing(line(1));
    desk.arm();
    desk.verdict("deny");
    // Her home says on its stream that it is over before it answers.
    let over = json!({"state": "settled", "verdicts": [], "verdict": "deny"});
    desk.card("alice", card_of(1, over));
    desk.card("bob", line(1));
    desk.arm();
    desk.verdict("deny");
    let busy = refused(Class::Unavailable, "storage_depleted", "Not now.");
    for late in [Ok(()), Err(busy)] {
        let now = desk.now();
        let acts = desk.surface.settled(&home("alice"), card_id(1), late, now);
        assert!(desk.heard(acts).is_empty());
    }
    assert_eq!(desk.settled(1, Ok(())), ["closed answered", "destroyed"]);
}
