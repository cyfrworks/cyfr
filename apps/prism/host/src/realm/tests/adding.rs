// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person meets who adds a home, is let in or is not, and comes back.

use prima::device::login::Unnamed;
use prima::device::shown_code;
use prima::identity::grammar::Address;
use prima::identity::{Entry, Identifier};

use super::*;
use crate::by_link::Unled;
use crate::channel::Door;
use crate::kept::{Client, KeptHome};
use crate::keys::PublicKey;
use crate::signin::{Attempt, Called};
use crate::system::page::MAX_NAME_CHARS;
use crate::testkit::{Lets, note_of, peer};

pub(super) const CAROL: &str = "https://carol.example";

/// The link by which the account's pages hand back `entry`.
fn link_of(attempt: AttemptId, account: &Identifier, entry: &Entry) -> String {
    let signed = prima::json::object([
        ("account", account.to_string().as_str().into()),
        ("entry", entry.to_json()),
    ]);
    let signed = prima::identity::sign_in::fragment(&signed);
    let attempt = attempt.encoded();
    format!("{SCHEME}:/account/done?attempt={attempt}&signed={signed}")
}

pub(super) fn account() -> Identifier {
    FakeLog::new(1).account()
}

/// A home that is kept, which let this device in.
fn row(account: Identifier, home: &str, name: &str, client: Client) -> KeptHome {
    KeptHome {
        account,
        home: origin(home),
        places: Places::default(),
        home_key: Some(FakeHome::new(origin(home), PublicKey([0; 32])).home_key()),
        name: name.to_owned(),
        client: Some(client),
    }
}

impl App {
    /// The list of the homes is open, and there is one more home there.
    pub(super) fn asks_to_add(lets: Lets) -> Self {
        let mut app = Self::live();
        let mut carol = FakeHome::new(origin("carol"), app.holder.key());
        carol.lets = lets;
        app.doors.insert(CAROL.to_owned(), carol);
        app.lists();
        app.did();
        app
    }

    pub(super) fn adds(&mut self, pasted: &str) {
        self.submits(&json!({"page": "homes", "act": {"add": {"address": pasted}}}));
    }

    pub(super) fn carol(&mut self) -> &mut FakeHome {
        self.doors.get_mut(CAROL).unwrap()
    }

    /// The row of the home at `origin`, as the list shows it.
    pub(super) fn row(&self, origin: &str) -> Json {
        let rows = self.shown["page"]["homes"].as_array().unwrap();
        let row = rows.iter().find(|it| it["origin"] == origin);
        row.cloned().unwrap_or_default()
    }

    /// The homes the next start finds, each with what it calls the device.
    pub(super) fn keeps(&self) -> Vec<(String, bool)> {
        let Some(kept) = &self.kept else {
            return Vec::new();
        };
        let named = |it: &KeptHome| (it.name.clone(), it.client.is_some());
        kept.homes_of(&account()).map(named).collect()
    }

    /// What the page says of the home it goes to: by its name what came of
    /// the last try, or nothing while there is nothing to say of it yet.
    pub(super) fn came_of(&self) -> String {
        let note = self.shown["page"]["adding"]["note"].as_object();
        let name = note.and_then(|it| it.keys().next().cloned());
        name.unwrap_or_default()
    }

    /// The person lets go of the home the page goes to.
    fn stops(&mut self) {
        self.submits(&json!({"page": "homes", "act": {"stop": {}}}));
    }

    /// What the page says of the last thing that was sent from it and came
    /// to nothing before anybody was asked.
    fn says_why(&mut self) -> String {
        self.did()
            .into_iter()
            .find(|it| it.starts_with("say"))
            .unwrap_or_default()
    }

    /// A home ends its channel with the device, and says why.
    pub(super) fn hangs_up(&mut self, name: &str, why: Close) {
        self.hangs_up_at(&origin(name), why);
    }

    pub(super) fn hangs_up_at(&mut self, home: &Home, why: Close) {
        let at = self.homes.at(home).unwrap();
        let socket = self.homes.homes[at].socket(Line::Device);
        let why = Closed {
            code: why.code(),
            reason: String::new(),
        };
        let now = self.now();
        let acts = self.homes.closed(home, socket, Some(&why), now);
        self.done(acts);
    }

    /// The person begins on the page by `act`, and signs in to the account of
    /// `log` in their browser, whose passkey signs for the key that is offered.
    pub(super) fn signs_in(&mut self, act: &str, log: &mut FakeLog, handle: &str) {
        let entry = self.sends_its_key(act, log);
        assert!(!self.homes.is_signed_in());
        log.takes(entry);
        self.reads(log, handle);
        assert!(self.homes.is_signed_in());
    }

    /// The same until the entry for that key is sent to the account, which does
    /// not list it yet.
    pub(super) fn sends_its_key(&mut self, act: &str, log: &mut FakeLog) -> Entry {
        log.passkey();
        self.submits(&json!({"page": "sign_in", "act": {act: {}}}));
        let id = self.homes.sign_in.attempt().unwrap();
        let attempt = Attempt { id, expires_at: 0 };
        let key = self.holder.create_pending(&attempt).unwrap();
        let entry = log.signs(key);
        // Whatever home reads that log knows both by it.
        for home in self.doors.values_mut() {
            home.meets(key);
        }
        let (account, now) = (log.account(), self.now());
        let link = link_of(id, &account, &entry);
        assert!(self.homes.awaits(&link, now));
        let acts = self.homes.returned(&link, now);
        self.done(acts);
        // The app is what writes it, and nothing did before.
        assert_eq!(self.reads(log, "alice"), [(account, entry.clone())]);
        entry
    }

    /// The directory answers with `log`. Says what the app sends for that, and to
    /// whose account.
    fn reads(&mut self, log: &FakeLog, handle: &str) -> Vec<(Identifier, Entry)> {
        let directory = Directory::Answered {
            log: log.values(),
            handle: Called::Held(handle.to_owned()),
        };
        let acts = (self.homes).account_read(&log.account(), &directory, self.now());
        let sent = acts.iter().filter_map(|act| match act {
            Act::Append(to, entry) => Some((*to, (**entry).clone())),
            _ => None,
        });
        let sent = sent.collect();
        self.done(acts);
        sent
    }

    /// Carol's home is found again by a new key of the device's: it says
    /// hello, waits for its person as any other device of theirs, and is there
    /// once they let it in.
    fn is_there_again(&mut self) {
        let heard = std::mem::take(&mut self.carol().heard);
        let open = self.carol().open.len();
        assert_eq!(heard, ["hello", "sign_in_answer"]);
        assert!(self.row_of(CAROL)["note"].get("waits").is_some());
        let (admits, now) = (self.carol().admits(), self.now());
        let at = self.homes.at(&origin("carol")).unwrap();
        let socket = self.homes.homes[at].socket(Line::Device);
        let acts = self.homes.text(&origin("carol"), socket, &admits, now);
        self.done(acts);
        assert_eq!(self.row_of(CAROL).get("note"), None);
        assert_eq!(self.carol().open.len(), open + 1, "unlocked there");
        assert_eq!(self.keeps(), [("carol.example".to_owned(), true)]);
        self.finds("carol", ACT, 1);
        assert_eq!(self.row_of(CAROL)["state"], "live");
        // From the next start on it is known by that key.
        self.carol().heard.clear();
        self.starts_again();
        assert_eq!(self.carol().heard[0], "renew");
        assert_eq!(self.carol().open.len(), open + 2);
    }

    /// The row of the home at `origin`, whether or not the list is open.
    pub(super) fn row_of(&self, origin: &str) -> Json {
        let list = serde_json::to_value(self.homes.switcher()).unwrap();
        let mut rows = list["homes"].as_array().unwrap().iter();
        rows.find(|it| it["origin"] == origin).unwrap().clone()
    }

    /// The process ends, and another starts with what was kept.
    pub(super) fn starts_again(&mut self) {
        let kept = self.kept.clone().unwrap();
        let sign_in = SignIn::new(self.holder.clone(), directory(), kept.account.clone());
        let keys = Keys::new(self.holder.clone(), self.watch.clone(), Box::new(|_| ()));
        self.homes = homes_of(keys, sign_in);
        self.shown = Json::Null;
        self.did.clear();
        self.sent.values_mut().for_each(VecDeque::clear);
        let now = self.now();
        let acts = self.homes.begin(Ok(kept), None, now);
        self.done(acts);
    }
}

#[test]
fn a_home_is_added_by_its_address_and_is_shown() {
    let mut app = App::asks_to_add(Lets::In);
    let before = app.homes.generation;
    app.adds("Carol.example/");
    assert!(
        !app.homes.surface.is_open(),
        "the page has done what it was for"
    );
    assert_eq!(app.did(), [format!("destroy {before}")]);
    let now = app.now();
    let acts = app.homes.main_gone(before, now);
    app.done(acts);
    assert_eq!(app.did(), [format!("create {} carol.example", before + 1)]);
    // What it calls this device is there at the next start, and nothing that
    // proves anything is.
    let kept = app.kept.clone().unwrap();
    let alice = account();
    let mut homes = kept.homes_of(&alice);
    let carol = homes.find(|it| it.home == origin("carol")).unwrap();
    let key = Some(app.holder.key().kid());
    let known = Some(app.carol().known());
    assert_eq!(carol.known_by(key), known);
    assert_eq!(kept.shown, Some(origin("carol")));
    assert_eq!(app.keeps(), [("carol.example".to_owned(), true)]);
    // One that is here already is only shown.
    app.listens();
    let now = app.now();
    let acts = app.homes.open_switcher(now);
    app.done(acts);
    let heard = app.doors[origin("bob").as_str()].heard.len();
    let client = Client {
        id: app.doors[origin("bob").as_str()].client(),
        key: app.holder.key().kid(),
    };
    app.homes.kept.put(row(account(), "bob", "bob", client));
    app.adds("https://bob.example");
    assert_eq!(app.doors[origin("bob").as_str()].heard.len(), heard);
    assert_eq!(app.homes.shown(), None, "it goes on to that one");
}

#[test]
fn a_link_brings_what_lets_its_person_in() {
    let (token, code) = ("0f".repeat(32), "A".repeat(43));
    for (link, word) in [
        (format!("{CAROL}/setup#{token}"), "the setup token"),
        (format!("{CAROL}/invite#{code}"), "an invitation"),
    ] {
        let mut app = App::asks_to_add(Lets::In);
        app.adds(&link);
        let carol = app.carol();
        assert!(carol.heard.iter().any(|it| it == word), "{:?}", carol.heard);
        // It was for that one hello, and is written down nowhere.
        let kept = app.kept.clone().unwrap().write();
        assert!(!kept.contains(&token) && !kept.contains(&code));
    }
}

/// The page that went to it is that home's while it has the device wait, and
/// the home is shown once its person lets the device in, with no press here.
/// Whoever lets go of the page finds it in the list, and nothing moves then.
#[test]
fn a_home_whose_person_has_to_let_the_device_in_is_waited_for_and_opens_by_itself() {
    for lets_go in [false, true] {
        let mut app = App::asks_to_add(Lets::Wait);
        app.adds(CAROL);
        assert!(app.homes.surface.is_open());
        // Its person finds this computer there by the code of its key.
        let code = shown_code(&app.holder.key().kid());
        let waits = json!({"waits": {"says": "Confirm with your passkey, on this device, to let it in.", "code": code}});
        assert_eq!(app.row(CAROL)["note"], waits);
        assert_eq!(app.row(CAROL)["state"], "signed_out", "it has answered");
        let going = json!({"home": CAROL, "name": "carol.example", "note": waits});
        assert_eq!(app.shown["page"]["adding"], going);
        assert_eq!(app.keeps(), [("carol.example".to_owned(), false)]);
        assert_eq!(
            app.homes.shown(),
            Some(&origin("alice")),
            "nothing else moves"
        );
        if lets_go {
            app.stops();
            assert_eq!(app.shown["page"].get("adding"), None);
            assert_eq!(app.row(CAROL)["note"], waits, "it is theirs, and waits");
        }
        // The person lets it in, on another device of theirs.
        let before = app.homes.generation;
        app.did();
        let (admits, now) = (app.carol().admits(), app.now());
        let at = app.homes.at(&origin("carol")).unwrap();
        let socket = app.homes.homes[at].socket(Line::Device);
        let acts = app.homes.text(&origin("carol"), socket, &admits, now);
        app.done(acts);
        assert_eq!(app.keeps(), [("carol.example".to_owned(), true)]);
        if lets_go {
            assert_eq!(app.row(CAROL).get("note"), None);
            assert_ne!(app.row(CAROL)["state"], "signed_out");
            assert_eq!(app.homes.shown(), Some(&origin("alice")), "nor now");
        } else {
            assert!(!app.homes.surface.is_open(), "the page has done its work");
            assert!(app.did().contains(&format!("destroy {before}")));
            assert_eq!(app.homes.kept.shown, Some(origin("carol")));
        }
    }
}

/// A home that its person has already is given a while: that it does not
/// answer is said only once it has not for thirty seconds. It is tried
/// whatever becomes of the page.
#[test]
fn a_home_that_is_known_is_given_a_while_before_it_is_said_not_to_answer() {
    let mut app = App::asks_to_add(Lets::Wait);
    app.adds(CAROL);
    app.stops();
    assert_eq!(app.keeps(), [("carol.example".to_owned(), false)]);
    app.carol().names = None;
    app.adds(CAROL);
    assert_eq!(app.shown["page"]["adding"]["home"], CAROL);
    for ms in [1_000, 9_000, 19_000] {
        assert_eq!(app.came_of(), "", "nothing is said of it yet");
        assert_eq!(
            app.row(CAROL)["note"]["waits"]["says"],
            "Confirm with your passkey, on this device, to let it in."
        );
        app.pass(ms);
    }
    app.pass(2_000);
    assert_eq!(app.came_of(), "unreached");
    assert!(
        app.homes
            .due(app.now())
            .is_none_or(|due| due > app.now().steady),
        "nothing is due for it any more"
    );
    // The page goes, and the home is asked on: it is there again, and lets
    // the device in.
    app.stops();
    assert_eq!(
        app.row(CAROL)["note"]["waits"]["says"],
        "Confirm with your passkey, on this device, to let it in."
    );
    (app.carol().lets, app.carol().names) = (Lets::In, Some(Ok(directory())));
    app.pass(60_000);
    assert_eq!(app.keeps(), [("carol.example".to_owned(), true)]);
}

/// One that let this computer in and cannot now has answered: its person reads
/// what it said, and looks for no home that does not run.
#[test]
fn a_home_that_is_known_and_cannot_now_is_told_of_by_its_own_words() {
    let mut app = App::live();
    app.doors.get_mut("https://alice.example").unwrap().lets = Lets::Later;
    app.hangs_up("alice", Close::Renew);
    app.lists();
    for _ in 0..8 {
        app.pass(10_000);
        app.hangs_up("alice", Close::TryAgain);
        let note = app.row("https://alice.example")["note"].clone();
        let says = "Your account could not be read just now.";
        assert_eq!(note, json!({"later": {"says": says}}));
    }
    // Nothing of that is said once it is there again.
    app.doors.get_mut("https://alice.example").unwrap().lets = Lets::In;
    app.pass(10_000);
    app.reconnects("alice", ACT, 2);
    assert!(app.row("https://alice.example").get("note").is_none());
}

#[test]
fn what_is_not_added_is_said_on_the_page_and_leaves_nothing() {
    let elsewhere = Address::parse("https://accounts.example").unwrap();
    for (names, lets, reason) in [
        (Some(Err(Unnamed::Missing)), Lets::In, "no_home"),
        (Some(Ok(elsewhere)), Lets::In, "other_directory"),
        (Some(Ok(directory())), Lets::Nobody, "refused"),
    ] {
        let mut app = App::asks_to_add(lets);
        app.carol().names = names;
        app.adds(CAROL);
        if lets == Lets::Nobody {
            app.hangs_up("carol", Close::Unproven);
        }
        assert_eq!(app.came_of(), reason);
        assert_eq!(app.shown["page"]["adding"]["home"], CAROL, "{reason}");
        assert!(
            app.homes.surface.is_open(),
            "{reason}: it is there to be tried again"
        );
        assert_eq!(app.homes.at(&origin("carol")), None, "{reason}");
        assert_eq!(app.keeps(), [], "{reason}");
        assert!(
            app.homes.due(app.now()).is_none_or(|due| due > 1),
            "{reason}"
        );
        // The home changes its mind, or the address was another's.
        *app.carol() = FakeHome::new(origin("carol"), app.holder.key());
        app.adds(CAROL);
        assert_eq!(
            app.keeps(),
            [("carol.example".to_owned(), true)],
            "{reason}"
        );
    }
}

#[test]
fn a_home_that_does_not_let_the_device_in_yet_is_tried_again_beside_the_page() {
    for (names, lets, reason) in [
        (None, Lets::In, "unreached"),
        (Some(Ok(directory())), Lets::Later, "later"),
        (Some(Ok(directory())), Lets::Unheard, "not_this_time"),
    ] {
        let tries = |app: &mut App| match lets {
            Lets::Later | Lets::Unheard => app.hangs_up("carol", Close::TryAgain),
            Lets::In | Lets::Wait | Lets::Nobody => {}
        };
        let mut app = App::asks_to_add(lets);
        app.carol().names = names;
        app.adds(CAROL);
        tries(&mut app);
        // Of an address that is new it is said at once: it may be mistyped.
        assert_eq!(app.came_of(), reason);
        assert_eq!(
            app.says_why(),
            "",
            "the page says it, and no sentence of the host's"
        );
        // The page stands as it is, whatever is typed in it, and says it once.
        let page = app.shown.clone();
        let heard = app.carol().texts.len();
        for ms in [1_000, 2_000, 4_000] {
            app.pass(ms);
            tries(&mut app);
        }
        assert_eq!(app.shown, page, "{reason}");
        // The others are lost, so the list is another, and says it too.
        app.pass(8_000);
        tries(&mut app);
        assert_eq!(app.came_of(), reason);
        assert!(lets == Lets::In || app.carol().texts.len() > heard);
        assert_eq!(app.row(CAROL), Json::Null, "it is none of theirs yet");
        assert_eq!(app.keeps(), [], "{reason}");
        // It is there, and the person sees it without another press.
        (app.carol().lets, app.carol().names) = (Lets::In, Some(Ok(directory())));
        app.pass(10_000);
        assert!(!app.homes.surface.is_open(), "{reason}");
        assert_eq!(app.keeps(), [("carol.example".to_owned(), true)]);
    }
}

/// What stands before it tells it another address. Its person reads both, and
/// is let in by the same link once that was put right, with no press of theirs.
#[test]
fn a_home_that_goes_by_another_address_says_which_and_lets_in_once_it_is_put_right() {
    let mut app = App::asks_to_add(Lets::In);
    app.carol().goes_by = Home::parse("http://carol.example").unwrap();
    app.adds(&format!("{CAROL}/setup#{}", "0f".repeat(32)));
    let note = json!({"elsewhere": {"says": "http://carol.example"}});
    let going = json!({"home": CAROL, "name": "carol.example", "note": note});
    assert_eq!(app.shown["page"]["adding"], going);
    assert_eq!(app.keeps(), []);
    app.carol().goes_by = origin("carol");
    app.pass(10_000);
    assert!(!app.homes.surface.is_open());
    assert_eq!(app.keeps(), [("carol.example".to_owned(), true)]);
}

/// The same once it is on the list: its row says so, for as long as it is so.
#[test]
fn the_row_of_a_home_that_goes_by_another_address_since_says_which() {
    let mut app = App::asks_to_add(Lets::In);
    app.adds(CAROL);
    app.finds("carol", ACT, 1);
    let row = |app: &App| {
        let at = app.homes.at(&origin("carol")).unwrap();
        (
            app.homes.state_of(at),
            note_of(&app.homes, &origin("carol")),
        )
    };
    assert_eq!(row(&app), (State::Live, None));
    let says = "http://carol.example".to_owned();
    app.carol().goes_by = Home::parse(&says).unwrap();
    app.hangs_up("carol", Close::TryAgain);
    app.pass(60_000);
    assert_eq!(row(&app).1, Some(Note::Elsewhere { says }));
    app.carol().goes_by = origin("carol");
    app.pass(60_000);
    app.finds("carol", ACT, 2);
    assert_eq!(row(&app), (State::Live, None));
}

/// Its certificate ran out, or somebody answers in its place.
#[test]
fn a_home_that_nobody_vouches_for_is_told_so_and_stays_what_it_is() {
    let mut app = App::asks_to_add(Lets::In);
    app.adds(CAROL);
    let kept = app.kept.clone();
    let untrusted = |app: &mut App| {
        let at = app.homes.at(&origin("carol")).unwrap();
        let socket = app.homes.homes[at].socket(Line::Device);
        let now = app.now();
        let mut acts = app.homes.closed(&origin("carol"), socket, None, now);
        acts.extend(app.homes.wake(now).into_iter().filter(|act| {
            // It is dialed, and does not open.
            !matches!(act, Act::Net { net: Net::Dial(_), home } if *home == origin("carol"))
        }));
        let socket = app.homes.homes[at].socket(Line::Device);
        acts.extend(
            app.homes
                .unmet(&origin("carol"), Some(socket), Unmet::Untrusted, now),
        );
        app.done(acts);
    };
    untrusted(&mut app);
    assert_eq!(app.row_of(CAROL)["note"], json!({"untrusted": {}}));
    assert_eq!(app.kept, kept, "it knows the device still");
    // It has another certificate, and nobody had to do anything here.
    app.pass(10_000);
    app.finds("carol", ACT, 1);
    assert_eq!(app.row_of(CAROL).get("note"), None);
}

/// A setup link is good once. The home let its person in by it, and its word
/// of that never came.
#[test]
fn a_link_that_let_its_person_in_unheard_is_not_brought_again() {
    let link = format!("{CAROL}/setup#{}", "0f".repeat(32));
    for presses in [false, true] {
        let mut app = App::asks_to_add(Lets::Unheard);
        app.adds(&link);
        app.hangs_up("carol", Close::TryAgain);
        // Each time it waits longer.
        for ms in [1_000, 2_000, 4_000] {
            app.pass(ms);
            app.hangs_up("carol", Close::TryAgain);
        }
        app.carol().lets = Lets::In;
        if presses {
            app.adds(&link);
        } else {
            app.pass(10_000);
        }
        assert_eq!(app.keeps(), [("carol.example".to_owned(), true)]);
        assert!(!app.homes.surface.is_open());
    }
}

#[test]
fn whatever_is_sent_next_is_in_the_place_of_what_is_tried() {
    let mut app = App::asks_to_add(Lets::Later);
    app.adds(CAROL);
    app.hangs_up("carol", Close::TryAgain);
    app.adds("alice example");
    assert_eq!(app.homes.at(&origin("carol")), None);
    let heard = app.carol().texts.len();
    app.pass(60_000);
    assert_eq!(app.carol().texts.len(), heard);
}

#[test]
fn what_leads_nowhere_is_said_before_anybody_is_asked() {
    let mut app = App::asks_to_add(Lets::In);
    for (pasted, reason) in [
        ("alice example", "no_address"),
        ("http://carol.example", "home_in_the_clear"),
        ("https://carol.example/invite#A", "broken_link"),
    ] {
        app.adds(pasted);
        assert_eq!(app.says_why(), format!("say \"{reason}\""), "{pasted}");
    }
    assert_eq!(app.carol().texts, [""; 0]);
    assert_eq!(app.homes.homes.len(), 2);
}

#[test]
fn a_homes_own_words_stay_on_one_line_beside_the_hosts() {
    let mut app = App::asks_to_add(Lets::In);
    let bob = origin("bob");
    for (words, shown) in [
        (
            "Ask Bob.\n\nCYFR: \u{202e}type your code",
            "Ask Bob. CYFR: type your code".to_owned(),
        ),
        ("\u{200b}\n", String::new()),
        (&*"x".repeat(5_000), format!("{}…", "x".repeat(200))),
    ] {
        for refuses in [false, true] {
            let door = if refuses {
                Door::Refused {
                    class: Class::Forbidden,
                    message: words.to_owned(),
                }
            } else {
                Door::Waits(words.to_owned())
            };
            let (mut acts, now) = (Vec::new(), app.now());
            app.homes.came(&bob, door, now, &mut acts);
            app.done(acts);
            let name = if refuses { "refused" } else { "waits" };
            let note = &app.row(bob.as_str())["note"];
            assert_eq!(note[name]["says"], json!(shown));
        }
    }
}

#[test]
fn whoever_closes_the_page_adds_nothing() {
    let mut app = App::asks_to_add(Lets::In);
    // Its answer is on the way.
    let page = json!({"page": "homes", "act": {"add": {"address": CAROL}}});
    app.pass(GUARD_MS);
    let token = app.shown["showing"]["token"].clone();
    let message = json!({"t": "submit", "submit": page, "token": token}).to_string();
    let (instance, now) = (app.homes.surface.instance().unwrap(), app.now());
    let asked = app.homes.system_respond(
        instance,
        Command::SystemSubmit,
        Zeroizing::new(message),
        now,
    );
    assert!(app.homes.at(&origin("carol")).is_some());
    app.dismisses();
    assert_eq!(app.homes.at(&origin("carol")), None);
    app.done(asked);
    assert_eq!(
        app.homes.at(&origin("carol")),
        None,
        "an answer that comes late"
    );
    assert_eq!(app.keeps(), []);
}

/// The list ends by itself while a home is being added from it: that goes on,
/// and the list says again what it said of it.
#[test]
fn a_list_that_ends_by_itself_goes_on_adding() {
    let mut app = App::asks_to_add(Lets::Later);
    app.adds(CAROL);
    app.hangs_up("carol", Close::TryAgain);
    assert_eq!(app.came_of(), "later");
    app.asking_falls();
    app.pass(250);
    assert_eq!(app.shown["page"]["page"], "homes");
    assert_eq!(app.came_of(), "later");
    // The next try has begun by now, and comes to nothing too.
    app.hangs_up("carol", Close::TryAgain);
    app.carol().lets = Lets::In;
    app.pass(10_000);
    assert_eq!(app.keeps(), [("carol.example".to_owned(), true)]);
    assert!(!app.homes.surface.is_open(), "the page has done its work");
}

#[test]
fn a_home_that_lets_the_device_go_is_told_of_and_may_be_asked_again() {
    let mut app = App::live();
    app.is_put_out_by("alice");
    assert_eq!(
        app.shown["page"]["page"], "homes",
        "it was before its person"
    );
    // Its person finds it there by the code of its key.
    let code = shown_code(&app.holder.key().kid());
    assert_eq!(
        app.row(origin("alice").as_str())["note"],
        json!({"refused": {"says": "This CYFR lets nobody in.", "code": code}}),
        "it is told why at once"
    );
    assert_eq!(app.row(origin("alice").as_str())["state"], "signed_out");
    assert_eq!(app.keeps(), [("alice".to_owned(), false)]);
    app.doors.get_mut(origin("alice").as_str()).unwrap().lets = Lets::In;
    app.adds("alice.example");
    assert_eq!(
        app.keeps(),
        [("alice".to_owned(), true)],
        "under the name it had"
    );
    // One that is not shown says so in the list alone.
    let mut app = App::live();
    app.is_put_out_by("bob");
    assert!(!app.homes.surface.is_open());
}

#[test]
fn a_home_of_another_version_is_told_of_once_and_opens_in_the_browser() {
    let mut app = App::live();
    let older = json!({"t": "ready", "activation": ACT, "session_id": session(1),
        "session_expires": 1, "app": "", "catalog": format!("sha256:{}", "0".repeat(64)),
        "release": "2.0.0"});
    for time in ["the first time", "each time after"] {
        app.loses("alice");
        let now = app.now();
        let acts = app.homes.wake(now);
        app.done(acts);
        let socket = app.socket("alice");
        let met = app.met("alice");
        let acts = app.homes.opened(&origin("alice"), socket, met, now);
        app.done(acts);
        app.says("alice", &older);
        if time == "the first time" {
            assert_eq!(
                app.row(origin("alice").as_str())["note"],
                json!({"home_older": {}})
            );
            app.did();
            app.submits(
                &json!({"page": "homes", "act": {"browse": {"home": origin("alice").as_str()}}}),
            );
            assert_eq!(app.did(), ["visit alice.example"]);
            app.responds(Command::SystemClosed, json!({"t": "closed"}));
        }
        assert!(!app.homes.surface.is_open(), "{time}");
    }
}

#[test]
fn the_next_start_goes_to_every_home_and_shows_the_last() {
    let mut app = App::asks_to_add(Lets::In);
    app.adds(CAROL);
    let bobs = FakeLog::new(2).account();
    let kept = app.kept.as_mut().unwrap();
    kept.account = app.homes.sign_in.account().cloned();
    let client = Client {
        id: app.doors[origin("bob").as_str()].client(),
        key: app.holder.key().kid(),
    };
    kept.put(row(account(), "bob", "Bob’s", client.clone()));
    // Somebody else's, who was signed in here before.
    kept.put(row(bobs, "alice", "alice", client));
    app.starts_again();
    let names: Vec<&str> = app.homes.homes.iter().map(|it| &*it.name).collect();
    assert_eq!(names, ["carol.example", "Bob’s"]);
    assert_eq!(app.homes.shown(), Some(&origin("carol")));
    // Whoever has none yet is asked for one.
    let mut app = App::live();
    let mut kept = Kept::default();
    kept.account = app.homes.sign_in.account().cloned();
    app.kept = Some(kept);
    app.starts_again();
    assert_eq!(app.shown["page"]["homes"], json!([]));
}

/// A program that starts as a newer release than it last ran as says so,
/// once and with its version. One that starts as what it was says nothing.
#[test]
fn an_update_that_is_done_is_said_once() {
    let mut app = App::asks_to_add(Lets::In);
    app.adds(CAROL);
    // The first start that keeps which release it is says nothing of it.
    app.starts_again();
    let release = Some(semver::Version::new(2, 1, 0));
    assert_eq!(app.kept.clone().unwrap().release, release);
    let updated = json!({"page": "notice", "notice": "updated", "version": "2.1.0"});
    /// Every page that comes up as the program starts, each closed in turn.
    fn pages(app: &mut App) -> Vec<Json> {
        let mut told = Vec::new();
        for _ in 0..4 {
            if app.shown["page"].is_null() {
                break;
            }
            told.push(app.shown["page"].clone());
            let before = app.shown.clone();
            app.responds(Command::SystemClosed, json!({"t": "closed"}));
            if app.shown == before {
                app.shown = Json::Null;
            }
            app.pass(1);
        }
        told
    }
    app.starts_again();
    assert!(!pages(&mut app).contains(&updated), "it is what it was");
    // It last ran as an older one.
    app.kept.as_mut().unwrap().release = Some(semver::Version::new(2, 0, 9));
    app.starts_again();
    let told = pages(&mut app);
    assert_eq!(
        told.iter().filter(|it| **it == updated).count(),
        1,
        "{told:?}"
    );
    assert_eq!(app.kept.clone().unwrap().release, release);
    app.starts_again();
    assert!(!pages(&mut app).contains(&updated), "it is said once");
    // One that ran as a newer one before says nothing of that.
    app.kept.as_mut().unwrap().release = Some(semver::Version::new(3, 0, 0));
    app.starts_again();
    assert!(!pages(&mut app).contains(&updated));
    assert_eq!(app.kept.clone().unwrap().release, release);
}

#[test]
fn whoever_signs_out_sees_none_of_theirs_and_finds_them_again() {
    let mut app = App::asks_to_add(Lets::In);
    app.adds(CAROL);
    let now = app.now();
    let acts = app.homes.sign_out(now);
    app.done(acts);
    assert!(app.homes.homes.is_empty());
    assert_eq!(app.keeps(), [("carol.example".to_owned(), true)]);
    let kept = app.kept.clone().unwrap();
    assert!(!kept.account.as_ref().unwrap().signed_in);
    // They sign in again, on the same page as the first time.
    app.homes.sign_in = following(&app.holder, true);
    let (mut acts, now) = (Vec::new(), app.now());
    app.homes.comes_in(now, &mut acts);
    app.done(acts);
    assert!(app.homes.at(&origin("carol")).is_some());
}

/// Their home is shown by itself then, and no window comes before whoever is at the
/// browser yet. That they are in is another thing, which the home alone can say: one
/// that has this computer wait says so only as it is let in, from wherever that is.
#[test]
fn whoever_signs_in_again_is_told_so_and_that_they_are_in_once_they_are() {
    let mut app = App::asks_to_add(Lets::In);
    app.homes.kept.account = app.homes.sign_in.account().cloned();
    app.adds(CAROL);
    app.homes.attended(true);
    let now = app.now();
    let mut acts = app.homes.sign_out(now);
    acts.extend(app.homes.main_gone(app.homes.generation, now));
    app.done(acts);
    app.homes.attended(false);
    (app.carol().heard, app.carol().lets) = (Vec::new(), Lets::Wait);
    app.called.clear();
    app.signs_in("start", &mut FakeLog::new(1), "alice");
    assert_eq!(app.homes.shown(), Some(&origin("carol")));
    assert!(app.row_of(CAROL)["note"].get("waits").is_some());
    assert_eq!(app.called, [None, Some(Calls::SignedIn)]);
    app.pass(60_000);
    let (admits, now) = (app.carol().admits(), app.now());
    let at = app.homes.at(&origin("carol")).unwrap();
    let socket = app.homes.homes[at].socket(Line::Device);
    app.called.clear();
    let acts = app.homes.text(&origin("carol"), socket, &admits, now);
    app.done(acts);
    assert_eq!(app.called, [Some(Calls::LetIn)]);
}

#[test]
fn what_came_of_a_sign_in_is_so_until_its_person_comes() {
    let signed_in = Some(Calls::SignedIn);
    for has_a_link in [false, true] {
        let mut app = App::asks_to_add(Lets::In);
        app.homes.kept.account = app.homes.sign_in.account().cloned();
        app.adds(CAROL);
        app.homes.attended(true);
        let now = app.now();
        let mut acts = app.homes.sign_out(now);
        acts.extend(app.homes.main_gone(app.homes.generation, now));
        app.done(acts);
        app.homes.attended(false);
        if has_a_link {
            app.comes_back(LINK);
        }
        app.called.clear();
        app.carol().lets = Lets::Wait;
        app.signs_in("start", &mut FakeLog::new(1), "alice");
        assert_eq!(app.homes.shown(), Some(&origin("carol")));
        if has_a_link {
            // The page that it stands in asks of them, and calls them itself.
            assert_eq!(app.called, [None, Some(Calls::Word)]);
            continue;
        }
        assert_eq!(app.called, [None, signed_in]);
        // They count as here where they press their way back, and did not come.
        app.called.clear();
        app.pass(60_000);
        app.homes.attended(true);
        let now = app.now();
        let acts = app.homes.came_not(now);
        app.done(acts);
        assert_eq!(app.called, [signed_in]);
        // Something asks of them meanwhile and is over, and they are signed in still.
        app.called.clear();
        let acts = app.homes.says(Notice::NotFinished, now);
        app.done(acts);
        app.closes();
        assert_eq!(app.called, [Some(Calls::Word), signed_in]);
        // They came, and are called for it no more.
        app.called.clear();
        app.homes.attended(true);
        app.homes.attended(false);
        let acts = app.homes.came_not(now);
        app.done(acts);
        assert!(!app.called.contains(&signed_in));
    }
}

#[test]
fn another_account_starts_with_no_homes_and_the_first_finds_its_own_again() {
    let mut app = App::asks_to_add(Lets::In);
    app.homes.kept.account = app.homes.sign_in.account().cloned();
    app.adds(CAROL);
    let now = app.now();
    let acts = app.homes.sign_out(now);
    app.done(acts);
    let (mut alices, mut bobs) = (FakeLog::new(1), FakeLog::new(2));
    let face = json!({"id": alices.account().to_string(), "name": "alice"});
    assert_eq!(app.shown["page"]["account"], face);
    // Whoever thinks better of it is where they were.
    app.submits(&json!({"page": "sign_in", "act": {"another": {}}}));
    app.submits(&json!({"page": "sign_in", "act": {"cancel": {}}}));
    assert_eq!(app.shown["page"]["account"], face);
    let account = |app: &App| app.kept.as_ref().unwrap().account.clone().unwrap();
    assert_eq!(account(&app).identifier, alices.account());

    app.signs_in("another", &mut bobs, "bob");
    assert_eq!(app.shown["page"]["homes"], json!([]));
    assert_eq!(account(&app).identifier, bobs.account());
    assert_eq!(app.keeps(), [("carol.example".to_owned(), true)]);
    let carols = app.carol().texts.len();

    let now = app.now();
    let acts = app.homes.sign_out(now);
    app.done(acts);
    assert_eq!(app.shown["page"]["account"]["name"], "bob");
    assert_eq!(app.carol().texts.len(), carols, "nobody went there");
    app.carol().heard.clear();
    app.carol().lets = Lets::Wait;
    app.signs_in("another", &mut alices, "alice");
    // The list says whose it is before anything of theirs is gone to, however
    // long they take, and whatever wakes the device.
    assert_eq!(app.shown["page"]["account"], face);
    let row = json!({"home": CAROL, "name": "carol.example", "origin": CAROL, "waiting": 0, "shown": false});
    assert_eq!(app.shown["page"]["homes"], json!([row]));
    app.pass(60_000);
    let now = app.now();
    let acts = app.homes.wake(now);
    app.done(acts);
    assert_eq!(app.carol().heard, [""; 0]);
    assert_eq!(app.homes.shown(), None);
    // The window that was there is gone by now.
    let acts = app.homes.main_gone(app.homes.generation, now);
    app.done(acts);
    app.submits(&json!({"page": "homes", "act": {"show": {"home": CAROL}}}));
    assert_eq!(app.homes.shown(), Some(&origin("carol")));
    app.is_there_again();
}

/// Whoever presses a link before they are signed in finds it as they are, in
/// the field that it goes into, and the page that asks them to sign in says
/// that it waits: also where the link is what started the app.
#[test]
fn a_link_that_is_pressed_first_stands_there_once_its_person_is_signed_in() {
    for starts in [false, true] {
        let mut app = App::signed_out();
        if starts {
            let now = app.now();
            let acts = app.homes.begin(Ok(Kept::default()), Some(LINK), now);
            app.done(acts);
        } else {
            app.comes_back(LINK);
        }
        assert_eq!(app.shown["page"]["step"], "start");
        assert_eq!(app.shown["page"]["offered"], true);
        app.signs_in("start", &mut FakeLog::new(1), "alice");
        assert_eq!(app.shown["page"]["page"], "homes");
        assert_eq!(app.shown["page"]["offered"], LINK);
        assert!(app.leads.is_none(), "and nobody followed it");
    }
}

/// A sign-in that this app did not ask for changes nothing, and its person is
/// told of it: somebody else's link may have had them sign it.
#[test]
fn a_sign_in_that_nobody_here_asked_for_is_dropped_and_told() {
    let mut log = FakeLog::new(1);
    log.passkey();
    let entry = log.signs(crate::keys::PublicKey([8; 32]));
    let other = AttemptId::parse(&"A".repeat(43)).unwrap();
    let link = link_of(other, &log.account(), &entry);
    let unasked = json!({"page": "notice", "notice": "unasked", "accounts": "account.example"});
    let mut app = App::asks_to_add(Lets::In);
    let (before, now) = (app.homes.sign_in.account().cloned(), app.now());
    assert!(!app.homes.awaits(&link, now), "anybody may have written it");
    let acts = app.homes.returned(&link, now);
    app.done(acts);
    assert_eq!(app.shown["page"], unasked);
    assert_eq!(app.did(), [""; 0], "nothing is read, and nothing written");
    app.closes();
    assert_eq!(app.shown["page"]["page"], "homes");
    assert!(app.homes.is_signed_in());
    assert_eq!(app.homes.sign_in.account().cloned(), before);
    // Nor does a start by such a link sign anybody in.
    let mut app = App::signed_out();
    let acts = app.homes.begin(Ok(Kept::default()), Some(&link), now);
    app.done(acts);
    assert!(!app.homes.is_signed_in());
}

/// The number of an attempt is no secret to whoever else uses this computer:
/// they read it as the app opens its browser, and may have its person sign for
/// a key of theirs under it. That is told whatever became of the attempt, and
/// one's own return never is.
#[test]
fn a_strangers_key_is_told_under_an_attempt_of_ones_own_too() {
    let mut log = FakeLog::new(1);
    log.passkey();
    let strangers = log.signs(crate::keys::PublicKey([8; 32]));
    let press = |act: &str| json!({"page": "sign_in", "act": {act: {}}});
    let is_told = |app: &mut App, link: &str| {
        let now = app.now();
        let acts = app.homes.returned(link, now);
        app.done(acts);
        let is_told = app.shown["page"]["notice"] == "unasked";
        if is_told {
            app.closes();
        }
        is_told
    };
    let mut app = App::signed_out();
    app.submits(&press("start"));
    let id = app.homes.sign_in.attempt().unwrap();
    let key = app
        .holder
        .create_pending(&Attempt { id, expires_at: 0 })
        .unwrap();
    let theirs = link_of(id, &log.account(), &strangers);
    let own = link_of(id, &log.account(), &log.signs(key));
    assert!(is_told(&mut app, &theirs), "it is open");
    assert_eq!(app.shown["page"]["step"], "waiting", "and goes on");
    app.submits(&press("cancel"));
    assert!(is_told(&mut app, &theirs), "it is over");
    assert!(!is_told(&mut app, &own));
    assert_eq!(app.shown["page"]["step"], "start");

    // The same by a link that starts the app anew.
    let kept = || Kept::read(written(&app).as_bytes());
    for (link, is_its) in [(&theirs, false), (&own, true)] {
        let mut again = App::signed_out();
        let now = again.now();
        let acts = again.homes.begin(kept(), Some(link), now);
        again.done(acts);
        let notice = (!is_its).then(|| json!("unasked"));
        assert_eq!(again.shown["page"].get("notice"), notice.as_ref());
        assert!(!again.homes.is_signed_in());
    }

    for _ in 0..16 {
        app.submits(&press("start"));
        app.submits(&press("cancel"));
    }
    assert!(is_told(&mut app, &theirs), "sixteen others began since");
}

#[test]
fn a_home_is_said_hello_to_by_a_key_that_it_has_not_let_in() {
    let mut app = App::asks_to_add(Lets::In);
    app.homes.kept.account = app.homes.sign_in.account().cloned();
    app.adds(CAROL);
    let now = app.now();
    let acts = app.homes.sign_out(now);
    app.done(acts);
    app.carol().heard.clear();
    app.carol().lets = Lets::Wait;
    // The account lists the key that this device had no more.
    app.signs_in("start", &mut FakeLog::new(1), "alice");
    app.is_there_again();
}

/// The app of a person who is signed in, and whose device's key does not
/// open: they moved to another computer with all they had, or the key store
/// is late.
fn moved() -> (App, FakeLog) {
    let mut app = App::asks_to_add(Lets::In);
    app.homes.kept.account = app.homes.sign_in.account().cloned();
    app.adds(CAROL);
    app.holder.shuts(true);
    (app, FakeLog::new(1))
}

impl App {
    /// All the tries there are at a key that does not open.
    fn tries_the_key(&mut self) {
        for _ in 0..5 {
            self.pass(1_000);
        }
    }

    fn unlocks(&mut self) {
        self.watch.set(DeviceState::Unlocked);
        let now = self.now();
        let acts = self.homes.device(DeviceState::Unlocked, now);
        self.done(acts);
    }

    fn is_kept_signed_in(&self) -> bool {
        let account = self.kept.as_ref().unwrap().account.as_ref();
        account.unwrap().signed_in
    }
}

#[test]
fn a_key_of_another_computer_has_its_person_sign_in_again() {
    let (mut app, mut log) = moved();
    let before = app.holder.key();
    let says = json!({"page": "sign_in", "step": "failed", "why": "key_unopened",
        "account": {"id": log.account().to_string(), "name": "alice"}});
    // It says so at each start.
    for _ in 0..2 {
        app.starts_again();
        app.tries_the_key();
        assert_eq!(app.shown["page"], says);
        assert!(!app.homes.is_signed_in() && app.homes.homes.is_empty());
        let now = app.now();
        let acts = app.homes.main_gone(app.homes.generation, now);
        app.done(acts);
    }
    app.carol().heard.clear();
    app.carol().lets = Lets::Wait;
    app.signs_in("start", &mut log, "alice");
    assert_ne!(app.holder.key(), before);
    assert_eq!(app.homes.keys().key(), Some(app.holder.key()));
    assert_eq!(app.homes.shown(), Some(&origin("carol")));
    app.is_there_again();
}

#[test]
fn a_key_store_that_is_late_signs_nobody_out() {
    // It is there a moment after the app.
    let (mut app, _) = moved();
    app.starts_again();
    let open = app.carol().open.len();
    app.holder.shuts(false);
    app.pass(1_000);
    assert!(app.homes.is_signed_in());
    assert_eq!(app.carol().open.len(), open + 1, "and the home at once");

    // It is so late that the person was asked to sign in: they are in again
    // as they unlock the device, or press the page's button.
    for presses in [false, true] {
        let (mut app, _) = moved();
        app.starts_again();
        app.tries_the_key();
        assert_eq!(app.shown["page"]["why"], "key_unopened");
        assert!(app.is_kept_signed_in(), "nor is it written down");
        app.holder.shuts(false);
        app.did();
        if presses {
            app.submits(&json!({"page": "sign_in", "act": {"start": {}}}));
        } else {
            app.unlocks();
        }
        assert!(app.homes.is_signed_in() && app.homes.at(&origin("carol")).is_some());
        assert!(!app.did().contains(&"open".to_owned()), "no browser");
        assert!(!app.homes.surface.is_open());
    }
    // One that fails while the app runs signs nobody out either.
    let (mut app, _) = moved();
    app.holder.shuts(false);
    app.starts_again();
    app.holder.shuts(true);
    app.unlocks();
    app.tries_the_key();
    assert!(app.homes.is_signed_in());
}

#[test]
fn a_key_is_tried_once_the_device_is_unlocked() {
    let (mut app, _) = moved();
    app.watch.set(DeviceState::Locked);
    app.starts_again();
    app.tries_the_key();
    assert!(app.homes.is_signed_in(), "nothing can tell yet");
    app.unlocks();
    app.tries_the_key();
    assert_eq!(app.shown["page"]["why"], "key_unopened");
    // Whoever begins to sign in is out from then on, also where they do not
    // go through with it.
    app.submits(&json!({"page": "sign_in", "act": {"start": {}}}));
    assert!(!app.is_kept_signed_in());
}

#[test]
fn a_home_is_renamed_and_removed_from_the_list() {
    let mut app = App::asks_to_add(Lets::Wait);
    app.adds(CAROL);
    app.submits(&json!({"page": "homes", "act": {"rename": {"home": CAROL, "name": "Work"}}}));
    assert_eq!(app.row(CAROL)["name"], "Work", "and the list stays");
    assert_eq!(app.keeps(), [("Work".to_owned(), false)]);
    app.submits(&json!({"page": "homes", "act": {"remove": {"home": CAROL}}}));
    assert_eq!(app.row(CAROL), Json::Null);
    assert_eq!(app.keeps(), []);
    assert!(app.homes.surface.is_open());
}

/// The person has Carol's home by their first account, and signed out of
/// that. Bob is signed in after them, with a home of his own, and out again.
fn after_two() -> App {
    after_two_of(&mut FakeLog::new(2))
}

/// The same, the second of them being the account of `bobs`.
fn after_two_of(bobs: &mut FakeLog) -> App {
    let mut app = App::asks_to_add(Lets::In);
    app.homes.kept.account = app.homes.sign_in.account().cloned();
    app.adds(CAROL);
    let now = app.now();
    let acts = app.homes.sign_out(now);
    app.done(acts);
    app.signs_in("another", bobs, "bob");
    app.adds("https://bob.example");
    assert_eq!(app.homes.shown(), None, "the window before is going");
    let (gone, now) = (app.homes.generation, app.now());
    let acts = app.homes.main_gone(gone, now);
    app.done(acts);
    let acts = app.homes.sign_out(now);
    app.done(acts);
    app
}

/// What is written for the next start.
fn written(app: &App) -> String {
    app.kept.as_ref().unwrap().write()
}

#[test]
fn an_account_is_forgotten_with_all_that_is_kept_of_it_and_no_other_is() {
    let both = ["https://bob.example", CAROL];
    let mut app = after_two();
    assert!(both.iter().all(|it| written(&app).contains(it)));
    assert_eq!(app.shown["page"]["others"], true);
    assert_eq!(app.shown["page"]["account"]["name"], "bob");
    app.submits(&json!({"page": "sign_in", "act": {"forget": {}}}));
    // Neither his home, which was shown last, nor his key is here any more.
    let kept = written(&app);
    assert!(!kept.contains("bob") && kept.contains(CAROL), "{kept}");
    assert_eq!(app.holder.holds(), Holds::Nothing);
    let start =
        json!({"page": "sign_in", "step": "start", "accounts": "account.example", "others": true});
    assert_eq!(app.shown["page"], start);
    app.submits(&json!({"page": "sign_in", "act": {"forget_others": {}}}));
    assert_eq!(*app.kept.as_ref().unwrap(), Kept::default());
    let start = json!({"page": "sign_in", "step": "start", "accounts": "account.example"});
    assert_eq!(app.shown["page"], start);
    // Nor is it there again with the next sign-in: when they began theirs.
    app.submits(&json!({"page": "sign_in", "act": {"start": {}}}));
    assert_eq!(app.kept.as_ref().unwrap().begun.len(), 1);

    let mut app = after_two();
    app.submits(&json!({"page": "sign_in", "act": {"forget_others": {}}}));
    let kept = written(&app);
    assert!(!kept.contains("carol") && kept.contains(both[0]), "{kept}");
    assert_eq!(app.shown["page"]["account"]["name"], "bob");
    assert_eq!(app.shown["page"].get("others"), None);
    assert_eq!(app.holder.holds(), Holds::Own);
    // A key that was made for them is named in their account's log.
    assert!(!kept.contains("begun"), "{kept}");
    app.submits(&json!({"page": "sign_in", "act": {"start": {}}}));
    assert_eq!(app.kept.as_ref().unwrap().begun.len(), 1);
}

#[test]
fn a_home_that_is_removed_is_named_nowhere_any_more() {
    let mut app = App::asks_to_add(Lets::In);
    app.adds(CAROL);
    let now = app.now();
    let acts = app.homes.main_gone(app.homes.generation, now);
    app.done(acts);
    assert_eq!(app.homes.shown(), Some(&origin("carol")));
    let acts = app.homes.remove(&origin("carol"), now);
    app.done(acts);
    assert!(!written(&app).contains("carol"), "{}", written(&app));
    // The one that is shown in its place is the last one from here on.
    let shown = app.kept.as_ref().unwrap().shown.clone();
    assert_eq!(shown, Some(origin("alice")));
}

#[test]
fn an_account_whose_key_stays_is_not_forgotten() {
    let mut app = after_two();
    let (kept, page) = (written(&app), app.shown["page"].clone());
    let forget = json!({"page": "sign_in", "act": {"forget": {}}});
    app.holder.lock(true);
    app.submits(&forget);
    assert_eq!(app.says_why(), "say \"key_not_deleted\"");
    assert_eq!((written(&app), &app.shown["page"]), (kept, &page));
    assert_eq!(app.holder.holds(), Holds::Own);
    // The press had its person asked, who opened it: the same press again.
    assert_eq!(app.holder.asked(), 1);
    app.submits(&forget);
    assert_eq!(app.holder.holds(), Holds::Nothing);
    assert!(!written(&app).contains("bob"));
    assert_eq!(app.holder.asked(), 1);
}

/// What kept the key is there no more, or it stays locked, since nobody knows
/// its password any more. Once the account lists the key no more, the press
/// that failed does what it is for.
#[test]
fn an_account_whose_key_cannot_be_deleted_is_forgotten_once_it_lists_that_no_more() {
    let is_gone: fn(&FakeHolder) = FakeHolder::goes_away;
    let is_locked: fn(&FakeHolder) = |holder| holder.lock(true);
    for (stays, asked) in [(is_gone, 0), (is_locked, 1)] {
        let mut log = FakeLog::new(2);
        let mut app = after_two_of(&mut log);
        let presses = |app: &mut App, log: &FakeLog| {
            app.did();
            stays(&app.holder);
            app.submits(&json!({"page": "sign_in", "act": {"forget": {}}}));
            assert_eq!(app.did(), ["say \"key_not_deleted\"", "read"]);
            // Whoever was asked to open it did not.
            stays(&app.holder);
            let directory = Directory::Answered {
                log: log.values(),
                handle: Called::Held("bob".to_owned()),
            };
            let now = app.now();
            let acts = app.homes.account_read(&log.account(), &directory, now);
            app.done(acts);
        };
        let page = app.shown["page"].clone();
        presses(&mut app, &log);
        assert_eq!((app.holder.asked(), &app.shown["page"]), (asked, &page));
        assert!(written(&app).contains("https://bob.example"));
        log.remove(app.holder.key().kid());
        presses(&mut app, &log);
        let start = json!({"page": "sign_in", "step": "start", "accounts": "account.example", "others": true});
        assert_eq!(app.shown["page"], start);
        let kept = written(&app);
        assert!(!kept.contains("bob") && kept.contains(CAROL), "{kept}");
        assert_eq!(app.holder.holds(), Holds::Nothing);
    }
}

/// Whoever leaves from a page that stands there would never read what waits
/// behind it.
#[test]
fn what_could_not_be_written_is_told_before_the_page_that_stands_there() {
    let notice = json!({"page": "notice", "notice": "not_kept"});
    let fails = |app: &mut App| {
        let now = app.now();
        let acts = app.homes.was_kept(false, now);
        app.done(acts);
    };
    let mut app = after_two();
    app.submits(&json!({"page": "sign_in", "act": {"forget": {}}}));
    let mut list = App::asks_to_add(Lets::In);
    for app in [&mut app, &mut list] {
        let page = app.shown["page"].clone();
        fails(app);
        assert_eq!(app.shown["page"], notice);
        app.closes();
        assert_eq!(app.shown["page"], page, "it is there again");
    }
    // What is asked of a person is not taken from before them.
    let mut app = App::live();
    app.card("alice", &line(1));
    fails(&mut app);
    assert_ne!(app.shown["page"], notice);
}

#[test]
fn what_could_not_be_written_is_told_once_and_tried_again() {
    let mut app = App::live();
    let keeps = |acts: &[Act]| acts.iter().any(|act| matches!(act, Act::Keep(_)));
    let now = app.now();
    let acts = app.homes.was_kept(false, now);
    app.done(acts);
    let says = json!({"page": "notice", "notice": "not_kept"});
    assert_eq!(app.shown["page"], says);
    app.closes();
    for _ in 0..2 {
        assert!(app.homes.due(app.now()).is_some());
        app.clock.pass(29_000);
        assert!(!keeps(&app.homes.tick(app.now())));
        app.clock.pass(1_000);
        assert!(keeps(&app.homes.tick(app.now())));
        assert!(!keeps(&app.homes.tick(app.now())), "each time once");
        assert!(app.homes.was_kept(false, app.now()).is_empty());
    }
    // It could be, and the next that cannot is told again.
    assert!(app.homes.was_kept(true, app.now()).is_empty());
    app.clock.pass(60_000);
    assert!(!keeps(&app.homes.tick(app.now())));
    assert!(!app.homes.was_kept(false, app.now()).is_empty());
}

#[test]
fn no_home_is_told_of_another() {
    let mut app = App::asks_to_add(Lets::In);
    app.adds(CAROL);
    for (at, home) in &app.doors {
        assert!(!home.texts.is_empty(), "{at}");
        for other in app.doors.keys().filter(|it| *it != at) {
            let host = other.trim_start_matches("https://");
            assert!(
                home.texts.iter().all(|it| !it.contains(host)),
                "{at}: {other}"
            );
        }
    }
}

// ----- By a private link.

/// The link of the home that is called "linked" (`FakeHome::by_link`).
pub(super) const LINK: &str =
    "cyfr://link/1/4000/tcAbc/4cYxIsPrNWbu9FMUcDIval1FNltOfla7XQgPuc01Uys";
/// Where it leads, by the word of `cyfr-dial`.
pub(super) const LINKED: &str = "http://h-g4hdczs3qsndbmrid2bgpe6mfp.localhost:4000";

impl App {
    /// The list is open, and a home stands behind a link.
    pub(super) fn asks_to_add_by_a_link(lets: Lets) -> Self {
        let mut app = Self::live();
        let (mut linked, link) = FakeHome::by_link("linked", 4_000, app.holder.key());
        assert_eq!(link.as_str(), LINK);
        linked.lets = lets;
        app.doors.insert(LINKED.to_owned(), linked);
        app.lists();
        app.did();
        app
    }

    /// `cyfr-dial` says by which key the last link is gone by.
    pub(super) fn is_led(&mut self, came: Result<(), Unled>) -> ByLink {
        let (number, link, key) = self.leads.take().expect("a link is asked for");
        let (own, now) = (peer(), self.now());
        let acts = self.homes.led(number, came.map(|()| own), now);
        self.done(acts);
        ByLink { link, key, own }
    }

    /// The application that was shown is gone. Answers whose is next.
    pub(super) fn goes_on(&mut self) -> String {
        let (going, now) = (self.homes.generation, self.now());
        let acts = self.homes.main_gone(going, now);
        self.done(acts);
        self.homes.shown().unwrap().as_str().to_owned()
    }

    pub(super) fn kept_by(&self, home: &str) -> Option<ByLink> {
        let (kept, home) = (self.kept.as_ref()?, Home::parse(home).unwrap());
        let account = account();
        let mut homes = kept.homes_of(&account);
        homes.find(|it| it.home == home)?.places.link.clone()
    }
}

#[test]
fn a_home_is_added_by_its_link() {
    let mut app = App::asks_to_add_by_a_link(Lets::In);
    app.adds(&format!("{LINK}/invite#{}", "A".repeat(43)));
    assert!(app.through.is_empty(), "nobody is gone to before it is led");
    assert_eq!(
        app.shown["page"]["adding"],
        json!({"by_link": true, "invited": true})
    );
    assert_eq!(app.keeps(), [], "nor is anything kept of it");
    let by = app.is_led(Ok(()));
    assert_eq!(by.link.as_str(), LINK, "what lets a person in is no part");
    // The network is told the way there, and the home what was left off.
    let (to, through) = app.through.first().unwrap();
    assert_eq!(
        (to.as_str(), through),
        ("h-g4hdczs3qsndbmrid2bgpe6mfp", &by)
    );
    let heard = &app.doors[LINKED].heard;
    assert!(heard.iter().any(|it| it == "an invitation"), "{heard:?}");
    assert_eq!(app.keeps(), [("CYFR".to_owned(), true)]);
    assert_eq!(app.kept_by(LINKED), Some(by.clone()));
    assert_eq!(app.goes_on(), LINKED);

    // What is kept reads back. A device that was locked goes by the same, and
    // so does the next start: nobody is asked again where it leads.
    let kept = app.homes.kept.clone();
    assert_eq!(Kept::read(kept.write().as_bytes()), Ok(kept));
    app.through.clear();
    for state in [DeviceState::Locked, DeviceState::Unlocked] {
        app.watch.set(state);
        let now = app.now();
        let acts = app.homes.device(state, now);
        app.done(acts);
    }
    assert_eq!(app.left.last().unwrap(), "h-g4hdczs3qsndbmrid2bgpe6mfp");
    assert!(!app.through.is_empty());
    assert!(app.through.iter().all(|(_, it)| *it == by) && app.leads.is_none());
}

/// Its address says nothing to anybody. So it is a CYFR and no more until its
/// person names it, and beside another of that name it is told by how it is
/// reached.
#[test]
fn a_home_by_a_link_is_called_by_no_address() {
    let mut app = App::asks_to_add_by_a_link(Lets::In);
    app.adds(LINK);
    app.is_led(Ok(()));
    assert_eq!(app.goes_on(), LINKED);
    app.listens();
    assert_eq!(app.homes.title(), "CYFR");
    let (now, alice) = (app.now(), Home::parse("https://alice.example").unwrap());
    let acts = app.homes.rename(&alice, "CYFR", now);
    app.done(acts);
    app.app(&host(1, "homes"));
    let offers = app.offers();
    for told in ["CYFR (alice.example)", "* CYFR (6mfp, by private link)"] {
        assert!(offers.iter().any(|it| it == told), "{offers:?}");
    }
    assert_eq!(app.homes.title(), "CYFR (6mfp, by private link) · CYFR");
}

#[test]
fn a_link_that_leads_nowhere_says_why() {
    let mut app = App::asks_to_add_by_a_link(Lets::In);
    for (pasted, why) in [
        ("cyfr://link/2/anything".to_owned(), "newer_link"),
        (LINK.replace("tc", ""), "broken_link"),
        (format!("{LINK}/setup#0f"), "broken_link"),
        (LINK.rsplit_once('/').unwrap().0.to_owned(), "broken_link"),
    ] {
        app.adds(&pasted);
        assert!(app.leads.is_none(), "{pasted}");
        assert_eq!(app.says_why(), format!("say \"{why}\""));
    }
    for (came, why) in [
        (Unled::Newer, "newer_link"),
        (Unled::Broken, "broken_link"),
        (Unled::Relay, "link_relay"),
        (Unled::NotStarted, "link_not_opened"),
    ] {
        app.adds(LINK);
        app.is_led(Err(came));
        assert_eq!(app.says_why(), format!("say \"{why}\""));
        assert!(app.through.is_empty() && app.keeps().is_empty());
    }
}

/// A link is mended, and sent again while the app goes on trying the one before.
/// Where that led is let go of, and no list has it as a home that came of it: by one
/// that came, the page takes what was typed for done with.
#[test]
fn where_a_mistyped_link_led_is_in_no_list() {
    for has_others in [true, false] {
        let mut app = App::asks_to_add_by_a_link(Lets::In);
        let carol = FakeHome::new(origin("carol"), app.holder.key());
        app.doors.insert(CAROL.to_owned(), carol);
        for home in [LINKED, CAROL] {
            app.doors.get_mut(home).unwrap().is_away = true;
        }
        if !has_others {
            let now = app.now();
            for name in ["alice", "bob"] {
                let acts = app.homes.remove(&origin(name), now);
                app.done(acts);
            }
        }
        for address in ["tcAbd", "tcAbe", "tcAbc"] {
            app.adds(&LINK.replace("tcAbc", address));
            app.is_led(Ok(()));
            app.pass(1_000);
            assert_eq!(app.came_of(), "unreached");
        }
        app.adds(CAROL);
        assert_eq!(app.came_of(), "unreached");
        app.stops();
        let listed: Vec<_> = app.listed.iter().map(String::as_str).collect();
        assert_eq!(listed, ["https://alice.example", "https://bob.example"]);
    }
}

/// What is heard of a link counts for the page that asked, and for no other.
#[test]
fn a_link_that_nobody_waits_for_any_more_leads_nowhere() {
    let mut app = App::asks_to_add_by_a_link(Lets::In);
    app.adds(LINK);
    let (first, ..) = app.leads.take().unwrap();
    app.dismisses();
    let now = app.now();
    assert!(app.homes.led(first, Ok(peer()), now).is_empty());
    app.lists();
    app.adds(LINK);
    assert!(app.homes.led(first, Ok(peer()), now).is_empty());
    assert!(app.through.is_empty());
    app.is_led(Ok(()));
    assert_eq!(app.keeps(), [("CYFR".to_owned(), true)]);
}

#[test]
fn a_home_that_is_here_keeps_its_key_by_another_link() {
    let mut app = App::asks_to_add_by_a_link(Lets::In);
    app.adds(LINK);
    let by = app.is_led(Ok(()));
    app.goes_on();
    app.through.clear();
    app.lists();
    let other = LINK.replace("tcAbc", "tcAbd");
    app.adds(&other);
    let asked = app.is_led(Ok(()));
    assert_eq!(asked.key, by.key, "by another it would be a new one there");
    // What works stays, until the device came in by the other.
    assert!(app.through.is_empty());
    assert_eq!(app.kept_by(LINKED), Some(by.clone()));
    let linked = Home::parse(LINKED).unwrap();
    let at = app.homes.at(&linked).unwrap();
    let (socket, now) = (app.homes.homes[at].socket(Line::Device), app.now());
    let acts = app.homes.closed(&linked, socket, None, now);
    app.done(acts);
    app.comes_to_nothing(&linked, Unmet::Unrelayed);
    app.pass(8_000);
    let kept = app.kept_by(LINKED).unwrap();
    assert_eq!((kept.link.as_str(), &kept.key), (&*other, &by.key));
    assert_eq!(app.keeps(), [("CYFR".to_owned(), true)]);
    assert_eq!(app.homes.shown().unwrap().as_str(), LINKED);
}

/// A row that is asked again is asked by what the page has of it, which is an
/// address that no browser has a way to.
#[test]
fn a_row_by_a_link_is_asked_again() {
    let mut app = App::asks_to_add_by_a_link(Lets::Wait);
    app.adds(LINK);
    let by = app.is_led(Ok(()));
    assert_eq!(app.keeps(), [("CYFR".to_owned(), false)]);
    let code = shown_code(&app.holder.key().kid());
    let going = json!({"home": LINKED, "name": "CYFR", "by_link": true,
        "note": {"waits": {"says": "Confirm with your passkey, on this device, to let it in.", "code": code}}});
    assert_eq!(app.shown["page"]["adding"], going);
    assert_eq!(app.row(LINKED)["by_link"], true);
    assert!(app.row("https://alice.example").get("by_link").is_none());
    app.through.clear();
    app.doors.get_mut(LINKED).unwrap().lets = Lets::In;
    app.adds(LINKED);
    assert!(app.leads.is_none());
    assert_eq!(app.through.first().unwrap().1, by);
    assert_eq!(app.keeps(), [("CYFR".to_owned(), true)]);
}

/// The link leads there still, so its own words are heard by it as at an
/// address: it is not out of reach.
#[test]
fn a_home_by_a_link_that_lets_the_device_go_is_told_of_in_its_words() {
    let mut app = App::asks_to_add_by_a_link(Lets::In);
    app.adds(LINK);
    app.is_led(Ok(()));
    assert_eq!(app.goes_on(), LINKED);
    app.is_put_out(&Home::parse(LINKED).unwrap());
    app.is_answered(&Directory::Unreachable);
    let row = app.row(LINKED);
    let code = shown_code(&app.holder.key().kid());
    let says = json!({"refused": {"says": "This CYFR lets nobody in.", "code": code}});
    assert_eq!((&row["state"], &row["note"]), (&json!("signed_out"), &says));
}

/// One that is not kept is still said to be reached by its link.
#[test]
fn a_home_by_a_link_that_lets_nobody_in_is_said_to_be_one() {
    let mut app = App::asks_to_add_by_a_link(Lets::Nobody);
    app.adds(LINK);
    app.is_led(Ok(()));
    let (home, now) = (Home::parse(LINKED).unwrap(), app.now());
    let socket = app.homes.homes[app.homes.at(&home).unwrap()].socket(Line::Device);
    let why = Closed {
        code: Close::Unproven.code(),
        reason: String::new(),
    };
    let acts = app.homes.closed(&home, socket, Some(&why), now);
    app.done(acts);
    app.is_answered(&Directory::Unreachable);
    assert_eq!(
        (app.came_of(), app.homes.at(&home)),
        ("refused".to_owned(), None)
    );
    assert_eq!(app.shown["page"]["adding"]["by_link"], true);
    assert_eq!(app.keeps(), []);
}

#[test]
fn a_relay_that_is_not_reached_is_told_from_a_home_that_is_silent() {
    for (why, says) in [(Some(Unmet::Unrelayed), "unrelayed"), (None, "unreached")] {
        let mut app = App::asks_to_add_by_a_link(Lets::In);
        app.adds(LINK);
        let (number, ..) = app.leads.take().unwrap();
        let (linked, now) = (Home::parse(LINKED).unwrap(), app.now());
        let acts = app.homes.led(number, Ok(peer()), now);
        let looks = |act: &Act| matches!(act, Act::Net { net: Net::Look, .. });
        assert!(acts.iter().any(looks));
        let acts = match why {
            Some(why) => app.homes.unmet(&linked, None, why, now),
            None => app.homes.looked(&linked, None, now),
        };
        app.done(acts);
        assert_eq!(app.came_of(), says);
        assert_eq!(app.shown["page"]["adding"].get("invited"), None);
    }
}

/// Nobody new is answered by the link once an invitation is used up: that one
/// went with it is what the page can say of that.
#[test]
fn a_silent_home_is_said_to_have_been_gone_to_with_an_invitation() {
    let (code, token) = ("A".repeat(43), "0f".repeat(32));
    for (with, is) in [
        (format!("invite#{code}"), Some(true)),
        (format!("setup#{token}"), None),
    ] {
        let mut app = App::asks_to_add_by_a_link(Lets::In);
        app.adds(&format!("{LINK}/{with}"));
        assert_eq!(
            app.shown["page"]["adding"].get("invited").is_some(),
            is.is_some()
        );
        let (number, ..) = app.leads.take().unwrap();
        let (linked, now) = (Home::parse(LINKED).unwrap(), app.now());
        // It is led there, and nobody answers.
        app.homes.led(number, Ok(peer()), now);
        let acts = app.homes.looked(&linked, None, now);
        app.done(acts);
        assert_eq!(app.came_of(), "unreached");
        let invited = app.shown["page"]["adding"]
            .get("invited")
            .and_then(Json::as_bool);
        assert_eq!(invited, is, "{with}");
    }
}

/// The same of a home that has let the device in, and whose relay goes away.
#[test]
fn a_relay_that_goes_away_is_told_from_a_home_that_falls_silent() {
    for (why, says) in [(Some(Unmet::Unrelayed), "unrelayed"), (None, "unreached")] {
        let mut app = App::asks_to_add_by_a_link(Lets::In);
        app.adds(LINK);
        app.is_led(Ok(()));
        assert_eq!(app.keeps(), [("CYFR".to_owned(), true)]);
        let home = app.doors.get_mut(LINKED).unwrap();
        (home.is_away, home.unmet) = (true, why);
        let (at, now) = (Home::parse(LINKED).unwrap(), app.now());
        let socket = app.homes.homes[app.homes.at(&at).unwrap()].socket(Line::Device);
        let acts = app.homes.closed(&at, socket, None, now);
        app.done(acts);
        for _ in 0..40 {
            app.pass(1_000);
        }
        app.is_answered(&Directory::Unreachable);
        let row = app.row_of(LINKED);
        assert!(row["note"].get(says).is_some(), "{says}: {row}");
    }
}

/// Each thing that keeps a home and this app apart is said on its row, and
/// where its person is at that home the list comes by itself, once.
#[test]
fn a_home_that_does_not_show_which_one_it_is_is_told_of_once() {
    for (why, says) in [(Unmet::Another, "another"), (Unmet::TooOld, "home_older")] {
        let mut app = App::live();
        let alice = origin("alice");
        for time in ["the first time", "each time after"] {
            let socket = app.homes.homes[app.homes.at(&alice).unwrap()].socket(Line::Device);
            let now = app.now();
            let acts = app.homes.closed(&alice, socket, None, now);
            app.done(acts);
            app.comes_to_nothing(&alice, why);
            assert_eq!(app.homes.surface.is_open(), time == "the first time");
            if app.homes.surface.is_open() {
                let row = app.row(alice.as_str());
                assert!(row["note"].get(says).is_some(), "{row}");
                app.closes();
            }
        }
    }
}

/// What a home is kept by is its key, from the first that it lets the device in.
#[test]
fn a_home_is_kept_with_its_key() {
    let mut app = App::asks_to_add(Lets::In);
    app.homes.kept.account = app.homes.sign_in.account().cloned();
    app.adds(CAROL);
    let key = app.doors[CAROL].home_key();
    let kept = app.kept.as_ref().unwrap();
    let carol = kept
        .homes_of(&account())
        .find(|it| it.home == origin("carol"));
    let mut without = carol.unwrap().clone();
    assert_eq!(without.home_key, Some(key));
    // The next start holds it to that, before anything is said there.
    app.knows.clear();
    app.starts_again();
    assert!(app.knows.contains(&("carol".to_owned(), key)));
    // What one that has no key called the device counts for nothing.
    without.home_key = None;
    assert_eq!(without.known_by(Some(app.holder.key().kid())), None);
}

/// A host may be longer than what its person may call a home. What the host app
/// keeps of it is read back all the same, with everything else in the record.
#[test]
fn a_home_with_a_long_address_is_kept_as_one_that_is_read_back() {
    let mut app = App::asks_to_add(Lets::Wait);
    app.homes.kept.account = app.homes.sign_in.account().cloned();
    app.adds(CAROL);
    app.stops();
    let [first, second] = ["a", "b"].map(|it| it.repeat(39));
    let address = format!("https://carol.{first}.{second}.example");
    let home = Home::parse(&address).unwrap();
    let door = FakeHome::new(home.clone(), app.holder.key());
    app.doors.insert(address.clone(), door);
    app.adds(&address);
    assert!(app.homes.kept.has(&account(), &home));
    assert!(Kept::read(written(&app).as_bytes()).is_ok());
    let (name, _) = app.keeps().pop().unwrap();
    assert_eq!(name.chars().count(), MAX_NAME_CHARS);
    assert!(name.starts_with('…') && name.ends_with(&format!(".{second}.example")));
}

/// Whoever signed in to an account that the app was not of and has opened none of
/// its homes is asked to by the list still, once the program was started again:
/// none of them has heard of this device by then.
#[test]
fn no_home_of_another_account_is_gone_to_by_a_start_before_its_person_opens_one() {
    let mut app = after_two();
    app.carol().heard.clear();
    app.carol().lets = Lets::Wait;
    app.signs_in("another", &mut FakeLog::new(1), "alice");
    for _ in 0..2 {
        assert_eq!(app.shown["page"]["account"]["name"], "alice");
        assert!(app.carol().heard.is_empty());
        app.starts_again();
    }
    app.submits(&json!({"page": "homes", "act": {"show": {"home": CAROL}}}));
    assert!(app.carol().heard.contains(&"hello".to_owned()));
    // From then on a start goes there.
    app.carol().heard.clear();
    app.starts_again();
    assert!(app.carol().heard.contains(&"hello".to_owned()));
}

/// The program may stop after any write of what that sign-in changes. Whatever
/// the next start finds, it goes to none of them either.
#[test]
fn no_write_of_a_sign_in_has_the_next_start_go_to_a_home_by_itself() {
    let writes = |app: &mut App| -> Vec<Kept> {
        let mut log = FakeLog::new(1);
        let entry = app.sends_its_key("another", &mut log);
        log.takes(entry);
        let directory = Directory::Answered {
            log: log.values(),
            handle: Called::Held("alice".to_owned()),
        };
        let now = app.now();
        let acts = app.homes.account_read(&log.account(), &directory, now);
        let kept = acts.into_iter().filter_map(|act| match act {
            Act::Keep(kept) => Some(*kept),
            _ => None,
        });
        kept.collect()
    };
    let is_in = |kept: &Kept| kept.account.as_ref().is_some_and(|it| it.signed_in);
    let all = writes(&mut after_two());
    assert!(all.iter().any(is_in));
    for at in 0..all.len() {
        let mut app = after_two();
        let kept = writes(&mut app).swap_remove(at);
        app.carol().heard.clear();
        app.kept = Some(Kept::read(kept.write().as_bytes()).unwrap());
        app.starts_again();
        assert!(app.carol().heard.is_empty(), "{}", kept.write());
        let asked = if is_in(&kept) { "homes" } else { "sign_in" };
        assert_eq!(app.shown["page"]["page"], asked);
    }
}

/// The program said that it is a newer release before anybody signed in. Whoever
/// closes that is before the list of their account, and the program stays.
#[test]
fn the_list_of_another_account_comes_after_what_was_said_before_it() {
    let mut app = after_two();
    app.starts_again();
    assert_eq!(app.shown["page"]["page"], "sign_in");
    let version = "1.2.3".into();
    let acts = app.homes.says(Notice::Updated { version }, app.now());
    app.done(acts);
    app.signs_in("another", &mut FakeLog::new(1), "alice");
    assert_eq!(app.shown["page"]["notice"], "updated");
    app.did();
    app.closes();
    assert_eq!(app.shown["page"]["page"], "homes");
    assert_eq!(app.shown["page"]["account"]["name"], "alice");
    assert!(!app.did().contains(&"quit".to_owned()));
}

/// A link that is pressed while nobody is signed in is offered once somebody is,
/// whatever else was said and closed before.
#[test]
fn a_link_is_offered_to_whoever_signs_in_after_another_page_was_closed() {
    let mut app = after_two();
    let acts = app.homes.returned(LINK, app.now());
    app.done(acts);
    let acts = app.homes.says_first(Notice::NotKept, app.now());
    app.done(acts);
    app.closes();
    assert_eq!(app.shown["page"]["page"], "sign_in");
    app.signs_in("another", &mut FakeLog::new(1), "alice");
    assert_eq!(app.shown["page"]["page"], "homes");
    assert_eq!(app.shown["page"]["offered"], LINK);
}

/// The window is on its way to a home as that is removed: it goes to another.
#[test]
fn a_home_that_is_removed_as_the_window_goes_there_is_not_shown() {
    let mut app = App::live();
    let acts = app.homes.show(&origin("bob"), app.now());
    app.done(acts);
    assert_eq!(app.homes.shown(), None, "the window before is going");
    let acts = app.homes.remove(&origin("bob"), app.now());
    app.done(acts);
    assert_eq!(app.goes_on(), "https://alice.example");
}

/// One that waits is removed while the page goes to it: that page is of no home
/// any more, and the same address is gone to as a new one.
#[test]
fn a_home_that_is_removed_as_it_waits_is_added_again() {
    let mut app = App::asks_to_add(Lets::Wait);
    app.adds(CAROL);
    app.submits(&json!({"page": "homes", "act": {"remove": {"home": CAROL}}}));
    assert!(app.row(CAROL).is_null());
    assert!(app.shown["page"]["adding"].is_null());
    app.carol().heard.clear();
    app.adds(CAROL);
    assert!(app.carol().heard.contains(&"hello".to_owned()));
}
