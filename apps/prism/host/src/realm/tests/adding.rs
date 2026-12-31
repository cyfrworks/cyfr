// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person meets who adds a home, is let in or is not, and comes back.

use prima::device::login::Unnamed;
use prima::identity::Identifier;
use prima::identity::grammar::Address;

use super::*;
use crate::channel::Door;
use crate::kept::{Client, KeptHome};
use crate::keys::Holder as _;
use crate::signin::Attempt;
use crate::testkit::Lets;

const CAROL: &str = "https://carol.example";

fn account() -> Identifier {
    FakeLog::new(1).account()
}

impl App {
    /// The list of the homes is open, and there is one more home there.
    fn asks_to_add(lets: Lets) -> Self {
        let mut app = Self::live();
        let mut carol = FakeHome::new(origin("carol"), app.holder.key());
        carol.lets = lets;
        app.doors.insert(CAROL.to_owned(), carol);
        app.app(&host(1, "homes"));
        app.did();
        app
    }

    fn adds(&mut self, pasted: &str) {
        self.submits(&json!({"page": "homes", "act": {"add": {"address": pasted}}}));
    }

    fn carol(&mut self) -> &mut FakeHome {
        self.doors.get_mut(CAROL).unwrap()
    }

    /// The row of the home at `origin`, as the list shows it.
    fn row(&self, origin: &str) -> Json {
        let rows = self.shown["page"]["homes"].as_array().unwrap();
        let row = rows.iter().find(|it| it["origin"] == origin);
        row.cloned().unwrap_or_default()
    }

    /// The homes the next start finds, each with what it calls the device.
    fn keeps(&self) -> Vec<(String, bool)> {
        let Some(kept) = &self.kept else {
            return Vec::new();
        };
        let named = |it: &KeptHome| (it.name.clone(), it.client.is_some());
        kept.homes_of(&account()).map(named).collect()
    }

    /// What the page says of the last thing that was sent from it.
    fn says_why(&mut self) -> String {
        self.did()
            .into_iter()
            .find(|it| it.starts_with("say"))
            .unwrap_or_default()
    }

    /// A home ends its channel with the device, and says why.
    fn hangs_up(&mut self, name: &str, why: Close) {
        let at = self.homes.at(&origin(name)).unwrap();
        let socket = self.homes.homes[at].socket(Line::Device);
        let why = Closed {
            code: why.code(),
            reason: String::new(),
        };
        let now = self.now();
        let acts = self.homes.closed(&origin(name), socket, Some(&why), now);
        self.done(acts);
    }

    /// The person begins on the page by `act`, and signs in to the account of
    /// `log` in their browser, which puts the key there that is offered.
    fn signs_in(&mut self, act: &str, log: &mut FakeLog, handle: &str) {
        self.submits(&json!({"page": "sign_in", "act": {act: {}}}));
        let id = self.homes.sign_in.attempt().unwrap();
        let attempt = Attempt { id, expires_at: 0 };
        let key = self.holder.create_pending(&attempt).unwrap();
        log.add(key);
        // Whatever home reads that log knows both by it.
        for home in self.doors.values_mut() {
            home.meets(key);
        }
        let (account, now) = (log.account(), self.now());
        let link = format!(
            "run.cyfr.app:/account/done?attempt={}&account={account}&kid={}",
            id.encoded(),
            key.kid()
        );
        let mut acts = self.homes.returned(&link, now);
        let directory = Directory::Answered {
            log: log.values(),
            handle: handle.to_owned(),
        };
        acts.extend(self.homes.account_read(&directory, now));
        self.done(acts);
        self.submits(&json!({"page": "sign_in", "act": {"confirm": {}}}));
        assert!(self.homes.is_signed_in());
    }

    /// Carol's home is found again by a new key of the device's: it says
    /// hello, waits for its person as any other device of theirs, and is there
    /// once they let it in.
    fn is_there_again(&mut self) {
        let heard = std::mem::take(&mut self.carol().heard);
        assert_eq!(heard, ["hello", "sign_in_answer"]);
        assert!(self.row_of(CAROL)["note"].get("waits").is_some());
        let (admits, now) = (self.carol().admits(), self.now());
        let at = self.homes.at(&origin("carol")).unwrap();
        let socket = self.homes.homes[at].socket(Line::Device);
        let acts = self.homes.text(&origin("carol"), socket, &admits, now);
        self.done(acts);
        assert_eq!(self.row_of(CAROL).get("note"), None);
        assert_eq!(self.carol().open.len(), 1, "a session is unlocked there");
        assert_eq!(self.keeps(), [("carol.example".to_owned(), true)]);
        // From the next start on it is known by that key.
        self.carol().heard.clear();
        self.starts_again();
        assert_eq!(self.carol().heard[0], "renew");
        assert_eq!(self.carol().open.len(), 2);
    }

    /// The row of the home at `origin`, whether or not the list is open.
    pub(super) fn row_of(&self, origin: &str) -> Json {
        let list = serde_json::to_value(self.homes.switcher()).unwrap();
        let mut rows = list["homes"].as_array().unwrap().iter();
        rows.find(|it| it["origin"] == origin).unwrap().clone()
    }

    /// The process ends, and another starts with what was kept.
    fn starts_again(&mut self) {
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
    assert_eq!(form_state(&mut app), Some("done".into()));
    let now = app.now();
    let acts = app.homes.main_gone(before, now);
    app.done(acts);
    assert_eq!(app.did(), [format!("create {} carol.example", before + 1)]);
    // What it calls this device is there at the next start, and nothing that
    // proves anything is.
    let client = app.carol().client();
    let kept = app.kept.clone().unwrap();
    let alice = account();
    let mut homes = kept.homes_of(&alice);
    let carol = homes.find(|it| it.home == origin("carol")).unwrap();
    let key = Some(app.holder.key().kid());
    assert_eq!(carol.client_by(key), Some(&client));
    assert_eq!(kept.shown, Some(origin("carol")));
    assert_eq!(app.keeps(), [("carol.example".to_owned(), true)]);
    // One that is here already is only shown.
    app.listens();
    let now = app.now();
    let acts = app.homes.open_switcher(now);
    app.done(acts);
    let heard = app.doors[origin("bob").as_str()].heard.len();
    let client = Client {
        id: client,
        key: app.holder.key().kid(),
    };
    app.homes
        .kept
        .put(account(), &origin("bob"), "bob", Some(client));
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

#[test]
fn a_home_whose_person_has_to_let_the_device_in_is_kept_and_says_where() {
    let mut app = App::asks_to_add(Lets::Wait);
    app.adds(CAROL);
    assert!(app.homes.surface.is_open());
    let waits = json!({"waits": {"says": "Let it in under Security."}});
    assert_eq!(app.row(CAROL)["note"], waits);
    assert_eq!(app.keeps(), [("carol.example".to_owned(), false)]);
    assert_eq!(
        app.homes.shown(),
        Some(&origin("alice")),
        "nothing else moves"
    );
    // The person lets it in, on another device of theirs.
    let (admits, now) = (app.carol().admits(), app.now());
    let at = app.homes.at(&origin("carol")).unwrap();
    let socket = app.homes.homes[at].socket(Line::Device);
    let acts = app.homes.text(&origin("carol"), socket, &admits, now);
    app.done(acts);
    assert_eq!(app.row(CAROL).get("note"), None);
    assert_eq!(app.keeps(), [("carol.example".to_owned(), true)]);
    assert_eq!(app.homes.shown(), Some(&origin("alice")), "nor now");
}

#[test]
fn what_is_not_added_is_said_on_the_page_and_leaves_nothing() {
    let elsewhere = Address::parse("https://accounts.example").unwrap();
    for (names, lets, reason) in [
        (Some(Err(Unnamed::Missing)), Lets::In, "no_home"),
        (Some(Ok(elsewhere)), Lets::In, "other_directory"),
        (Some(Ok(directory())), Lets::Nobody, "not_let_in"),
    ] {
        let mut app = App::asks_to_add(lets);
        app.carol().names = names;
        app.adds(CAROL);
        if lets == Lets::Nobody {
            app.hangs_up("carol", Close::Unproven);
        }
        assert_eq!(app.says_why(), format!("say \"{reason}\""));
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
        (Some(Ok(directory())), Lets::Later, "not_now"),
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
        assert_eq!(app.says_why(), format!("say \"{reason}\""));
        // The page stands as it is, whatever is typed in it, and says it once.
        let page = app.shown.clone();
        let heard = app.carol().texts.len();
        for ms in [1_000, 2_000, 4_000] {
            app.pass(ms);
            tries(&mut app);
            assert_eq!(app.says_why(), "", "{reason}");
        }
        assert_eq!(app.shown, page, "{reason}");
        // The others are lost, so the list is another, and says it too.
        app.pass(8_000);
        tries(&mut app);
        assert_ne!(app.shown, page, "{reason}");
        assert_eq!(app.says_why(), format!("say \"{reason}\""));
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
        acts.extend(app.homes.untrusted(&origin("carol"), Some(socket), now));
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
            assert_eq!(*note, json!({name: {"says": shown}}));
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
    let acts = app.homes.system_gone(instance, now);
    app.done(acts);
    assert_eq!(app.homes.at(&origin("carol")), None);
    app.done(asked);
    assert_eq!(
        app.homes.at(&origin("carol")),
        None,
        "an answer that comes late"
    );
    assert_eq!(app.keeps(), []);
}

#[test]
fn a_home_that_lets_the_device_go_is_told_of_and_may_be_asked_again() {
    let mut app = App::live();
    app.hangs_up("alice", Close::StandingEnded);
    assert_eq!(
        app.shown["page"]["page"], "homes",
        "it was before its person"
    );
    assert_eq!(
        app.row(origin("alice").as_str())["note"],
        json!({"ended": {}})
    );
    assert_eq!(app.row(origin("alice").as_str())["state"], "signed_out");
    assert_eq!(app.keeps(), [("alice".to_owned(), false)]);
    app.adds("alice.example");
    assert_eq!(
        app.keeps(),
        [("alice".to_owned(), true)],
        "under the name it had"
    );
    // One that is not shown says so in the list alone.
    let mut app = App::live();
    app.hangs_up("bob", Close::StandingEnded);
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
        let acts = app.homes.opened(&origin("alice"), socket, now);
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
    kept.put(account(), &origin("bob"), "Bob’s", Some(client.clone()));
    // Somebody else's, who was signed in here before.
    kept.put(bobs, &origin("alice"), "alice", Some(client));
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
    assert_eq!(app.shown["page"], json!({"page": "homes", "homes": []}));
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
    app.homes.come_back(now, &mut acts);
    app.done(acts);
    assert!(app.homes.at(&origin("carol")).is_some());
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

#[test]
fn a_device_that_its_account_lists_no_more_keeps_nothing() {
    let mut app = App::asks_to_add(Lets::In);
    app.homes.kept.account = app.homes.sign_in.account().cloned();
    app.adds(CAROL);
    let log = FakeLog::new(1);
    let read = Directory::Answered {
        log: log.values(),
        handle: "alice".to_owned(),
    };
    let mut acts = Vec::new();
    let now = app.now();
    app.homes.check_account(now, &mut acts);
    acts.extend(app.homes.account_read(&read, now));
    app.done(acts);
    assert_eq!(app.shown["page"]["page"], "sign_in");
    assert_eq!(app.keeps(), []);
    assert_eq!(app.kept.unwrap().account, None);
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
