// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a turn's person is asked before an operation of Opus's does what the
//! turn asks for: each that its catalog file says so of, and what starts by
//! itself before it is set, set otherwise or ended.

use arca::{AthanorRead, Lane, ReserveState, ScopedTx, Value};
use prima::digest::Digest;
use prima::op::TurnApproval;
use prima::task::BoxFuture;
use prima::{Catalog, Refusal, RunId, ScopeId, ScopeSet, SharedThreadId, StandingId, ThreadId};
use sanctum::authority::StandingKind;
use sanctum::ops::system::{self, Verdict};
use sanctum::testing::{self, athanor_of, by_device};
use sanctum::{Caller, Outcome, RawCall};
use serde_json::json;
use serde_json::value::to_raw_value;

use crate::files::home::{Home, live_home, shipped_home};
use crate::ops::{ScheduleHandlers, ScheduleSet};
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
        StandingKind::Feed => json!({ "name": "many" }),
        _ => json!({ "schedule": id }),
    }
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
        .filter_map(|decl| match decl.turn_approval {
            Some(approval @ (TurnApproval::Scoped | TurnApproval::OnceOnly)) => {
                Some((decl.name.to_string(), approval))
            }
            Some(TurnApproval::None) | None => None,
        });
    let asks: Vec<_> = asks.collect();
    let mut asked = Vec::new();
    for (named, approval) in asks {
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
        asked.push((named, approval, args, card));
    }
    assert_eq!(asked.len(), 10, "{asked:?}");
    let kept: Vec<_> = home.cards().await.iter().map(|card| card.card).collect();
    let cards: Vec<_> = asked.iter().map(|(.., card)| *card).collect();
    assert_eq!(kept, cards);

    // Nothing was done: the file is as it was, and its person ends what
    // starts by itself, which is there still.
    let files = home.everything(home.sender).await;
    assert_eq!(files, [("data/a.txt".to_owned(), b"here".to_vec())].into());
    for (named, approval, args, card) in asked {
        // What is allowed once at a time is allowed no other way.
        let for_good = home.says(card, Verdict::AllowAlways).await;
        let refused = for_good.err().map(|why| why.reason.as_str().to_owned());
        let each_time = (approval == TurnApproval::OnceOnly).then(|| "asked_each_time".to_owned());
        assert_eq!(refused, each_time, "{named}");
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
        let card = home.is_asked(&turn, named, args.clone()).await;
        let shown = home.cards().await.pop().unwrap();
        assert_eq!((shown.card, shown.title.as_str()), (card, title));
        let facts = shown.facts.iter().skip(1);
        let facts: Vec<_> = facts
            .map(|it| (it.label.as_str(), it.value.as_str()))
            .collect();
        assert_eq!(
            facts,
            [(label, id.as_str()), ("Called", called), ("Starts", does)]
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
        args["schedule"] = json!(id);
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

/// What the last card shows beside who asks and what a yes for good is for.
async fn shown(home: &Home) -> Vec<(String, String)> {
    let facts = home.cards().await.pop().unwrap().facts.into_iter();
    let facts = facts.map(|it| (it.label, it.value));
    facts
        .filter(|(label, _)| !["Asked by", "Always allows"].contains(&label.as_str()))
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
    let pieces = facts.into_iter().filter(|it| it.label == label);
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
    let args = |change: serde_json::Value| {
        let mut args = json!({
            "schedule": id, "title": "Mornings", "when": every_minute(), "starts": noting(),
        });
        let change = change.as_object().unwrap().clone();
        args.as_object_mut().unwrap().extend(change);
        args
    };
    // As it is already, nobody is asked, and nothing changes.
    let before = set(&home).await;
    let same = home.does(&turn, "schedule.set", args(json!({}))).await;
    assert_eq!(same.unwrap()["set"]["schedule"], json!(id));
    assert_eq!(set(&home).await, before);

    let fetches = json!({ "reagent": {
        "entry": "r:local.http", "function": "api#fetch", "input": { "url": "https://a.example/" },
    } });
    let was = [
        ("On", format!("{id}, starting a note in {thread}")),
        ("Changes", "Mornings".to_owned()),
        ("Starts now", format!("A note in {thread}")),
        ("Runs now", "* * * * * at UTC+00:00".to_owned()),
    ];
    let to_fetch = format!("{id}, starting r:local.http");
    let noted = format!("A note in {thread}");
    for (change, on, so) in [
        (
            json!({ "title": "Evenings" }),
            &was[0].1,
            [
                ("Called", "Evenings"),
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
                ("Called", "Mornings"),
                ("When", "0 8 * * 1-5 at UTC-03:30"),
                ("Starts", &noted),
                ("Says", "Good morning"),
            ]
            .to_vec(),
        ),
        (
            json!({ "starts": fetches }),
            &to_fetch,
            [
                ("Called", "Mornings"),
                ("When", "* * * * * at UTC+00:00"),
                ("Starts", "api#fetch of r:local.http"),
                ("With", r#"{"url":"https://a.example/"}"#),
            ]
            .to_vec(),
        ),
        (
            json!({ "paused": true }),
            &was[0].1,
            [
                ("Called", "Mornings"),
                ("When", "* * * * * at UTC+00:00"),
                ("Starts", &noted),
                ("Says", "Good morning"),
                ("Paused", "It starts nothing until it goes on"),
            ]
            .to_vec(),
        ),
    ] {
        let before = set(&home).await;
        let card = home
            .is_asked(&turn, "schedule.set", args(change.clone()))
            .await;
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
        let other = args(json!({ "title": "Another" }));
        let other = home.is_asked(&turn, "schedule.set", other).await;
        assert_ne!(other, card);
        home.does(&turn, "schedule.set", args(change.clone()))
            .await
            .unwrap();
        assert_ne!(set(&home).await, before, "{change}");
        home.does(&me, "schedule.set", args(json!({})))
            .await
            .unwrap();
        assert_eq!(set(&home).await, before);
        // Once its person set it otherwise, it is a change of something else.
        let again = home
            .is_asked(&turn, "schedule.set", args(change.clone()))
            .await;
        assert_ne!(again, card);
        home.says(again, Verdict::AllowOnce).await.unwrap();
        let theirs = args(json!({ "title": "Theirs" }));
        home.does(&me, "schedule.set", theirs).await.unwrap();
        let since = home.is_asked(&turn, "schedule.set", args(change)).await;
        assert_ne!(since, again);
        home.says(since, Verdict::Deny).await.unwrap();
        home.does(&me, "schedule.set", args(json!({})))
            .await
            .unwrap();
    }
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
    const SHAPE: &str = r#"{"fields":{"n":{"nullable":false,"type":"integer"}},"nullable":false,"required":["n"],"type":"object"}"#;
    let expected = [
        ("Called", "many, from r:local.http"),
        ("Shown as", "How many"),
        ("Starts", of),
        ("Every", "5 minutes"),
        ("With", "{}"),
        ("Holds to", SHAPE),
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
    let card = home.is_asked(&turn, "feed.set", counts("many", 1)).await;
    assert_eq!(set(&home).await, before);
    let expected = [
        ("Called", "many, from r:local.http"),
        ("Replaces", "How many"),
        ("Starts now", of),
        ("Shown as", "How many"),
        ("Starts", of),
        ("Every", "1 minutes"),
        ("With", "{}"),
        ("Holds to", SHAPE),
    ];
    assert_eq!(shown(&home).await, facts(&expected));
    home.says(card, Verdict::AllowAlways).await.unwrap();
    for minutes in [1, 2] {
        home.does(&turn, "feed.set", counts("many", minutes))
            .await
            .unwrap();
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
    home.is_asked(&turn, "feed.set", otherwise).await;
    let holds = ("Holds to", r#"{"max":9,"nullable":false,"type":"string"}"#);
    assert!(shown(&home).await.contains(&facts(&[holds])[0]));

    // A yes to one change is to a change of what there was.
    let home = shipped_home().await;
    let (turn, me) = (home.turn(home.sender), by_device(home.sender));
    home.does(&me, "feed.set", counts("many", 5)).await.unwrap();
    let card = home.is_asked(&turn, "feed.set", counts("many", 1)).await;
    home.says(card, Verdict::AllowOnce).await.unwrap();
    home.does(&me, "feed.set", counts("many", 10))
        .await
        .unwrap();
    let since = home.is_asked(&turn, "feed.set", counts("many", 1)).await;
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
    args["schedule"] = set;
    let note = json!({ "thread": ThreadId::mint(1, [2; 10]), "note": "Mine" });
    let at_eight = json!({ "cron": { "expression": "0 8 * * *", "zone": 0 } });
    for (what, now) in [
        ("title", json!("Mine")),
        ("starts", json!({ "thread": note })),
        ("when", at_eight),
    ] {
        args[what] = now;
        home.does(&me, "schedule.set", args.clone()).await.unwrap();
        assert_eq!(finds("schedule.list").await, told, "{what}");
    }
    // Whatever of it is said anew, and all of it at once.
    args["title"] = json!("All mine");
    args["starts"] = noting();
    args["when"] = every_minute();
    home.does(&me, "schedule.set", args).await.unwrap();
    assert_eq!(finds("schedule.list").await, told, "everything");
}

/// A turn that has a feed go on that its person had paused began what it does
/// from then on, though the feed is as it was.
#[tokio::test]
async fn a_feed_that_goes_on_is_from_what_the_turn_had_read_that_said_so() {
    let home = shipped_home().await;
    let (turn, me) = (home.turn(home.sender), by_device(home.sender));
    let own = ScopeId::Athanor(athanor_of(home.sender));
    let studio = ScopeId::Shared(SharedThreadId::mint(1, [7; 10]));
    let told = ScopeSet::from_iter([own, studio]);
    let args = counts("many", 5);
    let set = home.does(&me, "feed.set", args.clone()).await.unwrap();
    let id = StandingId::parse(set["set"]["feed"].as_str().unwrap()).unwrap();
    testing::stop(&home.opus.sanctum, id, false).await;
    home.turn_reads(home.sender, &told);
    let card = home.is_asked(&turn, "feed.set", args.clone()).await;
    home.says(card, Verdict::AllowOnce).await.unwrap();
    assert_eq!(home.does(&turn, "feed.set", args).await.unwrap(), set);
    let later = home.turn(home.sender);
    let listed = home.outcome(&later, "feed.list", json!({})).await.unwrap();
    assert_eq!(listed.read, told);
    let listed: serde_json::Value = serde_json::from_str(listed.get()).unwrap();
    assert_eq!(listed["feeds"]["feeds"][0]["state"], "active", "{listed}");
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
        "schedule": id, "title": "Evenings", "when": every_minute(), "starts": noting(),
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
        "schedule": id, "title": "Mornings", "when": every_minute(), "starts": noting(),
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

/// A card about a note names the thread it goes to by what its person calls it,
/// between quotes, and by its id: as it is set, set otherwise and ended. That is
/// there whole, however long it is spelled out.
#[tokio::test]
async fn a_card_about_a_note_says_which_thread_it_goes_to() {
    struct Calls([(ThreadId, String); 2]);
    impl crate::ports::RunReaders for Calls {
        fn waits(&self, _: &AthanorRead<'_, '_>, _: RunId) -> Result<bool, Refusal> {
            Ok(false)
        }
        fn called(
            &self,
            _: &AthanorRead<'_, '_>,
            thread: ThreadId,
        ) -> Result<Option<String>, Refusal> {
            if thread == ThreadId::mint(1, [4; 10]) {
                return Err(crate::rows::CORRUPT.into());
            }
            let known = self.0.iter().find(|(it, _)| *it == thread);
            Ok(known.map(|(_, called)| called.clone()))
        }
    }
    let mut home = shipped_home().await;
    let [garden, planes] = [6, 7].map(|n| ThreadId::mint(1, [n; 10]));
    let (longest, spelled) = longest(120);
    let known = [(garden, "The \"garden\"".to_owned()), (planes, longest)];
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
        let id = made.unwrap()["set"]["schedule"].clone();
        let mut other = set(gone, "Garden");
        other["schedule"] = id.clone();
        let facts = asks("schedule.set", other).await;
        assert_eq!(said(facts, "Starts now"), named);
        let facts = asks("schedule.delete", json!({ "schedule": id })).await;
        assert_eq!(said(facts, "Starts"), named);
    }
}

/// What starts by itself is on its card by all that it is called, however long
/// that is spelled out: as it is set, set otherwise and ended.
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
    asks("schedule.set", &args, &called, &["Called"]).await;
    let made = home.does(&me, "schedule.set", args.clone()).await.unwrap();
    args["schedule"] = made["set"]["schedule"].clone();
    args["paused"] = json!(true);
    asks("schedule.set", &args, &called, &["Changes", "Called"]).await;
    let ends = json!({ "schedule": args["schedule"] });
    asks("schedule.delete", &ends, &called, &["Called"]).await;

    let mut args = counts("many", 5);
    let (label, called) = longest(80);
    args["label"] = json!(label);
    asks("feed.set", &args, &called, &["Shown as"]).await;
    home.does(&me, "feed.set", args.clone()).await.unwrap();
    args["every_minutes"] = json!(1);
    asks("feed.set", &args, &called, &["Replaces", "Shown as"]).await;
    asks(
        "feed.delete",
        &json!({ "name": "many" }),
        &called,
        &["Called"],
    )
    .await;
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
