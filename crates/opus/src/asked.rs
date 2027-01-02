// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a turn's person is asked before an operation of Opus's does what the
//! turn asks for: each that its catalog file says so of, and what starts by
//! itself before it is set, set otherwise or ended.

use arca::{AthanorRead, Lane, ReserveState, ScopedTx, Value};
use prima::digest::Digest;
use prima::op::TurnCard;
use prima::task::BoxFuture;
use prima::{Catalog, Refusal, RunId, ScopeId, ScopeSet, SharedThreadId, StandingId, ThreadId};
use sanctum::authority::StandingKind;
use sanctum::ops::system::{self, Verdict};
use sanctum::testing::{athanor_of, by_device};
use sanctum::{Caller, Outcome, RawCall};
use serde_json::json;
use serde_json::value::to_raw_value;

use crate::files::home::{Home, live_home, shipped_home};
use crate::ops::{ScheduleHandlers, ScheduleSet};
use crate::ports::Called;
use crate::tables::{ADD_TOOL, ADD_TOOL_SERVER, FEEDS, SCHEDULES};
use crate::triggers::tests::{counts, every_minute, noting, places, shipped};
use crate::{feeds, schedules};

const KINDS: [(StandingKind, &str); 3] = [
    (StandingKind::Schedule, "schedule.delete"),
    (StandingKind::Webhook, "webhook.delete"),
    (StandingKind::Feed, "feed.delete"),
];

/// What starts by itself of `home`'s sender, and what names it to the
/// operation that ends it.
async fn starts(home: &Home, kind: StandingKind) -> serde_json::Value {
    let athanor = athanor_of(home.sender);
    let id = places(&home.opus.sanctum, athanor, kind, noting()).await;
    match kind {
        StandingKind::Webhook => json!({ "webhook": id }),
        StandingKind::Feed => json!({ "name": "many", "seen": feed(home).await }),
        _ => json!({ "schedule": id }),
    }
}

/// At which revision the schedule `id` of the sender's is, and the feed
/// `many`: what whoever has just looked at one changes it from.
async fn schedule(home: &Home, id: StandingId) -> u64 {
    let there = home.rows(home.sender, move |rows| Ok(schedules::find(rows, id)?));
    there.await.unwrap().unwrap().revision
}

async fn feed(home: &Home) -> u64 {
    let there = home.rows(home.sender, |rows| Ok(feeds::named(rows, "many")?));
    there.await.unwrap().unwrap().revision
}

/// The shape of `counts`, as a card shows it.
const SHAPE: &str = "n: a whole number";

/// What names a schedule of the sender's, or a feed, and the revision it is
/// at, paused already or not.
async fn stands(home: &Home, family: &str, is_paused: bool) -> serde_json::Value {
    let me = by_device(home.sender);
    let (of, set) = if family == "feed" {
        let name = format!("turned{}", u8::from(is_paused));
        let set = home.does(&me, "feed.set", counts(&name, 5)).await.unwrap();
        (json!({ "name": name }), set)
    } else {
        let set = json!({ "title": "Mornings", "when": every_minute(), "starts": noting() });
        let set = home.does(&me, "schedule.set", set).await.unwrap();
        (json!({ "schedule": set["set"]["schedule"] }), set)
    };
    let mut args = of;
    args["seen"] = set["set"]["revision"].clone();
    if is_paused {
        let pause = format!("{family}.pause");
        home.does(&me, &pause, args.clone()).await.unwrap();
    }
    args
}

/// Has a server of the sender's offer the tool `get`, and says how it is
/// declared.
async fn offers_a_tool(home: &Home) -> Digest {
    let declared = Digest::of(b"get");
    let kept = home.rows(home.sender, move |rows| {
        let (ask, declared) = (RunId::mint(1, [9; 10]), declared.to_string());
        let (ask, name) = (ask.to_string(), Value::Text("github"));
        let server = [
            ("name", name),
            ("ask_id", Value::Text(&ask)),
            (
                "reached",
                Value::Text(r#"{"url":{"url":"https://tools.example/mcp"}}"#),
            ),
            ("patterns", Value::Null),
            ("revision", Value::Integer(1)),
            ("state", Value::Text("connected")),
            ("reason", Value::Null),
            ("tools_digest", Value::Text(&declared)),
            ("answered_by", Value::Null),
            ("call_key", Value::Null),
        ];
        ScopedTx::run(rows, ADD_TOOL_SERVER, server)?;
        let tool = [
            ("server", name),
            ("tool", Value::Text("get")),
            ("description", Value::Null),
            ("input_schema", Value::Text("{}")),
            ("digest", Value::Text(&declared)),
        ];
        ScopedTx::run(rows, ADD_TOOL, tool)?;
        Ok(())
    });
    kept.await.unwrap();
    declared
}

/// Every operation that its catalog file has a turn's person asked about asks
/// them, where nothing was allowed the turn, and says no more than that.
#[tokio::test]
async fn each_operation_asks_a_turn_s_person_as_its_catalog_file_says() {
    let home = shipped_home().await;
    // Files are offered beside the thread alone.
    let turn = home.turn_beside(home.sender, Some(home.thread));
    home.puts(home.sender, "data/a.txt", b"here").await;
    let catalog = crate::ops::declare(Catalog::default());
    let asks = catalog
        .operations()
        .filter_map(|decl| match decl.turn_card {
            Some(turn_card @ (TurnCard::Scoped | TurnCard::OnceOnly)) => {
                Some((decl.name.to_string(), turn_card))
            }
            Some(TurnCard::None) | None => None,
        });
    let asks: Vec<_> = asks.collect();
    let mut asked = Vec::new();
    for (named, turn_card) in asks {
        let args = match named.as_str() {
            "file.write" => json!({ "path": "data/a.txt", "content": { "text": "a" } }),
            "file.move" => json!({ "path": "data/a.txt", "to": "data/b.txt" }),
            "file.delete" => json!({ "path": "data/a.txt" }),
            "file.offer" => json!({
                "thread": home.thread, "to": home.recipient, "files": ["data/a.txt"],
            }),
            "schedule.set" => json!({
                "title": "Mornings", "when": every_minute(), "starts": noting(),
            }),
            "feed.set" => counts("new", 5),
            "schedule.pause" | "feed.pause" | "schedule.resume" | "feed.resume" => {
                let (family, does) = named.split_once('.').unwrap();
                stands(&home, family, does == "resume").await
            }
            "toolserver.call" => json!({
                "server": "github", "tool": "get", "arguments": {},
                "declared": offers_a_tool(&home).await,
            }),
            named => {
                let kind = KINDS.iter().find(|(_, ends)| *ends == named);
                let (kind, _) = kind.unwrap_or_else(|| panic!("nobody says how to {named}"));
                starts(&home, *kind).await
            }
        };
        let card = home.is_asked(&turn, &named, args.clone()).await;
        assert_eq!(
            home.is_asked(&turn, &named, args.clone()).await,
            card,
            "{named}"
        );
        asked.push((named, turn_card, args, card));
    }
    assert_eq!(asked.len(), 14, "{asked:?}");
    let kept: Vec<_> = home.cards().await.iter().map(|card| card.card).collect();
    let cards: Vec<_> = asked.iter().map(|(.., card)| *card).collect();
    assert_eq!(kept, cards);

    // Nothing was done: the file is as it was, and its person ends what
    // starts by itself, which is there still.
    let files = home.everything(home.sender).await;
    assert_eq!(files, [("data/a.txt".to_owned(), b"here".to_vec())].into());
    for (named, turn_card, args, card) in asked {
        // What is allowed once at a time is allowed no other way.
        let for_good = home.says(card, Verdict::AllowAlways).await;
        let refused = for_good.err().map(|why| why.reason.as_str().to_owned());
        // What lets a file be moved lets it be written where it was: that is
        // the answer to the card for writing it too.
        let otherwise = match (turn_card, named.as_str()) {
            (TurnCard::OnceOnly, _) => Some("asked_each_time".to_owned()),
            (_, "file.write") => Some("card_settled".to_owned()),
            _ => None,
        };
        assert_eq!(refused, otherwise, "{named}");
        if KINDS.iter().any(|(_, ends)| *ends == named) {
            let ended = home.does(&by_device(home.sender), &named, args).await;
            assert!(ended.unwrap().get("deleted").is_some(), "{named}");
        }
    }
}

/// What a schedule, a webhook or a feed is called, and what it starts, is on
/// the card, and never what that is given.
#[tokio::test]
async fn a_turn_ends_what_starts_by_itself_as_its_person_allows_each_time() {
    let thread = ThreadId::mint(1, [1; 10]);
    let note = format!("A note in {thread}");
    for (kind, named) in KINDS {
        let home = live_home().await;
        let turn = home.turn(home.sender);
        let args = starts(&home, kind).await;
        let id = args.as_object().unwrap().values().next().unwrap();
        let id = id.as_str().unwrap().to_owned();
        let (title, label, called, does) = match kind {
            StandingKind::Schedule => ("End this schedule", "Schedule", "Fetch", note.as_str()),
            StandingKind::Webhook => ("End this webhook", "Webhook", "Pushes", note.as_str()),
            _ => (
                "End this feed",
                "Feed",
                "How many",
                "api#fetch of r:local.http:2.0.4",
            ),
        };
        let its_name = if label == "Feed" { "Title" } else { "Name" };
        let card = home.is_asked(&turn, named, args.clone()).await;
        let shown = home.cards().await.pop().unwrap();
        assert_eq!((shown.card, shown.title.as_str()), (card, title));
        // A feed has a name of its own, and no id.
        let named_as = match kind {
            StandingKind::Schedule | StandingKind::Webhook => format!("\"{called}\" ({id})"),
            _ => id,
        };
        let facts = shown.facts.iter().skip(1);
        let facts: Vec<_> = facts
            .map(|it| (it.label.as_str(), it.value.as_str()))
            .collect();
        assert_eq!(
            facts,
            [
                (label, named_as.as_str()),
                (its_name, called),
                ("Starts", does)
            ]
        );

        home.says(card, Verdict::AllowOnce).await.unwrap();
        home.does(&turn, named, args.clone()).await.unwrap();
        // It is not there any more, and nobody is asked about it.
        let gone = home.is_refused(&turn, named, args.clone()).await;
        assert!(gone.ends_with("_not_found"), "{gone}");
        assert_eq!(home.cards().await.len(), 1);

        // Another is another, and what they say no to stays.
        let another = starts(&home, kind).await;
        let denied = home.is_asked(&turn, named, another.clone()).await;
        assert_ne!(denied, card);
        home.says(denied, Verdict::Deny).await.unwrap();
        assert_eq!(
            home.is_refused(&turn, named, another.clone()).await,
            "line_denied"
        );
        // Its person ends it themselves, and nobody is asked.
        let me = by_device(home.sender);
        home.does(&me, named, another).await.unwrap();
        assert_eq!(home.cards().await.len(), 2);
    }
}

/// Sets the schedule `id`, or a new one, to start a note in `thread`.
async fn sets(home: &Home, who: &Caller, id: Option<StandingId>, title: &str) -> StandingId {
    let mut args = json!({
        "title": title, "when": { "cron": { "expression": "* * * * *", "zone": 0 } },
        "starts": noting(),
    });
    if let Some(id) = id {
        (args["schedule"], args["seen"]) = (json!(id), json!(schedule(home, id).await));
        args["seen_paused"] = json!(false);
    }
    let set = home.does(who, "schedule.set", args).await.unwrap();
    StandingId::parse(set["set"]["schedule"].as_str().unwrap()).unwrap()
}

/// All that starts by itself of the sender's, as its rows have it.
async fn set(home: &Home) -> serde_json::Value {
    let set = home.rows(home.sender, |rows| {
        let schedules: Vec<schedules::Schedule> = crate::triggers::after(rows, SCHEDULES, "")?;
        let feeds: Vec<feeds::Feed> = crate::triggers::after(rows, FEEDS, "")?;
        let schedules = schedules
            .iter()
            .map(|it| json!([it.id, it.title, it.when, it.starts, it.next]));
        let feeds = feeds.iter().map(|it| {
            let binding = prima::json::write(&it.binding.write());
            json!([it.id, binding, it.version, it.next])
        });
        Ok(json!([
            schedules.collect::<Vec<_>>(),
            feeds.collect::<Vec<_>>()
        ]))
    });
    set.await.unwrap()
}

/// What the last card shows beside who asks, what a yes for good is for and whom that
/// counts for.
async fn shown(home: &Home) -> Vec<(String, String)> {
    let facts = home.cards().await.pop().unwrap().facts.into_iter();
    let facts = facts.map(|it| (it.label, it.value));
    let beside = ["Asked by", "Always allow covers", "Always allow counts for"];
    facts
        .filter(|(label, _)| !beside.contains(&label.as_str()))
        .collect()
}

fn facts(facts: &[(&str, &str)]) -> Vec<(String, String)> {
    let facts = facts.iter();
    facts
        .map(|(label, value)| ((*label).to_owned(), (*value).to_owned()))
        .collect()
}

/// A title of `most` characters, all but the first of them nothing anybody would
/// see, and how a card spells it out: longer than one fact of it.
fn longest(most: usize) -> (String, String) {
    let unseen = ["\u{fe0f}", "\\u{fe0f}"];
    let [title, spelled] = unseen.map(|it| format!("\u{2708}{}", it.repeat(most - 1)));
    assert!(title.chars().count() == most && spelled.chars().count() > 512);
    (title, spelled)
}

/// What `facts` say under `label`, in as many of them as that takes.
fn said(facts: Vec<system::Fact>, label: &str) -> String {
    let pieces = facts
        .into_iter()
        .filter(|it| it.label.trim_end_matches(", continued") == label);
    let pieces = pieces.inspect(|it| assert!(it.untrusted));
    pieces.map(|it| it.value).collect()
}

/// Nothing starts by itself, starts something else, at another time or no
/// more, by a turn's doing alone: its person is asked about each, and shown
/// all of what would run while they are away.
#[tokio::test]
async fn a_turn_sets_a_schedule_as_its_person_allows() {
    let home = shipped_home().await;
    let (turn, me) = (home.turn(home.sender), by_device(home.sender));
    let id = sets(&home, &me, None, "Mornings").await;
    let thread = ThreadId::mint(1, [1; 10]);
    let args = async |change: serde_json::Value| {
        let mut args = json!({
            "schedule": id, "seen": schedule(&home, id).await, "seen_paused": false,
            "title": "Mornings", "when": every_minute(), "starts": noting(),
        });
        let change = change.as_object().unwrap().clone();
        args.as_object_mut().unwrap().extend(change);
        args
    };
    // As it is already, nobody is asked, and nothing changes.
    let before = set(&home).await;
    let same = args(json!({})).await;
    let same = home.does(&turn, "schedule.set", same).await;
    assert_eq!(same.unwrap()["set"]["schedule"], json!(id));
    assert_eq!(set(&home).await, before);

    let fetches = json!({ "reagent": {
        "entry": "r:local.http", "function": "api#fetch", "input": { "url": "https://a.example/" },
    } });
    let was = [
        (
            "On",
            format!(r#""Mornings" ({id}), starting a note in {thread}"#),
        ),
        ("Changes the schedule", "Mornings".to_owned()),
        ("Until now: starts", format!("A note in {thread}")),
        ("Until now: when", "* * * * * at UTC+00:00".to_owned()),
    ];
    let to_fetch = format!(r#""Mornings" ({id}), starting r:local.http"#);
    let noted = format!("A note in {thread}");
    for (change, on, so) in [
        (
            json!({ "title": "Evenings" }),
            &was[0].1,
            [
                ("Name", "Evenings"),
                ("When", "* * * * * at UTC+00:00"),
                ("Starts", &noted),
                ("Says", "Good morning"),
            ]
            .to_vec(),
        ),
        (
            json!({ "when": { "cron": { "expression": "0 8 * * 1-5", "zone": -210 } } }),
            &was[0].1,
            [
                ("Name", "Mornings"),
                ("When", "Monday to Friday at 08:00, UTC-03:30 (0 8 * * 1-5)"),
                ("Starts", &noted),
                ("Says", "Good morning"),
            ]
            .to_vec(),
        ),
        (
            json!({ "starts": fetches }),
            &to_fetch,
            [
                ("Name", "Mornings"),
                ("When", "* * * * * at UTC+00:00"),
                ("Starts", "api#fetch of r:local.http"),
                ("Input", r#"url: "https://a.example/""#),
            ]
            .to_vec(),
        ),
    ] {
        let before = set(&home).await;
        let asked = args(change.clone()).await;
        let card = home.is_asked(&turn, "schedule.set", asked.clone()).await;
        assert_eq!(set(&home).await, before, "{change}");
        let mut expected = vec![("On", on.as_str())];
        expected.extend(
            was[1..]
                .iter()
                .map(|(label, value)| (*label, value.as_str())),
        );
        expected.extend(so);
        assert_eq!(shown(&home).await, facts(&expected), "{change}");
        // It was a yes to this change of what there was, and to one.
        home.says(card, Verdict::AllowOnce).await.unwrap();
        let other = args(json!({ "title": "Another" })).await;
        let other = home.is_asked(&turn, "schedule.set", other).await;
        assert_ne!(other, card);
        home.does(&turn, "schedule.set", asked).await.unwrap();
        assert_ne!(set(&home).await, before, "{change}");
        let back = args(json!({})).await;
        home.does(&me, "schedule.set", back).await.unwrap();
        assert_eq!(set(&home).await, before);
        // Once its person set it otherwise, it is a change of something else:
        // what was allowed of it as it was is not done, and a change of what it
        // is now is asked about.
        let asked = args(change.clone()).await;
        let again = home.is_asked(&turn, "schedule.set", asked.clone()).await;
        assert_ne!(again, card);
        home.says(again, Verdict::AllowOnce).await.unwrap();
        let theirs = args(json!({ "title": "Theirs" })).await;
        home.does(&me, "schedule.set", theirs).await.unwrap();
        let stale = home.does(&turn, "schedule.set", asked).await.unwrap_err();
        assert_eq!(stale.refusal().reason.as_str(), "schedule_changed");
        let since = args(change).await;
        let since = home.is_asked(&turn, "schedule.set", since).await;
        assert_ne!(since, again);
        home.says(since, Verdict::Deny).await.unwrap();
        let back = args(json!({})).await;
        home.does(&me, "schedule.set", back).await.unwrap();
    }
}

/// A turn pauses what starts by itself, and has it go on, as its person allows,
/// who is shown what it is called and what it starts, and before it goes on all
/// that it then does. What is so already asks nobody. A change of one that is
/// paused says that it stays so.
#[tokio::test]
async fn a_turn_pauses_and_resumes_as_its_person_allows() {
    let home = shipped_home().await;
    let turn = home.turn(home.sender);
    let fetch = "api#fetch of r:local.http:2.0.4";
    let note = format!("A note in {}", ThreadId::mint(1, [1; 10]));
    for (family, label) in [("schedule", "Schedule"), ("feed", "Feed")] {
        let args = stands(&home, family, false).await;
        let of = if family == "feed" {
            let feed = home.rows(home.sender, |rows| Ok(feeds::named(rows, "turned0")?));
            format!("turned0, {}", feed.await.unwrap().unwrap().id)
        } else {
            format!(r#""Mornings" ({})"#, args["schedule"].as_str().unwrap())
        };
        let [pauses, goes_on] = if family == "feed" {
            let pauses = [("Title", "How many"), ("Starts", fetch)].to_vec();
            let goes_on = [
                ("Title", "How many"),
                ("Starts", fetch),
                ("Every", "5 minutes"),
                ("Input", "no fields"),
                ("Expected result", SHAPE),
                ("First run", "Right away"),
            ];
            [pauses, goes_on.to_vec()]
        } else {
            let pauses = [("Name", "Mornings"), ("Starts", &note)].to_vec();
            let goes_on = [
                ("Name", "Mornings"),
                ("When", "* * * * * at UTC+00:00"),
                ("Starts", &note),
                ("Says", "Good morning"),
            ];
            [pauses, goes_on.to_vec()]
        };
        for (does, undoes, says) in [("pause", "resume", pauses), ("resume", "pause", goes_on)] {
            let [does, undoes] = [does, undoes].map(|it| format!("{family}.{it}"));
            let cards = home.cards().await.len();
            home.does(&turn, &undoes, args.clone()).await.unwrap();
            let same = home.cards().await.len();
            assert_eq!(same, cards, "{undoes}: it is so already");
            let before = set(&home).await;
            let card = home.is_asked(&turn, &does, args.clone()).await;
            assert_eq!(set(&home).await, before, "{does}");
            let expected = [vec![(label, of.as_str())], says].concat();
            assert_eq!(shown(&home).await, facts(&expected), "{does}");
            home.says(card, Verdict::AllowOnce).await.unwrap();
            home.does(&turn, &does, args.clone()).await.unwrap();
            assert_ne!(set(&home).await, before, "{does}");
        }
    }
    let mut args = stands(&home, "schedule", true).await;
    args["title"] = json!("Evenings");
    args["seen_paused"] = json!(true);
    (args["when"], args["starts"]) = (every_minute(), noting());
    home.is_asked(&turn, "schedule.set", args).await;
    let says_so = (
        "Until now: state".to_owned(),
        "Paused, and stays paused".to_owned(),
    );
    assert!(shown(&home).await.contains(&says_so));
}

/// A yes to have one go on is to what it was set to then, and to that pause: set
/// otherwise since, or resumed and paused again, it is asked about anew. The
/// very same asked again is the same question.
#[tokio::test]
async fn a_yes_to_go_on_is_to_what_was_shown_and_to_that_pause() {
    for family in ["schedule", "feed"] {
        for is_changed in [true, false] {
            let home = shipped_home().await;
            let (turn, me) = (home.turn(home.sender), by_device(home.sender));
            let mut args = stands(&home, family, true).await;
            let [resume, pause, sets] =
                ["resume", "pause", "set"].map(|it| format!("{family}.{it}"));
            let card = home.is_asked(&turn, &resume, args.clone()).await;
            assert_eq!(home.is_asked(&turn, &resume, args.clone()).await, card);
            home.says(card, Verdict::AllowOnce).await.unwrap();
            if is_changed {
                let mut other = match family {
                    "feed" => counts("turned1", 5),
                    _ => json!({ "title": "Mornings", "when": every_minute(), "starts": noting() }),
                };
                if family == "feed" {
                    other["input"] = json!({ "url": "https://other.example/" });
                } else {
                    other["starts"]["thread"]["note"] = json!("Something else");
                    other["schedule"] = args["schedule"].clone();
                }
                (other["seen"], other["seen_paused"]) = (args["seen"].clone(), json!(true));
                let set = home.does(&me, &sets, other).await.unwrap();
                args["seen"] = set["set"]["revision"].clone();
            } else {
                home.does(&me, &resume, args.clone()).await.unwrap();
                home.does(&me, &pause, args.clone()).await.unwrap();
            }
            let before = set(&home).await;
            let again = home.is_asked(&turn, &resume, args.clone()).await;
            assert_ne!(again, card, "{family} {is_changed}");
            assert_eq!(set(&home).await, before);
        }
    }
}

/// What is allowed for good of one is for that one, however it is set later and
/// however often: not for another, nor for a feed that is made anew under its
/// name.
#[tokio::test]
async fn a_pause_and_a_return_are_allowed_for_good_of_one_alone() {
    let home = shipped_home().await;
    let (turn, me) = (home.turn(home.sender), by_device(home.sender));
    for family in ["schedule", "feed"] {
        let [pause, resume] = ["pause", "resume"].map(|it| format!("{family}.{it}"));
        let args = stands(&home, family, false).await;
        for does in [&pause, &resume] {
            let card = home.is_asked(&turn, does, args.clone()).await;
            home.says(card, Verdict::AllowAlways).await.unwrap();
            home.does(&turn, does, args.clone()).await.unwrap();
        }
        for does in [&pause, &resume, &pause] {
            let before = set(&home).await;
            home.does(&turn, does, args.clone()).await.unwrap();
            assert_ne!(set(&home).await, before, "{does}");
        }
        if family == "feed" {
            home.does(&me, "feed.delete", args.clone()).await.unwrap();
        }
        let another = stands(&home, family, false).await;
        home.is_asked(&turn, &pause, another).await;
    }
}

/// Nobody is asked about more than they can be shown: what a turn would have
/// something started with, or hold to, is on the card to the last letter, or
/// it is refused. Its person sets it themselves.
#[tokio::test]
async fn a_turn_asks_about_nothing_its_person_is_shown_in_part() {
    let home = shipped_home().await;
    let (turn, me) = (home.turn(home.sender), by_device(home.sender));
    let fields = |many: usize| -> serde_json::Value {
        let field = |n| (format!("field_{n:034}"), json!({ "type": "integer" }));
        (0..many).map(field).collect()
    };
    let shaped = |many| {
        let mut args = counts("many", 5);
        let inner = json!({ "type": "object", "fields": fields(many) });
        let both = json!({ "one": inner, "other": inner });
        args["shape"] = json!({ "type": "object", "fields": both });
        args["input"] = json!({ "url": "a".repeat(4_000) });
        args
    };
    let given = |long: usize| {
        let input = json!({ "url": "a".repeat(long) });
        let reagent = json!({ "entry": "r:local.http", "function": "api#fetch", "input": input });
        json!({ "title": "Fetch", "when": every_minute(), "starts": { "reagent": reagent } })
    };
    let says = |long: usize| {
        let note = json!({ "thread": ThreadId::mint(1, [1; 10]), "note": "a".repeat(long) });
        json!({ "title": "Say it", "when": every_minute(), "starts": { "thread": note } })
    };
    let all = (0..20).map(|n| format!("field_{n:034} (may be missing): a whole number"));
    let all = all.collect::<Vec<_>>().join("; ");
    let shape = format!("one (may be missing): ({all}); other (may be missing): ({all})");
    let input = format!("url: \"{}\"", "a".repeat(8_000));
    for (named, short, long, label, says) in [
        ("feed.set", shaped(20), shaped(60), "Expected result", shape),
        ("schedule.set", given(8_000), given(16_000), "Input", input),
    ] {
        home.is_asked(&turn, named, short).await;
        let facts = shown(&home).await;
        let pieces = facts.iter();
        let pieces = pieces.filter(|(it, _)| it.trim_end_matches(", continued") == label);
        let whole: String = pieces.map(|(_, piece)| piece.as_str()).collect();
        assert_eq!(whole, says, "{label}");
        let cards = home.cards().await.len();
        let refused = home.is_refused(&turn, named, long.clone()).await;
        assert_eq!(refused, "line_not_shown", "{label}");
        assert_eq!(home.cards().await.len(), cards);
        home.does(&me, named, long).await.unwrap();
    }
    // The longest note there may be has room.
    home.is_asked(&turn, "schedule.set", says(4_096)).await;
    let facts = shown(&home).await;
    let said = facts
        .iter()
        .filter(|(label, _)| label.trim_end_matches(", continued") == "Says");
    assert_eq!(said.map(|(_, note)| note.len()).sum::<usize>(), 4_096);
}

/// What a feed is shown as is as long as Opus keeps it, by the shape of the
/// call: a longer one is refused before anybody is asked.
#[tokio::test]
async fn a_feed_is_shown_as_no_more_than_the_catalog_says_that_it_may_be() {
    let home = shipped_home().await;
    let (turn, me) = (home.turn(home.sender), by_device(home.sender));
    let shown_as = |long: usize| {
        let mut args = counts("many", 5);
        args["label"] = json!("é".repeat(long));
        args
    };
    for who in [&turn, &me] {
        let refused = home.is_refused(who, "feed.set", shown_as(81)).await;
        assert_eq!(refused, "argument_out_of_bounds");
    }
    assert_eq!(home.cards().await.len(), 0);
    home.is_asked(&turn, "feed.set", shown_as(80)).await;
    home.does(&me, "feed.set", shown_as(80)).await.unwrap();
}

/// Whoever says again what is so already changes nothing, also of when it next
/// starts: one whose time has come, and that nobody has started yet, still
/// starts for it.
#[tokio::test]
async fn a_schedule_that_is_so_already_keeps_the_time_it_was_to_start_at() {
    let home = live_home().await;
    let (turn, me) = (home.turn(home.sender), by_device(home.sender));
    let once = json!({ "at": home.clock.now().0 + 30_000 });
    let mut all = Vec::new();
    for when in [every_minute(), once] {
        let mut args = json!({ "title": "Mornings", "when": when, "starts": noting() });
        let made = home.does(&me, "schedule.set", args.clone()).await.unwrap();
        args["schedule"] = made["set"]["schedule"].clone();
        args["seen"] = made["set"]["revision"].clone();
        args["seen_paused"] = json!(false);
        all.push((args, made));
    }
    let before = set(&home).await;
    for late in [0, 90_000] {
        home.clock.advance_ms(late);
        for (args, made) in &all {
            for who in [&turn, &me] {
                let same = home.does(who, "schedule.set", args.clone()).await;
                assert_eq!(same.as_ref(), Ok(made), "{late} ms late");
                assert_eq!(set(&home).await, before, "{late} ms late");
            }
        }
    }
    assert!(home.cards().await.is_empty());
}

/// What is allowed for good is to have one thing started by itself, and no
/// change of what its person set themselves is allowed with it.
#[tokio::test]
async fn a_schedule_allowed_for_good_is_of_what_it_starts_and_changes_no_other() {
    let home = live_home().await;
    let (turn, me) = (home.turn(home.sender), by_device(home.sender));
    let theirs = sets(&home, &me, None, "Mornings").await;
    let new = |title: &str| json!({ "title": title, "when": every_minute(), "starts": noting() });
    let card = home.is_asked(&turn, "schedule.set", new("One")).await;
    let before = set(&home).await;
    home.says(card, Verdict::AllowAlways).await.unwrap();
    assert_eq!(set(&home).await, before);
    for title in ["One", "Two"] {
        let made = home.does(&turn, "schedule.set", new(title)).await.unwrap();
        assert!(made["set"]["schedule"].is_string(), "{made}");
    }
    let elsewhere =
        json!({ "thread": { "thread": ThreadId::mint(1, [2; 10]), "note": "Good morning" } });
    let mut another = new("Three");
    another["starts"] = elsewhere;
    home.is_asked(&turn, "schedule.set", another).await;
    let mut change = new("Mine now");
    change["schedule"] = json!(theirs);
    change["seen"] = json!(schedule(&home, theirs).await);
    change["seen_paused"] = json!(false);
    home.is_asked(&turn, "schedule.set", change).await;
}

/// The feed of a name is set, and set otherwise, as its person allows. What
/// is allowed for good is of its name and the reagent it is from.
#[tokio::test]
async fn a_turn_sets_a_feed_as_its_person_allows() {
    let home = shipped_home().await;
    let (turn, me) = (home.turn(home.sender), by_device(home.sender));
    let new = home.is_asked(&turn, "feed.set", counts("many", 5)).await;
    assert_eq!(set(&home).await, json!([[], []]));
    let of = "api#fetch of r:local.http:2.0.4";
    const SHAPE: &str = "n: a whole number";
    let expected = [
        ("Name", "many, from r:local.http"),
        ("Title", "How many"),
        ("Starts", of),
        ("Every", "5 minutes"),
        ("Input", "no fields"),
        ("Expected result", SHAPE),
        ("First run", "Right away"),
    ];
    assert_eq!(shown(&home).await, facts(&expected));
    home.does(&me, "feed.set", counts("many", 5)).await.unwrap();
    let before = set(&home).await;
    // The very same is there, and nobody is asked. Otherwise it is another
    // question than whether it is made.
    home.says(new, Verdict::AllowOnce).await.unwrap();
    home.does(&turn, "feed.set", counts("many", 5))
        .await
        .unwrap();
    let changed = async |minutes| {
        let mut args = counts("many", minutes);
        args["seen"] = json!(feed(&home).await);
        args["seen_paused"] = json!(false);
        args
    };
    let every_minute = changed(1).await;
    let card = home.is_asked(&turn, "feed.set", every_minute).await;
    assert_eq!(set(&home).await, before);
    let expected = [
        ("Name", "many, from r:local.http"),
        ("Replaces", "How many"),
        ("Until now: starts", of),
        ("Last result", "Cleared"),
        ("Title", "How many"),
        ("Starts", of),
        ("Every", "1 minute"),
        ("Input", "no fields"),
        ("Expected result", SHAPE),
        ("First run", "Right away"),
    ];
    assert_eq!(shown(&home).await, facts(&expected));
    // Another shape alone is another question, and is shown.
    let mut shaped = changed(1).await;
    shaped["shape"]["fields"]["n"]["type"] = json!("string");
    let other = home.is_asked(&turn, "feed.set", shaped).await;
    assert_ne!(other, card);
    let holds = |(label, value): &(String, String)| {
        label == "Expected result" && value.starts_with("n: text of up to ")
    };
    assert!(shown(&home).await.iter().any(holds));
    home.says(card, Verdict::AllowAlways).await.unwrap();
    for minutes in [1, 2] {
        let otherwise = changed(minutes).await;
        home.does(&turn, "feed.set", otherwise).await.unwrap();
        assert_ne!(set(&home).await, before);
    }
    home.is_asked(&turn, "feed.set", counts("others", 1)).await;

    // What its results hold to is part of it, also where nothing else of it is
    // another.
    let home = shipped_home().await;
    let (turn, me) = (home.turn(home.sender), by_device(home.sender));
    home.does(&me, "feed.set", counts("many", 5)).await.unwrap();
    let mut otherwise = counts("many", 5);
    otherwise["shape"] = json!({ "type": "string", "max": 9 });
    (otherwise["seen"], otherwise["seen_paused"]) = (json!(feed(&home).await), json!(false));
    home.is_asked(&turn, "feed.set", otherwise).await;
    let holds = ("Expected result", "text of up to 9 characters");
    assert!(shown(&home).await.contains(&facts(&[holds])[0]));

    // A yes to one change is to a change of what there was.
    let home = shipped_home().await;
    let (turn, me) = (home.turn(home.sender), by_device(home.sender));
    home.does(&me, "feed.set", counts("many", 5)).await.unwrap();
    let changed = async |minutes| {
        let mut args = counts("many", minutes);
        args["seen"] = json!(feed(&home).await);
        args["seen_paused"] = json!(false);
        args
    };
    let asked = changed(1).await;
    let card = home.is_asked(&turn, "feed.set", asked.clone()).await;
    home.says(card, Verdict::AllowOnce).await.unwrap();
    let theirs = changed(10).await;
    home.does(&me, "feed.set", theirs).await.unwrap();
    let stale = home.does(&turn, "feed.set", asked).await.unwrap_err();
    assert_eq!(stale.refusal().reason.as_str(), "feed_changed");
    let since = changed(1).await;
    let since = home.is_asked(&turn, "feed.set", since).await;
    assert_ne!(since, card);
}

/// A turn writes a title, a note and what a reagent is given from all it had
/// read, so whoever finds what it set has read that too. A person writes what
/// they set themselves, and says nothing of what they leave as it was.
#[tokio::test]
async fn what_a_turn_sets_says_what_it_was_written_from() {
    let home = shipped_home().await;
    let me = by_device(home.sender);
    let own = ScopeId::Athanor(athanor_of(home.sender));
    let studio = ScopeId::Shared(SharedThreadId::mint(1, [7; 10]));
    let [clean, told] = [vec![own], vec![own, studio]].map(ScopeSet::from_iter);
    // Each time another turn, which has read nothing yet.
    let finds = async |named: &str| {
        let later = home.turn(home.sender);
        home.outcome(&later, named, json!({})).await.unwrap().read
    };
    let schedule = json!({ "title": "Tuesday", "when": every_minute(), "starts": noting() });
    let mut set = json!(null);
    for (sets, lists, args) in [
        ("schedule.set", "schedule.list", schedule.clone()),
        ("feed.set", "feed.list", counts("many", 5)),
    ] {
        assert_eq!(finds(lists).await, clean, "{lists}");
        let turn = home.turn(home.sender);
        home.turn_reads(home.sender, &told);
        let card = home.is_asked(&turn, sets, args.clone()).await;
        home.says(card, Verdict::AllowOnce).await.unwrap();
        let done = home.does(&turn, sets, args).await.unwrap();
        assert_eq!(finds(lists).await, told, "{lists}");
        if sets == "schedule.set" {
            set = done["set"]["schedule"].clone();
        }
    }

    let mut args = schedule;
    let id = StandingId::parse(set.as_str().unwrap()).unwrap();
    (args["schedule"], args["seen_paused"]) = (set, json!(false));
    let note = json!({ "thread": ThreadId::mint(1, [2; 10]), "note": "Mine" });
    let at_eight = json!({ "cron": { "expression": "0 8 * * *", "zone": 0 } });
    for (what, now) in [
        ("title", json!("Mine")),
        ("starts", json!({ "thread": note })),
        ("when", at_eight),
    ] {
        args[what] = now;
        args["seen"] = json!(self::schedule(&home, id).await);
        home.does(&me, "schedule.set", args.clone()).await.unwrap();
        assert_eq!(finds("schedule.list").await, told, "{what}");
    }
    // Whatever of it is said anew, and all of it at once.
    args["title"] = json!("All mine");
    args["starts"] = noting();
    args["when"] = every_minute();
    args["seen"] = json!(self::schedule(&home, id).await);
    home.does(&me, "schedule.set", args).await.unwrap();
    assert_eq!(finds("schedule.list").await, told, "everything");
}

/// A turn that pauses one, or has one go on, does so from all it had read, though
/// what is set stays as it was. Whoever finds it since, or is refused of it, has
/// read that.
#[tokio::test]
async fn what_a_turn_pauses_or_has_go_on_is_from_what_that_had_read() {
    for family in ["schedule", "feed"] {
        for does in ["pause", "resume"] {
            let home = shipped_home().await;
            let own = ScopeId::Athanor(athanor_of(home.sender));
            let studio = ScopeId::Shared(SharedThreadId::mint(1, [7; 10]));
            let told = ScopeSet::from_iter([own, studio]);
            let mut args = stands(&home, family, does == "resume").await;
            let [does, lists] = [does, "list"].map(|it| format!("{family}.{it}"));
            // Each time another turn, which has read nothing yet.
            let later = home.turn(home.sender);
            let before = home.outcome(&later, &lists, json!({})).await.unwrap();
            assert_eq!(before.read, ScopeSet::from_iter([own]), "{does}");
            let turn = home.turn(home.sender);
            home.turn_reads(home.sender, &told);
            let card = home.is_asked(&turn, &does, args.clone()).await;
            home.says(card, Verdict::AllowOnce).await.unwrap();
            home.does(&turn, &does, args.clone()).await.unwrap();
            let later = home.turn(home.sender);
            let since = home.outcome(&later, &lists, json!({})).await.unwrap();
            assert_eq!(since.read, told, "{does}");
            // As it is already, and as it was never.
            for seen in [args["seen"].clone(), json!(99)] {
                let later = home.turn(home.sender);
                args["seen"] = seen;
                let read = match home.outcome(&later, &does, args.clone()).await {
                    Ok(answer) => answer.read,
                    Err(why) => why.read().clone(),
                };
                assert_eq!(read, told, "{does} {args}");
            }
        }
    }
}

/// A list says whether there is more, which it knows of the next one alone:
/// whoever is told so has read what that was written from, and nothing of what
/// comes after.
#[tokio::test]
async fn whoever_is_told_that_a_list_goes_on_has_read_what_the_next_is_from() {
    const PAGE: usize = 50;
    let home = shipped_home().await;
    let me = by_device(home.sender);
    let own = ScopeId::Athanor(athanor_of(home.sender));
    let [studio, other] = [7, 8].map(|n| ScopeId::Shared(SharedThreadId::mint(1, [n; 10])));
    let schedule = |n: usize| json!({ "title": format!("The {n}."), "when": every_minute(), "starts": noting() });
    let feed = |n: usize| counts(&format!("n{n:02}"), 5);
    for (sets, lists, args) in [
        (
            "schedule.set",
            "schedule.list",
            &schedule as &dyn Fn(usize) -> serde_json::Value,
        ),
        ("feed.set", "feed.list", &feed),
    ] {
        for n in 0..PAGE {
            // Schedules are listed as they were made.
            home.clock.advance_ms(1);
            home.does(&me, sets, args(n)).await.unwrap();
        }
        let mut expected = ScopeSet::from_iter([own]);
        for (n, from) in [(PAGE, studio), (PAGE + 1, other)] {
            home.clock.advance_ms(1);
            let turn = home.turn(home.sender);
            home.turn_reads(home.sender, &ScopeSet::from_iter([own, from]));
            let card = home.is_asked(&turn, sets, args(n)).await;
            home.says(card, Verdict::AllowOnce).await.unwrap();
            home.does(&turn, sets, args(n)).await.unwrap();
            expected.insert(studio);
            let later = home.turn(home.sender);
            let read = home.outcome(&later, lists, json!({})).await.unwrap().read;
            assert_eq!(read, expected, "{lists} of {}", n + 1);
        }
    }
}

/// `who` sets a schedule so, under a key it is always the same call by.
async fn sets_once(home: &Home, who: &Caller, args: &serde_json::Value) -> Outcome {
    let raw = RawCall {
        idem: Some("once".to_owned()),
        ..RawCall::new(to_raw_value(args).unwrap().into())
    };
    let (gate, first, again) = (
        home.opus.sanctum.gate(),
        home.opus.clone(),
        home.opus.clone(),
    );
    let answered = gate.answer::<ScheduleSet>(
        who,
        raw,
        move |call| -> BoxFuture<'static, _> {
            Box::pin(async move { ScheduleHandlers::set(&first, call).await })
        },
        move |call| -> BoxFuture<'static, _> {
            Box::pin(async move { ScheduleHandlers::set_repeat(&again, call).await })
        },
    );
    answered.await
}

/// A turn that asks for the same change again under its key is not told that
/// it was made where its person was only asked.
#[tokio::test]
async fn a_change_that_was_only_asked_about_is_not_said_to_be_made() {
    let home = live_home().await;
    let (turn, me) = (home.turn(home.sender), by_device(home.sender));
    let id = sets(&home, &me, None, "Mornings").await;
    let args = json!({
        "schedule": id, "seen": schedule(&home, id).await, "seen_paused": false,
        "title": "Evenings", "when": every_minute(), "starts": noting(),
    });
    let first = sets_once(&home, &turn, &args).await.unwrap();
    let first: serde_json::Value = serde_json::from_str(first.get()).unwrap();
    assert!(first["asked"]["card"].is_string(), "{first}");
    let again = sets_once(&home, &turn, &args).await.unwrap_err();
    assert_eq!(again.class(), prima::Class::Uncertain);
}

/// What such a call is told goes by the schedule as it is by then, and so by
/// what that was written from since.
#[tokio::test]
async fn a_call_made_again_has_read_what_was_written_since_the_first() {
    let home = shipped_home().await;
    let (turn, me) = (home.turn(home.sender), by_device(home.sender));
    let own = ScopeId::Athanor(athanor_of(home.sender));
    let studio = ScopeId::Shared(SharedThreadId::mint(1, [7; 10]));
    let id = sets(&home, &me, None, "Mornings").await;
    let mut args = json!({
        "schedule": id, "seen": schedule(&home, id).await, "seen_paused": false,
        "title": "Mornings", "when": every_minute(), "starts": noting(),
    });
    let first = args.clone();
    for _ in 0..2 {
        let read = sets_once(&home, &turn, &first).await.unwrap().read;
        assert_eq!(read, ScopeSet::from_iter([own]));
    }
    home.turn_reads(home.sender, &ScopeSet::from_iter([own, studio]));
    args["title"] = json!("Evenings");
    let card = home.is_asked(&turn, "schedule.set", args.clone()).await;
    home.says(card, Verdict::AllowOnce).await.unwrap();
    home.does(&turn, "schedule.set", args).await.unwrap();
    let again = sets_once(&home, &turn, &first).await.unwrap_err();
    assert_eq!(again.class(), prima::Class::Uncertain);
    assert!(again.read().contains(&studio));
}

/// A yes is to ending what they were shown: once it is set otherwise it is
/// asked about anew, and a time that it fires at changes nothing of it.
#[tokio::test]
async fn what_was_set_otherwise_since_its_card_is_asked_about_anew() {
    let home = live_home().await;
    let (turn, me) = (home.turn(home.sender), by_device(home.sender));
    let id = sets(&home, &me, None, "Every morning").await;
    let args = json!({ "schedule": id });
    let card = home.is_asked(&turn, "schedule.delete", args.clone()).await;
    home.says(card, Verdict::AllowOnce).await.unwrap();
    sets(&home, &me, Some(id), "The one that matters").await;
    let again = home.is_asked(&turn, "schedule.delete", args.clone()).await;
    assert_ne!(again, card);
    sets(&home, &me, Some(id), "Every morning").await;
    home.clock.advance_ms(60_000);
    let ended = home.does(&turn, "schedule.delete", args.clone()).await;
    assert_eq!(ended.unwrap(), json!({ "deleted": args }));
}

/// A home whose disk is nearly full ends what starts by itself still, as its
/// person asks for it. A turn asks them there too, and they can say no; a yes
/// takes something on, and waits for room. One they said before is used.
#[tokio::test]
async fn a_home_whose_disk_is_nearly_full_takes_no_new_yes_and_uses_one_there_was() {
    for (kind, named) in KINDS {
        let home = live_home().await;
        let (turn, me) = (home.turn(home.sender), by_device(home.sender));
        let (args, store) = (starts(&home, kind).await, home.opus.sanctum.store());
        let depleted = |depleted: bool| {
            home.clock.leave_free(if depleted { 0 } else { u64::MAX });
            arca::testkit::look_at_disk(store);
            let found = store.reserve() == ReserveState::Depleted;
            assert_eq!(found, depleted);
        };
        depleted(true);
        let card = home.is_asked(&turn, named, args.clone()).await;
        let yes = home.says(card, Verdict::AllowOnce).await.unwrap_err();
        assert_eq!(yes.reason.as_str(), "storage_depleted");
        depleted(false);
        home.says(card, Verdict::AllowOnce).await.unwrap();
        depleted(true);
        home.does(&turn, named, args).await.unwrap();

        depleted(false);
        let args = starts(&home, kind).await;
        depleted(true);
        let card = home.is_asked(&turn, named, args.clone()).await;
        home.says(card, Verdict::Deny).await.unwrap();
        assert_eq!(
            home.is_refused(&turn, named, args.clone()).await,
            "line_denied"
        );
        home.does(&me, named, args).await.unwrap();
        assert_eq!(home.cards().await.len(), 2);
        // The lane it is written in is one that such a home has open.
        let shut = store.write(Lane::Normal, |_| Ok::<_, prima::Refusal>(()));
        assert!(shut.await.is_err());
    }
}

/// An answer for good to a note under Today is for that place and for no thread
/// of a day: it holds on every day, and one to the thread of some day holds for
/// that alone. A day's thread is named by none that is set from now on, and one
/// that was set for it before stays so.
#[tokio::test]
async fn an_answer_for_today_is_for_every_day_and_for_no_day_s_own_thread() {
    let mut home = shipped_home().await;
    let turn = home.turn(home.sender);
    let day = ThreadId::mint(1, [6; 10]);
    let set = |title: &str, of: serde_json::Value| {
        let mut note = json!({ "note": "Water the plants" });
        note.as_object_mut()
            .unwrap()
            .extend(of.as_object().unwrap().clone());
        json!({ "title": title, "when": every_minute(), "starts": { "thread": note } })
    };
    let (days, today) = (json!({ "thread": day }), json!({}));
    // As one was set, and allowed for good, before a day's thread was told
    // from any other.
    home.opus.readers = std::sync::Arc::new(Calls(vec![(day, "Daily".to_owned())]));
    let card = home
        .is_asked(&turn, "schedule.set", set("Then", days.clone()))
        .await;
    home.says(card, Verdict::AllowAlways).await.unwrap();
    let then = home
        .does(&turn, "schedule.set", set("Then", days.clone()))
        .await;
    let then = then.unwrap()["set"].take();

    home.opus.readers = std::sync::Arc::new(OfADay(day));
    let card = home
        .is_asked(&turn, "schedule.set", set("Mornings", today.clone()))
        .await;
    let facts = home.cards().await.pop().unwrap().facts;
    assert_eq!(said(facts.clone(), "Starts"), "A note in Today");
    let always = facts
        .iter()
        .find(|it| it.label == "Always allow covers")
        .unwrap();
    assert_eq!(always.value, "Schedule this: a note in Today");
    home.says(card, Verdict::AllowAlways).await.unwrap();
    for title in ["Mornings", "Evenings"] {
        let made = home.does(&turn, "schedule.set", set(title, today.clone()));
        assert!(made.await.unwrap()["set"].is_object());
    }
    let refused = home.is_refused(&turn, "schedule.set", set("Another", days.clone()));
    assert_eq!(refused.await, "thread_of_a_day");

    // Its person calls the one from before something else. It goes where it did.
    let me = by_device(home.sender);
    let mut renamed = set("Since", days);
    renamed["schedule"] = then["schedule"].clone();
    renamed["seen"] = then["revision"].clone();
    renamed["seen_paused"] = json!(false);
    home.does(&me, "schedule.set", renamed).await.unwrap();
    let kept = home.rows(home.sender, |rows| {
        let kept: Vec<schedules::Schedule> = crate::triggers::after(rows, SCHEDULES, "")?;
        Ok(kept.into_iter().find(|it| it.title == "Since"))
    });
    let kept = kept.await.unwrap().unwrap();
    let crate::ops::schedule::Starts::Thread(note) = kept.starts else {
        panic!("it says a note")
    };
    assert_eq!(note.thread, Some(day));
}

/// The one thread there is, which is of a day.
struct OfADay(ThreadId);

impl crate::ports::RunReaders for OfADay {
    fn waits(&self, _: &AthanorRead<'_, '_>, _: RunId) -> Result<bool, Refusal> {
        Ok(false)
    }

    fn called(&self, _: &AthanorRead<'_, '_>, thread: ThreadId) -> Result<Option<Called>, Refusal> {
        let daily = Called::Daily("Daily, 2026-12-31".to_owned());
        Ok((thread == self.0).then_some(daily))
    }
}

/// What each thread is called. One does not read, and any other is nobody's.
struct Calls(Vec<(ThreadId, String)>);

impl crate::ports::RunReaders for Calls {
    fn waits(&self, _: &AthanorRead<'_, '_>, _: RunId) -> Result<bool, Refusal> {
        Ok(false)
    }

    fn called(&self, _: &AthanorRead<'_, '_>, thread: ThreadId) -> Result<Option<Called>, Refusal> {
        if thread == ThreadId::mint(1, [4; 10]) {
            return Err(crate::rows::CORRUPT.into());
        }
        let known = self.0.iter().find(|(it, _)| *it == thread);
        Ok(known.map(|(_, called)| Called::Titled(called.clone())))
    }
}

/// What a yes for good is to is said by what its person calls it, on the card and
/// so in the list of what they allowed. It is bound to the thread and the schedule
/// themselves: called something else, they are the same, and another that is
/// called as they were is another.
#[tokio::test]
async fn an_answer_for_good_is_read_by_a_name_and_holds_whatever_that_is_then() {
    let mut home = shipped_home().await;
    let [groceries, other] = [6, 7].map(|n| ThreadId::mint(1, [n; 10]));
    let calls = |known: &[(ThreadId, &str)]| {
        let known = known.iter().map(|(it, called)| (*it, (*called).to_owned()));
        std::sync::Arc::new(Calls(known.collect()))
    };
    let turn = home.turn(home.sender);
    let set = |thread: ThreadId, title: &str| {
        json!({ "title": title, "when": every_minute(),
            "starts": { "thread": { "thread": thread, "note": "Buy milk" } } })
    };
    home.opus.readers = calls(&[(groceries, "Groceries")]);
    let card = home
        .is_asked(&turn, "schedule.set", set(groceries, "Milk"))
        .await;
    let facts = home.cards().await.pop().unwrap().facts;
    let named = format!(r#"a note in "Groceries" ({groceries})"#);
    assert_eq!(said(facts.clone(), "On"), named);
    let always = facts.iter().find(|it| it.label == "Always allow covers");
    assert_eq!(always.unwrap().value, format!("Schedule this: {named}"));
    home.says(card, Verdict::AllowAlways).await.unwrap();

    home.opus.readers = calls(&[(groceries, "Shopping"), (other, "Groceries")]);
    let made = home
        .does(&turn, "schedule.set", set(groceries, "Eggs"))
        .await;
    let made = made.unwrap()["set"].take();
    home.is_asked(&turn, "schedule.set", set(other, "Eggs"))
        .await;

    let (id, seen) = (made["schedule"].as_str().unwrap(), &made["revision"]);
    let it = json!({ "schedule": id, "seen": seen });
    let card = home.is_asked(&turn, "schedule.pause", it.clone()).await;
    let facts = home.cards().await.pop().unwrap().facts;
    let named = format!(r#""Eggs" ({id})"#);
    assert_eq!(said(facts.clone(), "Schedule"), named);
    let always = facts
        .iter()
        .find(|it| it.label == "Always allow covers")
        .unwrap();
    assert!(
        always.value.ends_with(&format!(": {named}")),
        "{}",
        always.value
    );
    home.says(card, Verdict::AllowAlways).await.unwrap();
    home.does(&turn, "schedule.pause", it).await.unwrap();
}

/// A card about a note names the thread it goes to by what its person calls it,
/// between quotes, and by its id: as it is set, set otherwise, paused, resumed
/// and ended. That is
/// there whole, however long it is spelled out.
#[tokio::test]
async fn a_card_about_a_note_says_which_thread_it_goes_to() {
    let mut home = shipped_home().await;
    let [garden, planes] = [6, 7].map(|n| ThreadId::mint(1, [n; 10]));
    let (longest, spelled) = longest(120);
    let known = vec![(garden, "The \"garden\"".to_owned()), (planes, longest)];
    home.opus.readers = std::sync::Arc::new(Calls(known));
    let turn = home.turn(home.sender);
    let set = |thread: ThreadId, title: &str| {
        json!({ "title": title, "when": every_minute(),
            "starts": { "thread": { "thread": thread, "note": "Water it" } } })
    };
    let asks = async |operation: &str, args: serde_json::Value| {
        let card = home.is_asked(&turn, operation, args).await;
        let cards = home.cards().await;
        let card = cards.into_iter().find(|it| it.card == card).unwrap();
        card.facts
    };
    // One nobody has, and one that does not read, is named by its id alone.
    let [unread, gone] = [4, 5].map(|n| ThreadId::mint(1, [n; 10]));
    for thread in [unread, gone] {
        let facts = asks("schedule.set", set(thread, "Gone")).await;
        assert_eq!(said(facts, "Starts"), format!("A note in {thread}"));
    }

    let me = by_device(home.sender);
    for (thread, called) in [(garden, r#"The \"garden\""#), (planes, &spelled)] {
        let named = format!(r#"A note in "{called}" ({thread})"#);
        let facts = asks("schedule.set", set(thread, "Garden")).await;
        assert_eq!(said(facts, "Starts"), named);

        let made = home.does(&me, "schedule.set", set(thread, "Garden")).await;
        let made = made.unwrap()["set"].take();
        let (id, seen) = (&made["schedule"], &made["revision"]);
        let mut other = set(gone, "Garden");
        (other["schedule"], other["seen"]) = (id.clone(), seen.clone());
        other["seen_paused"] = json!(false);
        let facts = asks("schedule.set", other).await;
        assert_eq!(said(facts, "Until now: starts"), named);
        let it = json!({ "schedule": id, "seen": seen });
        let facts = asks("schedule.pause", it.clone()).await;
        assert_eq!(said(facts, "Starts"), named);
        home.does(&me, "schedule.pause", it.clone()).await.unwrap();
        let facts = asks("schedule.resume", it).await;
        assert_eq!(said(facts, "Starts"), named);
        let facts = asks("schedule.delete", json!({ "schedule": id })).await;
        assert_eq!(said(facts, "Starts"), named);
    }
}

/// What starts by itself is on its card by all that it is called, however long
/// that is spelled out: as it is set, set otherwise, paused, resumed and ended.
#[tokio::test]
async fn a_card_says_the_whole_of_what_it_is_about_is_called() {
    let home = shipped_home().await;
    let (turn, me) = (home.turn(home.sender), by_device(home.sender));
    let asks = async |operation: &str, args: &serde_json::Value, called: &str, labels: &[&str]| {
        home.is_asked(&turn, operation, args.clone()).await;
        let facts = home.cards().await.pop().unwrap().facts;
        for label in labels {
            assert_eq!(said(facts.clone(), label), called, "{operation}: {label}");
        }
    };

    let (title, called) = longest(120);
    let mut args = json!({ "title": title, "when": every_minute(), "starts": noting() });
    asks("schedule.set", &args, &called, &["Name"]).await;
    let mut made = home.does(&me, "schedule.set", args.clone()).await.unwrap();
    let made = made["set"].take();
    let it = json!({ "schedule": made["schedule"], "seen": made["revision"] });
    (args["schedule"], args["seen"]) = (it["schedule"].clone(), it["seen"].clone());
    args["seen_paused"] = json!(false);
    args["when"] = json!({ "cron": { "expression": "0 8 * * *", "zone": 0 } });
    asks(
        "schedule.set",
        &args,
        &called,
        &["Changes the schedule", "Name"],
    )
    .await;
    asks("schedule.pause", &it, &called, &["Name"]).await;
    home.does(&me, "schedule.pause", it.clone()).await.unwrap();
    asks("schedule.resume", &it, &called, &["Name"]).await;
    let ends = json!({ "schedule": it["schedule"] });
    asks("schedule.delete", &ends, &called, &["Name"]).await;

    let mut args = counts("many", 5);
    let (label, called) = longest(80);
    args["label"] = json!(label);
    asks("feed.set", &args, &called, &["Title"]).await;
    let made = home.does(&me, "feed.set", args.clone()).await.unwrap();
    let it = json!({ "name": "many", "seen": made["set"]["revision"] });
    (args["seen"], args["seen_paused"]) = (it["seen"].clone(), json!(false));
    args["every_minutes"] = json!(1);
    asks("feed.set", &args, &called, &["Replaces", "Title"]).await;
    asks("feed.pause", &it, &called, &["Title"]).await;
    home.does(&me, "feed.pause", it.clone()).await.unwrap();
    asks("feed.resume", &it, &called, &["Title"]).await;
    asks("feed.delete", &it, &called, &["Title"]).await;
}

/// Whether an entry runs, and has a function of that name, says of it: a turn
/// that is told, or whose person is asked, has read what that was written from.
#[tokio::test]
async fn what_a_turn_would_have_start_by_itself_is_told_from_what_its_entry_is_from() {
    let home = shipped_home().await;
    let turn = home.turn(home.sender);
    let from = ScopeId::Shared(SharedThreadId::mint(1, [7; 10]));
    let http = shipped().iter().find(|it| it.entry().name() == "http");
    let (compendium, athanor) = (&home.opus.compendium, athanor_of(home.sender));
    let sources = ScopeSet::from_iter([from]);
    let made = compendium::testkit::made_anew(compendium, athanor, http.unwrap().clone(), sources);
    made.await.unwrap();
    let schedule = |function: &str| {
        json!({ "title": "Mornings", "when": every_minute(), "starts": { "reagent": {
            "entry": "r:local.http", "function": function, "input": {},
        } } })
    };
    let feed = |function: &str| {
        let mut args = counts("many", 5);
        args["function"] = json!(function);
        args
    };
    let (gone, there) = ("api#nothing", "api#fetch");
    for (named, of_none, of_one) in [
        ("schedule.set", schedule(gone), schedule(there)),
        ("feed.set", feed(gone), feed(there)),
    ] {
        let refused = home.outcome(&turn, named, of_none).await;
        let refused = refused.map(drop).unwrap_err();
        assert_eq!(refused.refusal().reason.as_str(), "function_unknown");
        assert!(refused.read().contains(&from), "{named} is refused");
        let asked = home.outcome(&turn, named, of_one).await.unwrap();
        assert!(asked.read.contains(&from), "{named} asks");
    }
}

#[tokio::test]
async fn a_change_of_what_is_paused_promises_no_run() {
    for family in ["schedule", "feed"] {
        let home = shipped_home().await;
        let turn = home.turn(home.sender);
        let paused = stands(&home, family, true).await;
        let mut args = if family == "schedule" {
            json!({"schedule":paused["schedule"],"title":"Evenings","when":every_minute(),"starts":noting()})
        } else {
            counts(paused["name"].as_str().unwrap(), 10)
        };
        args["seen"] = paused["seen"].clone();
        args["seen_paused"] = json!(true);
        home.is_asked(&turn, &format!("{family}.set"), args).await;
        let card = home.cards().await.pop().unwrap();
        assert!(
            card.facts
                .iter()
                .any(|it| it.value.contains("stays paused"))
        );
        let says = card.sentence.unwrap_or_default();
        assert!(says.starts_with("While active, it runs"), "{says}");
    }
}

#[tokio::test]
async fn one_minute_is_one_minute_on_the_card() {
    let home = shipped_home().await;
    home.is_asked(&home.turn(home.sender), "feed.set", counts("many", 1))
        .await;
    let facts = shown(&home).await;
    let every = facts.iter().find(|(label, _)| label == "Every").unwrap();
    assert_eq!(every.1, "1 minute");
}

#[tokio::test]
async fn a_schedule_with_no_time_left_is_not_resumed_and_nobody_is_asked() {
    let home = shipped_home().await;
    let (turn, me) = (home.turn(home.sender), by_device(home.sender));
    let once = json!({"title":"Once","when":{"at":home.clock.now().0+60000},"starts":noting()});
    let set = home.does(&me, "schedule.set", once).await.unwrap();
    let args = json!({"schedule":set["set"]["schedule"],"seen":set["set"]["revision"]});
    home.does(&me, "schedule.pause", args.clone())
        .await
        .unwrap();
    // Asked about in time, and answered too late.
    home.is_asked(&turn, "schedule.resume", args.clone()).await;
    let card = home.cards().await.pop().unwrap();
    home.clock.advance_ms(61000);
    home.says(card.card, Verdict::AllowOnce).await.unwrap();
    for by in [&turn, &me] {
        let refused = home.does(by, "schedule.resume", args.clone()).await;
        let refused = refused.unwrap_err();
        assert_eq!(refused.refusal().reason.as_str(), "schedule_over");
    }
    assert_eq!(home.cards().await.len(), 1, "the one asked in time");
}
