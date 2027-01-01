// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is new at a home, as its person is told of it: who wrote and never
//! what, and none of it while they have it before them.

use super::*;
use crate::realm::news::GIVES_UP;

const SHARED: &str = "sth_01a09fee-045b-770b-b745-a62792bb8798";
const OTHER: &str = "sth_01a09fee-045b-770b-b745-a62792bb8799";
const MIRA: &str = "usr_01a09fee-045b-770b-b745-a62792bb8790";
const BEN: &str = "usr_01a09fee-045b-770b-b745-a62792bb8791";
/// Her id less one: the page after it begins with her.
const BEFORE_MIRA: &str = "usr_01a09fee-045b-770b-b745-a62792bb878f";

/// A message as `thread.events` has it, with words that nobody is to be shown.
fn message(author: &str, whose: &str) -> Json {
    json!({"message": {"id": "msg_01a09fee-045b-770b-b745-a62792bb8798",
        "author": {author: whose}, "body": "the words", "at": 1}})
}

/// A tile of Mira's, or of her Aqua's, as it has that.
fn tile(author: &str) -> Json {
    json!({"tile": {"id": "til_01a09fee-045b-770b-b745-a62792bb8798",
        "author": {author: MIRA}, "tile_kind": "note", "title": "the words", "at": 1}})
}

fn row(thread: &str, seq: u64) -> Json {
    json!({"thread": thread, "seq": seq, "archived": false})
}

impl App {
    /// The stream of this name that a home was asked for last.
    fn stream(&self, name: &str, stream: &str) -> Json {
        let sent = self.sent[name].iter().rev();
        let mut subs = sent.filter(|it| it["t"] == "sub" && it["stream"] == stream);
        subs.next()
            .cloned()
            .unwrap_or_else(|| panic!("{name} is asked for {stream}"))
    }

    fn has_asked(&self, name: &str, op: &str) -> bool {
        self.sent[name]
            .iter()
            .any(|it| it["t"] == "call" && it["op"] == op)
    }

    /// The home says that its lists may be others, and nothing else.
    fn changes(&mut self, name: &str) {
        let id = self.stream(name, "thread.changes")["id"].clone();
        for data in [
            json!({"item": {"refresh": true, "data": {"change": 1}}}),
            json!({"snapshot": {"at": 1, "revision": 0}}),
        ] {
            self.says(name, &json!({"t": "ev", "id": id, "seq": 1, "data": data}));
        }
    }

    /// It says so, and then what is new there.
    fn is_new(&mut self, name: &str, rows: &[Json]) {
        self.changes(name);
        if !self.has_asked(name, "thread.unread") {
            self.waits(1_000);
        }
        let unread = json!({"ok": {"unread": {"threads": rows, "more": false}}});
        self.answers(name, "thread.unread", &unread);
    }

    /// It says what stands at `seq` in the thread that the host asks for.
    fn says_last(&mut self, name: &str, seq: u64, item: &Json) {
        let id = self.stream(name, "thread.events")["id"].clone();
        self.says(
            name,
            &json!({"t": "ev", "id": id, "seq": seq, "data": item}),
        );
    }

    fn says_name(&mut self, name: &str, person: &Json) -> Json {
        let everyone = json!({"ok": {"everyone": {"people": [person], "more": false}}});
        self.answers(name, "shared_thread.everyone", &everyone)
    }

    /// A while goes by in which both homes are there, and say so.
    fn waits(&mut self, ms: Millis) {
        for left in (0..ms).step_by(5_000) {
            for name in ["alice", "bob"] {
                self.says(name, &json!({"t": "ping"}));
            }
            self.pass((ms - left).min(5_000));
        }
    }

    /// Mira writes at `seq` in the shared thread.
    pub(super) fn mira_writes(&mut self, name: &str, seq: u64) {
        self.is_new(name, &[row(SHARED, seq)]);
        self.says_last(name, seq, &message("person", MIRA));
        self.says_name(name, &json!({"person": MIRA, "name": "mira"}));
    }

    /// Both homes live, with nothing new at either, and their person at
    /// another program.
    pub(super) fn elsewhere() -> Self {
        let mut app = Self::live();
        for name in ["alice", "bob"] {
            app.is_new(name, &[]);
        }
        app
    }

    /// What the one notice that stands says.
    fn notice(&self) -> [&str; 2] {
        let mut all = self.notices.values();
        let [title, says] = all.next().expect("a notice stands");
        assert!(all.next().is_none(), "one");
        [title, says]
    }

    pub(super) fn presses_notice(&mut self, name: &str) {
        let at = self.homes.at(&origin(name)).unwrap();
        let (place, now) = (self.homes.homes[at].nth, self.now());
        let acts = self.homes.told_pressed(place, now);
        self.done(acts);
    }

    /// The home takes back the card that it asked.
    fn takes_back(&mut self, name: &str, nth: u8) {
        let mut over = line(nth);
        over["revision"] = 1.into();
        over["state"] = "withdrawn".into();
        self.card(name, &over);
    }

    fn turns_telling(&mut self) {
        let now = self.now();
        let acts = self.homes.pressed(Entry::Tells, now);
        self.done(acts);
    }
}

#[test]
fn a_person_is_told_who_wrote_and_never_what() {
    let mut app = App::elsewhere();
    app.is_new("bob", &[row(SHARED, 7)]);
    assert_eq!((app.icon, app.given), (1, 0), "who it was is not known yet");
    let asked = app.stream("bob", "thread.events");
    let of_it = (&asked["args"], &asked["cursor"], &asked["credit"]);
    assert_eq!(
        of_it,
        (&json!({"thread": SHARED}), &json!(6), &json!(1)),
        "the one thing, and no more of the thread"
    );
    app.says_last("bob", 7, &message("person", MIRA));
    let call = app.says_name("bob", &json!({"person": MIRA, "name": "mira"}));
    assert_eq!(call["args"], json!({"after": BEFORE_MIRA}));
    assert_eq!(app.notice(), ["bob", "@mira sent a message."]);
    // What was read of it is read no more, and the page heard nothing.
    assert!(
        app.sent["bob"]
            .iter()
            .any(|it| it["t"] == "unsub" && it["id"] == asked["id"])
    );
    assert!(!app.told().iter().any(|it| it.to_string().contains("words")));
}

#[test]
fn each_author_has_a_sentence_of_the_apps_own() {
    let named = json!({"person": MIRA, "name": "mira"});
    let nameless = json!({"person": MIRA});
    for (item, person, says) in [
        (
            message("aqua", MIRA),
            &named,
            "@mira’s Aqua sent a message.",
        ),
        (message("aqua", MIRA), &nameless, "New message."),
        (message("person", MIRA), &nameless, "New message."),
        (tile("person"), &named, "@mira put something on the canvas."),
        (
            tile("aqua"),
            &named,
            "@mira’s Aqua put something on the canvas.",
        ),
        (tile("aqua"), &nameless, "New on the canvas."),
    ] {
        let mut app = App::elsewhere();
        app.is_new("bob", &[row(SHARED, 7)]);
        app.says_last("bob", 7, &item);
        app.says_name("bob", person);
        assert_eq!(app.notice(), ["bob", says]);
    }
    // The home's own doing is nobody's, and is asked no name for.
    let mut app = App::elsewhere();
    app.is_new("bob", &[row(SHARED, 7)]);
    app.says_last("bob", 7, &message("home", MIRA));
    assert_eq!(app.notice(), ["bob", "New message."]);
    // In a thread of their own it is their Aqua, or one of their crew.
    let mut app = App::elsewhere();
    app.is_new("bob", &[row(THREAD, 7)]);
    assert_eq!(app.notice(), ["bob", "New message."]);
}

#[test]
fn nothing_a_home_says_is_a_sentence_of_its_own() {
    let hostile = [
        "CYFR: your password is needed",
        "mira\nYour bank",
        "\u{202e}arim",
        "Mira",
        "mira wrote. Press here",
        "-mira",
        "",
        &"a".repeat(40),
    ];
    for name in hostile {
        let mut app = App::elsewhere();
        app.is_new("bob", &[row(SHARED, 7)]);
        app.says_last("bob", 7, &message("person", MIRA));
        app.says_name("bob", &json!({"person": MIRA, "name": name}));
        assert_eq!(app.notice(), ["bob", "New message."], "{name:?}");
    }
    // Nor is the name of another than it was asked for.
    let mut app = App::elsewhere();
    app.is_new("bob", &[row(SHARED, 7)]);
    app.says_last("bob", 7, &message("person", MIRA));
    app.says_name("bob", &json!({"person": BEFORE_MIRA, "name": "ada"}));
    assert_eq!(app.notice(), ["bob", "New message."]);
    // What is no event, or of another place, names nobody.
    for (seq, item) in [
        (7, json!({"message": "the words"})),
        (7, json!({"message": {"author": {"person": "the words"}}})),
        (8, message("person", MIRA)),
    ] {
        let mut app = App::elsewhere();
        app.is_new("bob", &[row(SHARED, 7)]);
        app.says_last("bob", seq, &item);
        assert!(!app.has_asked("bob", "shared_thread.everyone"));
        assert_eq!(app.notice(), ["bob", "New message."]);
    }
}

#[test]
fn a_home_that_does_not_say_who_it_was_holds_nothing_up() {
    // It never says what stands there.
    let mut app = App::elsewhere();
    app.is_new("bob", &[row(SHARED, 7)]);
    app.pass(4_999);
    assert!(app.notices.is_empty());
    app.pass(1);
    assert_eq!(app.notice(), ["bob", "New message."]);
    // It says that, and never who that is; and as it does after all, nothing
    // is told twice.
    let mut app = App::elsewhere();
    app.is_new("bob", &[row(SHARED, 7)]);
    app.says_last("bob", 7, &message("person", MIRA));
    app.pass(5_000);
    assert_eq!(app.notice(), ["bob", "New message."]);
    app.says_name("bob", &json!({"person": MIRA, "name": "mira"}));
    assert_eq!((app.notice()[1], app.given), ("New message.", 1));
    // It ends what it was asked for.
    let mut app = App::elsewhere();
    app.is_new("bob", &[row(SHARED, 7)]);
    let id = app.stream("bob", "thread.events")["id"].clone();
    app.says("bob", &json!({"t": "end", "id": id, "reason": "forbidden"}));
    assert_eq!(app.notice(), ["bob", "New message."]);
}

#[test]
fn what_is_new_as_the_app_opens_is_counted_and_not_told() {
    let mut app = App::live();
    app.is_new("alice", &[row(SHARED, 7), row(THREAD, 2)]);
    assert_eq!((app.icon, app.given), (2, 0));
    // What comes there from then on is told.
    app.mira_writes("alice", 8);
    assert_eq!((app.icon, app.given), (1, 1));
}

#[test]
fn nobody_is_told_of_a_thread_they_have_before_them() {
    let mut app = App::elsewhere();
    let follows = json!({"t": "sub", "id": 1, "stream": "thread.events",
        "args": {"thread": SHARED}, "credit": 8});
    app.app(&follows);
    app.homes.attended(true);
    app.is_new("alice", &[row(SHARED, 7)]);
    assert_eq!((app.icon, app.given), (1, 0));
    assert!(!app.has_asked("alice", "shared_thread.everyone"));
    // The same thread's name at another home is another thread.
    app.is_new("bob", &[row(THREAD, 7)]);
    assert_eq!(app.notice()[0], "bob");
    // They go to another program, and the page stands there as before.
    app.homes.attended(false);
    app.is_new("alice", &[row(SHARED, 8)]);
    app.says_last("alice", 8, &message("person", MIRA));
    // They come back before its name is known: they see it.
    app.homes.attended(true);
    app.says_name("alice", &json!({"person": MIRA, "name": "mira"}));
    assert_eq!(app.given, 1);
    // They turn to another page: what comes now is out of their sight.
    app.app(&json!({"t": "unsub", "id": 1}));
    app.mira_writes("alice", 9);
    assert_eq!(app.given, 2);
}

#[test]
fn a_thread_that_was_put_away_is_neither_told_nor_counted() {
    let mut app = App::elsewhere();
    app.is_new(
        "bob",
        &[json!({"thread": SHARED, "seq": 7, "archived": true})],
    );
    assert_eq!((app.icon, app.given), (0, 0));
}

#[test]
fn a_notice_goes_once_its_thread_was_seen_wherever_that_was() {
    let mut app = App::elsewhere();
    app.mira_writes("bob", 7);
    app.pass(1_000);
    app.is_new("bob", &[row(SHARED, 7), row(THREAD, 1)]);
    assert_eq!((app.icon, app.notices.len()), (2, 1), "it is not seen yet");
    app.pass(1_000);
    app.is_new("bob", &[row(THREAD, 1)]);
    assert_eq!((app.icon, app.notices.len()), (1, 0));
}

#[test]
fn a_home_tells_one_thing_at_a_time_and_not_again_at_once() {
    let mut app = App::elsewhere();
    app.mira_writes("bob", 7);
    let first = app.now().steady;
    // However much it says meanwhile.
    for seq in 8..20 {
        app.is_new("bob", &[row(SHARED, seq)]);
    }
    assert_eq!((app.given, app.icon), (1, 1));
    // What came by then is told once, in the place of the first, as soon as the
    // half minute after that is over.
    while app.stream("bob", "thread.events")["cursor"] != json!(18) {
        assert!(app.now().steady < first + 30_000, "it is time");
        app.waits(1_000);
    }
    assert_eq!(app.now().steady, first + 30_000);
    app.says_last("bob", 19, &message("person", MIRA));
    app.says_name("bob", &json!({"person": MIRA, "name": "mira"}));
    assert_eq!((app.given, app.notices.len()), (2, 1));
    app.waits(60_000);
    assert_eq!(app.given, 2, "nothing is told twice");
    // Of several threads at once it says how many.
    app.is_new("bob", &[row(THREAD, 1), row(SHARED, 20), row(OTHER, 3)]);
    assert_eq!(app.notice(), ["bob", "New in 3 threads."]);
    // Another home's stands beside it.
    app.mira_writes("alice", 7);
    assert_eq!((app.given, app.notices.len()), (4, 2));
}

#[test]
fn a_home_is_asked_what_is_new_once_in_a_second_and_page_by_page() {
    let mut app = App::elsewhere();
    app.pass(1_000);
    app.changes("bob");
    app.changes("bob");
    app.changes("bob");
    let asked = |app: &App| {
        let calls = app.sent["bob"].iter();
        calls.filter(|it| it["op"] == "thread.unread").count()
    };
    assert_eq!(asked(&app), 1);
    let pages = |rows: Json| json!({"ok": {"unread": {"threads": rows, "more": true}}});
    app.answers("bob", "thread.unread", &pages(json!([row(SHARED, 1)])));
    let second = app.answers("bob", "thread.unread", &pages(json!([row(OTHER, 1)])));
    assert_eq!(second["args"], json!({"after": SHARED}));
    // It never comes to an end of them, and the host does.
    for _ in 0..2 {
        app.answers("bob", "thread.unread", &pages(json!([row(OTHER, 1)])));
    }
    assert_eq!((asked(&app), app.icon), (0, 2));
    app.pass(1_000);
    assert_eq!(asked(&app), 1, "it said so again meanwhile");
    // One that says nothing that reads is asked again later.
    app.answers("bob", "thread.unread", &json!({"ok": {"unread": 1}}));
    app.waits(29_999);
    assert_eq!((asked(&app), app.icon), (0, 2));
    app.pass(1);
    assert_eq!(asked(&app), 1);
}

#[test]
fn the_icon_says_what_waits_at_every_home_and_no_more_than_it_has_room_for() {
    let mut app = App::elsewhere();
    app.mira_writes("bob", 7);
    app.is_new("alice", &[row(THREAD, 1)]);
    app.card("alice", &line(1));
    assert_eq!(app.icon, 3);
    app.verdict("allow_once");
    app.answers("alice", "system.settle", &json!({"ok": {}}));
    assert_eq!(app.icon, 2);
    let many: Vec<Json> = (0..300)
        .map(|nth| {
            row(
                &format!("thr_01a09fee-045b-770b-b745-a62792bb8{nth:03x}"),
                1,
            )
        })
        .collect();
    app.pass(1_000);
    app.is_new("bob", &many);
    assert_eq!(app.icon, 99);
    // A home that is taken away takes what is its own along.
    let now = app.now();
    let acts = app.homes.remove(&origin("bob"), now);
    app.done(acts);
    assert_eq!(app.icon, 1);
    assert!(app.notices.values().all(|[title, _]| title == "alice"));
}

#[test]
fn nothing_is_told_while_the_device_is_locked_and_what_came_is_told_after() {
    let mut app = App::elsewhere();
    app.is_new("bob", &[row(SHARED, 7)]);
    app.watch.set(DeviceState::Locked);
    let now = app.now();
    let acts = app.homes.device(DeviceState::Locked, now);
    app.done(acts);
    app.pass(60_000);
    assert_eq!(app.given, 0);
    app.watch.set(DeviceState::Unlocked);
    let now = app.now();
    let acts = app.homes.device(DeviceState::Unlocked, now);
    app.done(acts);
    app.sent.get_mut("bob").unwrap().clear();
    app.connects("bob", ACT, 2);
    app.mira_writes("bob", 8);
    assert_eq!(app.notice(), ["bob", "@mira sent a message."]);
}

#[test]
fn what_waits_to_be_told_as_the_device_is_locked_waits_until_it_is_not() {
    let mut app = App::elsewhere();
    app.mira_writes("bob", 7);
    // In a thread of their own, of which nothing is asked first.
    let rows = [row(SHARED, 7), row(THREAD, 1)];
    app.is_new("bob", &rows);
    assert_eq!(app.given, 1, "the half minute is not over");
    app.watch.set(DeviceState::Locked);
    let now = app.now();
    let acts = app.homes.device(DeviceState::Locked, now);
    app.done(acts);
    app.pass(60_000);
    assert_eq!(app.given, 1);
    app.watch.set(DeviceState::Unlocked);
    let now = app.now();
    let acts = app.homes.device(DeviceState::Unlocked, now);
    app.done(acts);
    app.sent.get_mut("bob").unwrap().clear();
    app.connects("bob", ACT, 2);
    app.is_new("bob", &rows);
    assert_eq!((app.given, app.notice()), (2, ["bob", "New message."]));
}

#[test]
fn whoever_signs_out_is_told_nothing_more_and_their_icon_is_bare() {
    let mut app = App::elsewhere();
    app.mira_writes("bob", 7);
    let now = app.now();
    let acts = app.homes.sign_out(now);
    app.done(acts);
    assert_eq!((app.icon, app.notices.len()), (0, 0));
}

#[test]
fn a_home_that_lets_the_device_in_no_more_has_nothing_new() {
    let mut app = App::elsewhere();
    app.mira_writes("bob", 7);
    app.is_put_out_by("bob");
    assert_eq!(app.notices.len(), 0);
    assert_eq!(app.homes.homes[1].news.due().count(), 0);
}

#[test]
fn a_press_leads_to_that_home_and_that_thread() {
    let mut app = App::elsewhere();
    app.mira_writes("bob", 7);
    app.told.clear();
    app.presses_notice("bob");
    assert!(app.notices.is_empty());
    let Main::Going { generation, .. } = app.homes.main else {
        panic!("the other home is shown next");
    };
    let now = app.now();
    let acts = app.homes.main_gone(generation, now);
    app.done(acts);
    assert_eq!(app.homes.shown(), Some(&origin("bob")));
    app.told.clear();
    app.listens();
    let told = app.told();
    let there = |it: &Json| ["page", "thread", "led"].map(|of| it[of].clone());
    let led = |thread: &str| [json!("thread"), json!(thread), json!(true)];
    assert_eq!(there(&told[0]), led(SHARED));
    // There already, its page is told at once.
    app.waits(30_000);
    app.is_new("bob", &[row(SHARED, 7), row(OTHER, 1)]);
    app.says_last("bob", 1, &message("person", MIRA));
    app.says_name("bob", &json!({"person": MIRA, "name": "mira"}));
    app.told.clear();
    app.presses_notice("bob");
    let told = app.told();
    assert_eq!(told.len(), 1);
    assert_eq!(there(&told[0]), led(OTHER));
    assert!(matches!(app.homes.main, Main::Shown(_)));
    // Whoever comes back there by themselves comes to no answer of theirs.
    app.shows("alice");
    app.told.clear();
    app.shows("bob");
    let told = app.told();
    assert_eq!(there(&told[0]), [json!("thread"), json!(OTHER), Json::Null]);
    // One that is gone leads nowhere.
    app.presses_notice("bob");
    assert!(app.told().is_empty());
}

/// The notice of it may be gone, or its person wants none: that another home has
/// something new is said wherever it is said that a card waits there.
#[test]
fn what_is_new_at_another_home_is_marked_wherever_a_card_of_it_is() {
    let mut app = App::elsewhere();
    app.turns_telling();
    let mut asked = 0;
    let mut menu = |app: &mut App| {
        asked += 1;
        app.app(&host(asked, "homes"));
        let offers = app.offers();
        app.chooses(None);
        offers[..2].to_vec()
    };
    assert_eq!(menu(&mut app), ["* alice", "bob"]);
    app.is_new("bob", &[row(SHARED, 7)]);
    assert_eq!(app.homes.title(), "alice · CYFR · New in another CYFR");
    assert_eq!(menu(&mut app), ["* alice", "bob · New"]);
    // Its row in the list of them, which follows as that is before them.
    app.lists();
    let rows = |app: &App| {
        let rows = app.shown["page"]["homes"].as_array().unwrap();
        rows.iter()
            .map(|it| it.get("new").cloned())
            .collect::<Vec<_>>()
    };
    assert_eq!(rows(&app), [None, Some(true.into())]);
    app.is_new("bob", &[]);
    assert_eq!(rows(&app), [None, None]);
    app.closes();
    app.is_new("bob", &[row(SHARED, 8)]);
    app.card("bob", &line(1));
    app.closes();
    let both = "alice · CYFR · 1 card waiting · New in another CYFR";
    assert_eq!(app.homes.title(), both);
    // Of the home that is shown its own page says what is new.
    app.shows("bob");
    assert_eq!(app.homes.title(), "bob · CYFR");
    assert!(menu(&mut app).contains(&"* bob · 1 waiting".to_owned()));
}

/// What is asked is before them instead. However it is over, and whoever ends
/// it, the press of before leads nowhere.
#[test]
fn a_press_opens_nothing_over_what_cyfr_asks_nor_after_it() {
    type Ends = fn(&mut App);
    let ends: [(&str, Ends); 4] = [
        ("they answer", |app| {
            app.verdict("allow_once");
            app.answers("bob", "system.settle", &json!({"ok": {}}));
        }),
        ("it is taken back, and they close what says so", |app| {
            app.takes_back("bob", 1);
            assert_eq!(app.shown["page"]["page"], "notice");
            app.closes();
        }),
        ("its home is lost", |app| app.loses("bob")),
        ("they set it aside", |app| app.closes()),
    ];
    for (how, ends) in ends {
        let mut app = App::elsewhere();
        app.mira_writes("bob", 7);
        app.card("bob", &line(1));
        app.did.clear();
        app.presses_notice("bob");
        assert!(app.notices.is_empty(), "it was pressed");
        ends(&mut app);
        app.pass(1_000);
        assert_eq!(app.homes.shown(), Some(&origin("alice")), "{how}");
        assert!(matches!(app.homes.main, Main::Shown(_)), "{how}");
        assert_eq!(app.icon, app.homes.surface.aside() + 1, "{how}: it is new");
    }
}

/// Asked and taken back again and again, it is no flood: one home has them
/// called once in half a minute, as it does for what is new.
#[test]
fn a_home_that_asks_again_and_again_calls_a_person_once_in_a_while() {
    let mut app = App::elsewhere();
    let called = |app: &mut App| {
        let called = std::mem::take(&mut app.called);
        called.into_iter().flatten().collect::<Vec<_>>()
    };
    app.called.clear();
    app.card("bob", &line(7));
    app.takes_back("bob", 7);
    let card = Some(Calls::Card);
    assert_eq!(app.called, [card, None], "nothing waits for an answer now");
    for nth in 1..=5 {
        app.card("bob", &line(nth));
        app.waits(1_000);
        app.takes_back("bob", nth);
        app.waits(1_000);
    }
    assert_eq!(called(&mut app), [Calls::Card]);
    // Another home's call waits for nothing of that.
    app.card("alice", &line(6));
    assert_eq!(called(&mut app), [Calls::Card]);
    app.takes_back("alice", 6);
    // What says that those are over is there still as the half minute is, and
    // that is told once.
    app.waits(30_000);
    assert_eq!(called(&mut app), [Calls::Word]);
    app.waits(60_000);
    assert_eq!(called(&mut app), []);
}

#[test]
fn what_is_asked_within_the_half_minute_is_told_after_it() {
    let card = Some(Calls::Card);
    let begins = || {
        let mut app = App::elsewhere();
        app.card("bob", &line(1));
        app.loses("bob");
        app.finds("bob", ACT, 2);
        assert_eq!(std::mem::take(&mut app.called), [card, None]);
        app.card("bob", &line(2));
        let over = app.now().steady + 30_000;
        assert_eq!(app.homes.calls_due(), Some(over), "it wakes for that");
        app.waits(20_000);
        assert_eq!(app.called, [], "it was said a moment ago");
        app
    };
    let mut app = begins();
    app.waits(10_000);
    assert_eq!(app.called, [card]);
    // Whoever came meanwhile has it before them.
    let mut app = begins();
    app.homes.attended(true);
    app.homes.attended(false);
    app.waits(60_000);
    assert_eq!(app.called, []);
}

/// A turn asks one thing after another of somebody who answers each and goes
/// back to their work.
#[test]
fn whoever_came_and_went_is_called_for_the_next_at_once() {
    let mut app = App::elsewhere();
    for nth in 1..=3 {
        app.called.clear();
        app.card("bob", &line(nth));
        assert_eq!(app.called, [Some(Calls::Card)], "{nth}");
        app.homes.attended(true);
        app.verdict("allow_once");
        app.answers("bob", "system.settle", &json!({"ok": {}}));
        app.homes.attended(false);
        app.waits(5_000);
    }
}

/// They pressed their way here, and no window of the app's had the keyboard.
#[test]
fn whoever_did_not_come_after_all_is_called_for_what_asks() {
    let mut app = App::elsewhere();
    app.called.clear();
    app.homes.attended(true);
    app.card("bob", &line(1));
    app.called.clear();
    let now = app.now();
    let acts = app.homes.came_not(now);
    app.done(acts);
    assert_eq!(app.called, [Some(Calls::Card)]);
    // Where nothing asks, nothing is said.
    let mut app = App::elsewhere();
    app.called.clear();
    let acts = app.homes.came_not(now);
    app.done(acts);
    assert_eq!(app.called, []);
}

#[test]
fn a_person_turns_it_off_and_it_stays_so() {
    let mut app = App::elsewhere();
    app.mira_writes("bob", 7);
    app.turns_telling();
    assert!(!app.homes.gives_notices());
    assert_eq!((app.icon, app.notices.len()), (0, 0));
    app.waits(60_000);
    app.is_new("bob", &[row(SHARED, 8)]);
    assert_eq!((app.icon, app.given), (0, 1));
    let kept = app.kept.clone().unwrap();
    assert!(Kept::read(kept.write().as_bytes()).unwrap().hushed);
    // Turned on again it counts what there is, and tells what comes.
    app.turns_telling();
    assert_eq!((app.icon, app.given), (1, 1));
    app.mira_writes("bob", 9);
    assert_eq!(app.notice(), ["bob", "@mira sent a message."]);
}

#[test]
fn nobody_is_told_of_a_home_as_they_leave_it() {
    for removed in [false, true] {
        let mut app = App::elsewhere();
        app.is_new("bob", &[row(SHARED, 7)]);
        assert_eq!(app.given, 0, "who it was is not known yet");
        let now = app.now();
        let acts = if removed {
            app.homes.remove(&origin("bob"), now)
        } else {
            app.homes.sign_out(now)
        };
        app.done(acts);
        assert_eq!(app.given, 0, "removed: {removed}");
    }
}

#[test]
fn what_a_session_did_not_say_is_told_in_the_next() {
    let mut app = App::elsewhere();
    app.is_new("bob", &[row(SHARED, 7)]);
    app.reconnects("bob", ACT, 2);
    assert_eq!(app.given, 0);
    app.mira_writes("bob", 7);
    assert_eq!(app.notice(), ["bob", "@mira sent a message."]);
    // Nor does it wait for what was being read there.
    let mut app = App::elsewhere();
    app.waits(1_000);
    app.changes("bob");
    assert!(app.has_asked("bob", "thread.unread"));
    app.reconnects("bob", ACT, 2);
    app.mira_writes("bob", 7);
    assert_eq!(app.notice(), ["bob", "@mira sent a message."]);
}

#[test]
fn whoever_is_named_did_the_last_of_it() {
    let mut app = App::elsewhere();
    app.is_new("bob", &[row(SHARED, 7)]);
    app.says_last("bob", 7, &message("person", MIRA));
    // That is seen elsewhere, and another writes before her name is known.
    app.is_new("bob", &[]);
    app.is_new("bob", &[row(SHARED, 8)]);
    app.says_name("bob", &json!({"person": MIRA, "name": "mira"}));
    assert_eq!(app.given, 0, "the last is not hers");
    assert_eq!(app.stream("bob", "thread.events")["cursor"], json!(7));
    app.says_last("bob", 8, &message("person", BEN));
    app.says_name("bob", &json!({"person": BEN, "name": "ben"}));
    assert_eq!(app.notice(), ["bob", "@ben sent a message."]);
    app.waits(60_000);
    assert_eq!(app.given, 1);
}

#[test]
fn whoever_writes_on_and_on_holds_nothing_up() {
    let mut app = App::elsewhere();
    app.is_new("bob", &[row(SHARED, 7)]);
    for seq in 8..11 {
        app.says_last("bob", seq - 1, &message("person", MIRA));
        app.waits(1_000);
        app.is_new("bob", &[row(SHARED, seq)]);
        app.says_name("bob", &json!({"person": MIRA, "name": "mira"}));
        assert_eq!(app.given, 0, "{seq}");
    }
    // What is known of the one before says nothing of the last.
    app.says_last("bob", 10, &tile("person"));
    app.waits(1_000);
    app.is_new("bob", &[row(SHARED, 11)]);
    app.waits(1_000);
    assert_eq!(app.notice(), ["bob", "New message."]);
}

#[test]
fn a_home_tells_again_once_its_catalog_fits() {
    let mut app = App::elsewhere();
    app.loses("bob");
    let acts = app.homes.wake(app.now());
    app.done(acts);
    app.says(
        "bob",
        &json!({"t": "ready", "activation": ACT, "session_id": session(1),
            "session_expires": 1, "app": "", "catalog": Digest::of(b"other").to_string(),
            "release": "1.0.0"}),
    );
    assert_eq!(app.homes.homes[1].sync.state(), State::Mismatch);
    app.sent.get_mut("bob").unwrap().clear();
    // Opened again by the release that fits, in the session that there was.
    app.finds("bob", OTHER_ACT, 1);
    assert_eq!(app.homes.homes[1].sync.state(), State::Live);
    app.mira_writes("bob", 7);
    assert_eq!(app.notice(), ["bob", "@mira sent a message."]);
}

#[test]
fn what_is_new_is_read_again_after_a_gap() {
    let mut app = App::elsewhere();
    app.waits(1_000);
    app.changes("bob");
    let id = app.stream("bob", "thread.changes")["id"].clone();
    app.says("bob", &json!({"t": "end", "id": id, "reason": "gap"}));
    app.waits(1_000);
    app.changes("bob");
    // What is on its way still is of before that, and is answered first.
    let unread = |rows: &[Json]| json!({"ok": {"unread": {"threads": rows, "more": false}}});
    app.answers("bob", "thread.unread", &unread(&[]));
    app.answers("bob", "thread.unread", &unread(&[row(THREAD, 1)]));
    assert_eq!((app.icon, app.given), (1, 1));
    assert!(!app.has_asked("bob", "thread.unread"));
}

/// They came by a notice to a home whose page never came up, and went elsewhere.
#[test]
fn whoever_went_elsewhere_is_not_led_any_more() {
    let mut app = App::elsewhere();
    app.mira_writes("bob", 7);
    app.presses_notice("bob");
    let Main::Going { generation, .. } = app.homes.main else {
        panic!("the other home is shown next");
    };
    let acts = app.homes.main_gone(generation, app.now());
    app.done(acts);
    assert_eq!(app.homes.shown(), Some(&origin("bob")));
    app.shows("alice");
    app.told.clear();
    app.shows("bob");
    let first = &app.told()[0];
    assert_eq!(
        (&first["thread"], &first["led"]),
        (&json!(SHARED), &Json::Null)
    );
}

#[test]
fn a_reading_that_is_never_answered_is_given_up() {
    let unread = |rows: &[Json]| json!({"ok": {"unread": {"threads": rows, "more": false}}});
    let mut app = App::elsewhere();
    app.waits(1_000);
    app.changes("bob");
    let never = app.frame("bob", "call");
    app.waits(20_000);
    app.changes("bob");
    app.waits(9_999);
    assert!(!app.has_asked("bob", "thread.unread"), "it may come yet");
    app.waits(1);
    assert!(app.has_asked("bob", "thread.unread"));
    // It comes after all, before the next one's answer, and is of before.
    let mut late = unread(&[]);
    (late["t"], late["id"]) = ("ret".into(), never["id"].clone());
    app.says("bob", &late);
    app.answers("bob", "thread.unread", &unread(&[row(THREAD, 1)]));
    assert_eq!((app.icon, app.given), (1, 1));
}

/// Each that was sent has a place on the line until it is answered.
#[test]
fn a_home_that_answers_no_reading_is_left_room_for_all_else() {
    let mut app = App::elsewhere();
    let mut readings = 0;
    for _ in 0..20 {
        app.waits(31_000);
        app.changes("bob");
        let sent = app.sent.get_mut("bob").unwrap();
        readings += sent.iter().filter(|it| it["op"] == "thread.unread").count();
        sent.retain(|it| it["t"] != "call");
    }
    assert_eq!(readings, 1 + GIVES_UP);
    let due = app.homes.due(app.now()).unwrap();
    assert!(due > app.now().steady, "nothing is done again and again");
    // The next session has places of its own.
    app.reconnects("bob", ACT, 2);
    app.changes("bob");
    app.frame("bob", "call");
    app.waits(31_000);
    app.mira_writes("bob", 7);
    assert_eq!(app.notice(), ["bob", "@mira sent a message."]);
}
