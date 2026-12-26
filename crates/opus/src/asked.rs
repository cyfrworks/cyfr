// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a turn's person is asked before an operation of Opus's does what the
//! turn asks for: each that its catalog file says so of, and what starts by
//! itself before it is ended.

use arca::{Lane, ReserveState, ScopedTx, Value};
use prima::digest::Digest;
use prima::op::TurnApproval;
use prima::{Catalog, RunId, StandingId, ThreadId};
use sanctum::Caller;
use sanctum::authority::StandingKind;
use sanctum::ops::system::Verdict;
use sanctum::testing::{athanor_of, by_device};
use serde_json::json;

use crate::files::home::{Home, live_home};
use crate::tables::{ADD_TOOL, ADD_TOOL_SERVER};
use crate::triggers::tests::{noting, places};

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
    let home = live_home().await;
    let turn = home.turn(home.sender);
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
    assert_eq!(asked.len(), 8, "{asked:?}");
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
