// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Tiles: what a turn puts in a thread, what whoever reads it does
//! with them, and what a canvas is told of all that
//! (`contracts/vectors/tiles_stream.json`).

use std::collections::{BTreeMap, BTreeSet};

use aqua::Crew;
use aqua::ops::tile::{Tile, TileAsks, TileStands};
use aqua::ops::{
    CrewSetArgs, ThreadHandlers, ThreadUpdate, TileAct, TileActAnswer, TileHandlers, TileList,
    TileListAnswer, TileOpenLink, TileOpenLinkAnswer, TilesChanges, TilesHandlers,
};
use arca::Lane;
use arca::testkit::{by_hand, read_by_hand};
use canvas::ops::{CanvasHandlers, CanvasRead, CanvasReadAnswer};
use opus::RunState;
use opus::testkit::Scripted;
use prima::json::{Document, write};
use prima::op::Projected;
use prima::task::BoxFuture;
use prima::{
    Catalog, Class, PersonId, Refusal, ScopeId, ScopeSet, SharedThreadId, StandingId, ThreadId,
    ThreadRef, TileId, TurnId,
};
use sanctum::testing::{self, AllowGate, Parts, athanor_of, people, person};
use sanctum::{Event, RawSubject, Source};
use serde_json::value::to_raw_value;
use serde_json::{Value, json};

use super::assistant::{admitted, read_by, workspace};
use super::pressed::draws;
use super::seed::{Place, Release};
use super::turns::{
    Home, Named, calls, ended, has_first, home, home_of, me, says, turns_of, until_it_waits,
};

const DAY_MS: u64 = 24 * 60 * 60 * 1_000;

/// Puts `tiles` in `thread` as a turn of `me`'s does that drew on `read`.
async fn puts_from(
    home: &Home,
    thread: impl Into<Named>,
    tiles: Value,
    read: ScopeSet,
) -> Result<Vec<(TileId, String, u64)>, String> {
    puts_by(home, None, (thread, tiles, read)).await
}

/// The same of a turn that `standing` began.
pub(super) async fn puts_by(
    home: &Home,
    standing: Option<StandingId>,
    (thread, tiles, read): (impl Into<Named>, Value, ScopeSet),
) -> Result<Vec<(TileId, String, u64)>, String> {
    puts_told(home, standing, (thread, tiles, read)).await.0
}

/// The same, and what the turn that is told of it has read by that.
async fn puts_told(
    home: &Home,
    standing: Option<StandingId>,
    (thread, tiles, read): (impl Into<Named>, Value, ScopeSet),
) -> (Result<Vec<(TileId, String, u64)>, String>, ScopeSet) {
    let (thread, args) = (thread.into().0, json!({ "tiles": tiles }).to_string());
    let by = (me(), TurnId::mint(1, [3; 10]), standing);
    let put = home
        .sanctum
        .store()
        .write(Lane::Normal, move |tx| match thread {
            ThreadRef::Own(_) => {
                let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(me())));
                aqua::testkit::put_tiles(&rows, thread, by, &args, &read)
            }
            ThreadRef::Shared(shared) => {
                let rows = tx.shared(&arca::testkit::seated(tx, shared, me()));
                aqua::testkit::put_tiles(&rows, thread, by, &args, &read)
            }
        });
    put.await.unwrap()
}

async fn puts(
    home: &Home,
    thread: impl Into<Named>,
    tiles: Value,
) -> Result<Vec<(TileId, String, u64)>, String> {
    puts_from(home, thread, tiles, ScopeSet::new()).await
}

/// The tiles of `thread` that `args` ask for, as `me` lists them.
pub(super) async fn list(home: &Home, thread: ThreadId, mut args: Value) -> Vec<Tile> {
    args["thread"] = json!(thread);
    let call = admitted::<TileList>(home, me(), "l", &args).await;
    let TileListAnswer::Tiles { tiles, next } =
        TileHandlers::list(&*home.aqua, call).await.unwrap();
    assert_eq!(next, None);
    tiles
}

/// The dismissal of `tile` as `me` reads it alone now: at its revision, with
/// what stands inside it.
async fn dismissal(home: &Home, thread: ThreadId, tile: TileId) -> Value {
    let shown = list(home, thread, json!({ "tile": tile })).await.remove(0);
    json!({ "dismiss": { "tile": tile, "seen": shown.revision, "holds": shown.holds } })
}

/// What `who` is answered when they do `acts` in `thread`.
pub(super) async fn acts(
    home: &Home,
    who: PersonId,
    thread: impl Into<Named>,
    acts: Value,
) -> Result<TileActAnswer, Class> {
    let args = json!({ "thread": thread.into().0, "acts": acts });
    let call = admitted::<TileAct>(home, who, "a", &args).await;
    let done: Result<_, Refusal> = TileHandlers::act(&*home.aqua, call).await;
    done.map_err(|why| why.class)
}

/// The revisions `acted` says its tiles are at.
fn revisions(acted: Result<TileActAnswer, Class>) -> Vec<u64> {
    match acted {
        Ok(TileActAnswer::Acted { tiles }) => tiles.iter().map(|it| it.revision).collect(),
        other => panic!("{other:?}"),
    }
}

/// What the home said in `thread`, in order.
async fn home_said(home: &Home, thread: ThreadId) -> Vec<String> {
    let read = home.read(me(), thread).await.into_iter();
    read.filter_map(|(_, it)| it.strip_prefix("home: ").map(str::to_owned))
        .collect()
}

#[tokio::test]
async fn a_turn_puts_tiles_and_changes_them_and_is_told_once_what_was_done_with_them() {
    let first = json!({ "tiles": [
        { "as": "move", "tile_kind": "group", "title": "Move the blog" },
        { "as": "write", "tile_kind": "task", "title": "Write the pages", "inside": "move" },
        { "tile_kind": "question", "title": "Where should it run?", "asks": "one",
          "choices": ["Netlify", "Fly"], "inside": "move", "after": ["write"] },
    ]});
    let script = Scripted::default()
        .then(ended(&calls("put_tiles", &first.to_string())))
        .then(ended(&says("Asked.")))
        .then(ended(&says("Fly it is.")));
    let home = home(script);
    let thread = home.say("k1", "Move my blog").await;
    home.carry().await;
    let read = home.read(me(), thread).await;
    let said: Vec<_> = read.iter().map(|(_, it)| it.as_str()).collect();
    let expected = [
        "person: Move my blog",
        "tile: group: Move the blog",
        "tile: task: Write the pages",
        "tile: question: Where should it run?",
        "aqua: Asked.",
        "Answered",
    ];
    assert_eq!(said, expected);
    // The brain is told each by its id, its name and its revision.
    let told = write(&home.runs.started()[1].input);
    for named in [
        r#"\"key\":\"T1\""#,
        r#"\"key\":\"T3\""#,
        r#"\"revision\":1"#,
    ] {
        assert!(told.contains(named), "{named}: {told}");
    }

    let tiles = list(&home, thread, json!({})).await;
    let [group, task, question] = &tiles[..] else {
        panic!("{tiles:?}")
    };
    assert_eq!(
        (task.inside, question.inside),
        (Some(group.tile), Some(group.tile))
    );
    assert_eq!(question.after, [task.tile]);
    assert!(question.waits && question.asks == TileAsks::One && !task.waits);
    // All that is done at once is said once, and answered by one turn.
    let which = asked(&home, thread, question.tile).await;
    // Whoever lists a tile reads the question an answer names, and none of a
    // tile that asks nothing.
    assert_eq!(
        (question.question.as_deref(), &task.question),
        (Some(which.as_str()), &None)
    );
    // And whose Aqua put it there.
    assert_eq!(question.by, me());
    let done = json!([
        { "answer": { "tile": question.tile, "question": which, "picked": [1], "words": "It is \"ours\"" } },
        { "change": { "tile": task.tile, "set": { "title": "Write four pages" }, "base": 1 } },
        { "dismiss": { "tile": group.tile, "seen": group.revision, "holds": group.holds } },
    ]);
    assert_eq!(revisions(acts(&home, me(), thread, done).await), [2, 2, 2]);
    home.carry().await;
    let lines = [
        r#"Answered T3 "Where should it run?": "Fly", "It is \"ours\"""#,
        r#"Changed T2 at revision 2 to title "Write four pages""#,
        r#"Dismissed T1 "Move the blog""#,
    ];
    assert_eq!(home_said(&home, thread).await, [lines.join("\n")]);
    assert_eq!(turns_of(&home, thread).await.len(), 2);
    // What is inside what was dismissed is dropped with it.
    assert!(list(&home, thread, json!({})).await.is_empty());
    let closed = list(&home, thread, json!({ "closed": true })).await;
    assert!(closed.iter().all(|it| it.stands == TileStands::Dropped) && closed.len() == 3);
    assert_eq!(closed[2].answer.as_ref().unwrap().picked, ["Fly"]);
}

/// Which question `tile` asks now, as a canvas is told it.
async fn asked(home: &Home, thread: impl Into<Named>, tile: TileId) -> String {
    let (picture, _) = picture(&mut changes(home, thread.into().0).await).await;
    let of = picture
        .iter()
        .find(|it| it["id"] == tile.to_string())
        .unwrap();
    of["question"].as_str().unwrap().to_owned()
}

#[tokio::test]
async fn tiles_are_put_whole_or_not_at_all() {
    let home = home(Scripted::default());
    let (thread, other) = (home.say("k1", "Hi").await, workspace(&home).await);
    let known = puts(
        &home,
        thread,
        json!([{ "tile_kind": "note", "title": "A" }]),
    )
    .await;
    let (a, key, revision) = known.unwrap().remove(0);
    assert_eq!((key.as_str(), revision), ("T1", 1));
    let elsewhere = puts(
        &home,
        other,
        json!([{ "tile_kind": "group", "title": "B" }]),
    )
    .await;
    let elsewhere = elsewhere.unwrap()[0].0;
    let new = json!({ "tile_kind": "note", "title": "New" });
    let inside = |of: &str| json!({ "as": "x", "tile_kind": "note", "title": "X", "inside": of });
    let id = a.to_string();
    for (tiles, why) in [
        // Somebody changed it since it was read, or it is another's.
        (
            json!([new, { "tile": a, "base": 7, "title": "Z" }]),
            "1: stale at 1",
        ),
        (
            json!([new, { "tile": elsewhere, "base": 1, "title": "Z" }]),
            "1: tile_not_found",
        ),
        (json!([new, inside(&elsewhere.to_string())]), "1: tile_link"),
        // Around in a circle, among new ones and with one there is.
        (
            json!([{ "as": "y", "tile_kind": "note", "title": "Y", "inside": "x" }, inside("y")]),
            "0: tile_loops",
        ),
        (
            json!([inside(&id), { "tile": a, "base": 1, "inside": "x" }]),
            "0: tile_loops",
        ),
        (
            json!([new, { "tile": a, "base": 1, "inside": a }]),
            "1: tile_loops",
        ),
        (
            json!([new, { "tile": a, "base": 1, "after": [a] }]),
            "1: tile_link",
        ),
        // It asks nothing, so nothing is picked.
        (
            json!([new, { "tile": a, "base": 1, "choices": ["a"] }]),
            "1: tile_choices",
        ),
        (
            json!([new, { "tile": a, "base": 1, "asks": "one" }]),
            "1: tile_choices",
        ),
    ] {
        assert_eq!(
            puts(&home, thread, tiles.clone()).await.unwrap_err(),
            why,
            "{tiles}"
        );
        let there = list(&home, thread, json!({})).await;
        let there: Vec<_> = there
            .iter()
            .map(|it| (it.title.as_str(), it.revision))
            .collect();
        assert_eq!(there, [("A", 1)], "{tiles}");
    }
    // Once its person dismissed it, it is theirs to have done so.
    let gone = json!([dismissal(&home, thread, a).await]);
    revisions(acts(&home, me(), thread, gone).await);
    for tiles in [
        json!([{ "tile": a, "base": 2, "title": "Z" }]),
        json!([inside(&id)]),
    ] {
        let refused = puts(&home, thread, tiles).await.unwrap_err();
        assert_eq!(refused, "0: tile_dismissed");
    }
}

#[tokio::test]
async fn acts_are_done_together_on_tiles_and_questions_as_they_were_seen() {
    let home = home(Scripted::default());
    let thread = home.say("k1", "Hi").await;
    let tiles = json!([
        { "tile_kind": "question", "title": "Tea?", "asks": "one", "choices": ["Yes", "No"] },
        { "tile_kind": "question", "title": "Which?", "asks": "many", "choices": ["Mint", "Oolong"] },
        { "tile_kind": "question", "title": "When?", "asks": "words" },
        { "tile_kind": "task", "title": "Boil water", "mark": "done" },
        { "tile_kind": "note", "title": "Cups" },
    ]);
    let put = puts(&home, thread, tiles).await.unwrap();
    let [tea, which, when, water, cups] = [0, 1, 2, 3, 4].map(|at: usize| put[at].0);
    let [tea_asks, which_asks, when_asks] = [
        asked(&home, thread, tea).await,
        asked(&home, thread, which).await,
        asked(&home, thread, when).await,
    ];
    let answers = |tile: TileId, question: &str, answer: Value| {
        let mut of = json!({ "tile": tile, "question": question });
        for (name, value) in answer.as_object().unwrap() {
            of[name] = value.clone();
        }
        json!({ "answer": of })
    };
    // Nothing stands inside any of them.
    let nothing = list(&home, thread, json!({ "tile": cups }))
        .await
        .remove(0)
        .holds;
    let drops = |tile: TileId| json!({ "dismiss": { "tile": tile, "seen": 1, "holds": nothing } });
    let titles = |tile: TileId, base: u64| json!({ "change": { "tile": tile, "set": { "title": "Mugs" }, "base": base } });
    // What was seen is another by now, and so nothing is done.
    for (acts_, at) in [
        (json!([drops(tea), titles(cups, 3)]), 1),
        (
            json!([
                drops(tea),
                drops(which),
                answers(when, &tea_asks, json!({ "words": "Now" }))
            ]),
            2,
        ),
        (
            json!([
                answers(cups, &tea_asks, json!({ "words": "Now" })),
                drops(tea)
            ]),
            0,
        ),
    ] {
        let stale = acts(&home, me(), thread, acts_.clone()).await.unwrap();
        let TileActAnswer::Refused {
            at: of, revision, ..
        } = stale
        else {
            panic!("{acts_}")
        };
        assert_eq!((of, revision), (at, 1), "{acts_}");
    }
    let refused = [
        // What is closed stays so.
        (json!([drops(tea), drops(water)]), Class::Conflict),
        (json!([drops(tea), titles(water, 1)]), Class::Conflict),
        (
            json!([drops(tea), drops(TileId::mint(1, [9; 10]))]),
            Class::NotFound,
        ),
        (json!([drops(tea), titles(tea, 1)]), Class::InvalidArgument),
        (
            json!([drops(tea), { "change": { "tile": cups, "set": {}, "base": 1 } }]),
            Class::InvalidArgument,
        ),
        (
            json!([{ "change": { "tile": cups, "set": { "params": "null" }, "base": 1 } }]),
            Class::InvalidArgument,
        ),
        (
            json!([{ "change": { "tile": cups, "set": { "title": "a\nb" }, "base": 1 } }]),
            Class::InvalidArgument,
        ),
        (
            json!([answers(tea, &tea_asks, json!({ "picked": [0, 1] }))]),
            Class::InvalidArgument,
        ),
        (
            json!([answers(tea, &tea_asks, json!({ "picked": [2] }))]),
            Class::InvalidArgument,
        ),
        (
            json!([answers(which, &which_asks, json!({ "picked": [1, 1] }))]),
            Class::InvalidArgument,
        ),
        (
            json!([answers(when, &when_asks, json!({ "picked": [0] }))]),
            Class::InvalidArgument,
        ),
        (
            json!([answers(when, &when_asks, json!({ "words": " " }))]),
            Class::InvalidArgument,
        ),
    ];
    for (acts_, class) in refused {
        assert_eq!(
            acts(&home, me(), thread, acts_.clone()).await.unwrap_err(),
            class,
            "{acts_}"
        );
    }
    assert!(home_said(&home, thread).await.is_empty());
    let all = list(&home, thread, json!({})).await;
    assert!(
        all.len() == 4 && all.iter().all(|it| it.revision == 1),
        "{all:?}"
    );

    // A question is answered once, and anew once it is another.
    let answer = json!([answers(tea, &tea_asks, json!({ "picked": [0] }))]);
    assert_eq!(
        revisions(acts(&home, me(), thread, answer.clone()).await),
        [2]
    );
    assert_eq!(
        acts(&home, me(), thread, answer.clone()).await.unwrap_err(),
        Class::Conflict
    );
    let kept = puts(
        &home,
        thread,
        json!([{ "tile": tea, "base": 2, "mark": "open" }]),
    )
    .await;
    assert_eq!(kept.unwrap()[0].2, 3);
    let of_tea = list(&home, thread, json!({ "tile": tea })).await.remove(0);
    assert!(of_tea.answer.is_some() && !of_tea.waits);
    let again = json!([{ "change": { "tile": tea, "set": { "text": "Or coffee" }, "base": 3 } }]);
    assert_eq!(revisions(acts(&home, me(), thread, again).await), [4]);
    // A tile is dismissed as it was shown, and not once it is another.
    let late = json!([{ "dismiss": { "tile": tea, "seen": 3, "holds": nothing } }]);
    let stale = acts(&home, me(), thread, late).await.unwrap();
    assert!(matches!(stale, TileActAnswer::Refused { revision: 4, .. }));
    let of_tea = list(&home, thread, json!({ "tile": tea })).await.remove(0);
    assert!(of_tea.answer.is_none() && of_tea.waits);
    let stale = acts(&home, me(), thread, answer).await.unwrap();
    assert!(matches!(stale, TileActAnswer::Refused { revision: 4, .. }));
    // Nobody else acts in a thread that is not theirs.
    let stranger = people().seated[1];
    let refused = acts(&home, stranger, thread, json!([drops(cups)])).await;
    assert_eq!(refused.unwrap_err(), Class::NotFound);
}

#[tokio::test]
async fn what_only_a_page_keeps_on_a_tile_is_told_to_nobody() {
    let home = home(Scripted::default());
    let thread = workspace(&home).await;
    let put = puts(
        &home,
        thread,
        json!([{ "tile_kind": "task", "title": "A" }]),
    )
    .await;
    let tile = put.unwrap()[0].0;
    let set = |params: &str, base: u64| json!([{ "change": { "tile": tile, "set": { "params": params }, "base": base } }]);
    let kept = acts(
        &home,
        me(),
        thread,
        set(r#"{"column":"doing","n":1.50}"#, 1),
    )
    .await;
    assert_eq!(revisions(kept), [2]);
    let listed = list(&home, thread, json!({})).await.remove(0);
    let kept: Value = serde_json::from_str(listed.params.as_deref().unwrap()).unwrap();
    assert_eq!(kept, json!({ "column": "doing", "n": 1.5 }));
    // Nothing is left of an empty one.
    assert_eq!(
        revisions(acts(&home, me(), thread, set("{}", 2)).await),
        [3]
    );
    assert_eq!(list(&home, thread, json!({})).await[0].params, None);
    assert!(home_said(&home, thread).await.is_empty());
    assert!(turns_of(&home, thread).await.is_empty() && home.begun().is_none());
}

/// What a turn reads of a tile it has read all of, wherever it was written
/// from, and in a shared thread the thread as well.
#[tokio::test]
async fn whoever_lists_tiles_has_read_what_they_were_written_from() {
    let lent = ScopeId::Athanor(athanor_of(people().seated[1]));
    let home = home(Scripted::default());
    let (thread, shared) = (home.say("k1", "Hi").await, people().thread);
    let from = ScopeSet::from_iter([lent]);
    let tiles = json!([{ "tile_kind": "note", "title": "A" }]);
    let own = puts_from(&home, thread, tiles.clone(), from.clone());
    let own = own.await.unwrap()[0].0;
    puts_from(&home, shared, tiles, from).await.unwrap();
    for (of, reads) in [
        (
            json!({ "thread": thread }),
            vec![lent, ScopeId::Athanor(athanor_of(me()))],
        ),
        (
            json!({ "thread": shared }),
            vec![lent, ScopeId::Shared(shared)],
        ),
        // Of one that it goes by it is told that it is there, and of a thread
        // that no such tile is in it.
        (json!({ "thread": thread, "inside": own }), vec![lent]),
        (json!({ "thread": thread, "after": own }), vec![lent]),
    ] {
        let caller = person(me());
        let answered = home.sanctum.gate().answer::<TileList>(
            &caller,
            super::turns::raw(&of, "l"),
            |call| {
                let aqua = home.aqua.clone();
                Box::pin(async move { TileHandlers::list(&*aqua, call).await })
            },
            |_| unreachable!("a list is no keyed call"),
        );
        let read = answered.await.unwrap().read;
        for scope in reads {
            assert!(read.contains(&scope), "{of}: {read:?}");
        }
    }
    let none = json!({ "thread": shared, "inside": own });
    let caller = person(me());
    let refused = home.sanctum.gate().answer::<TileList>(
        &caller,
        super::turns::raw(&none, "n"),
        |call| {
            let aqua = home.aqua.clone();
            Box::pin(async move { TileHandlers::list(&*aqua, call).await })
        },
        |_| unreachable!("a list is no keyed call"),
    );
    let refused = refused.await.map(drop).unwrap_err();
    assert!(refused.read().contains(&ScopeId::Shared(shared)));
}

/// Whatever putting tiles comes to says something of the thread, and of each tile
/// that was named or that one is inside of: whoever is told has read what those
/// were written from, whether it was done, refused or stale.
#[tokio::test]
async fn whoever_puts_tiles_has_read_what_those_it_names_were_written_from() {
    let lent = ScopeId::Athanor(athanor_of(people().seated[1]));
    let own = ScopeId::Athanor(athanor_of(me()));
    let home = home(Scripted::default());
    let (thread, shared) = (home.say("k1", "Hi").await, people().thread);
    let note = json!([{ "tile_kind": "note", "title": "A" }]);
    let from = || ScopeSet::from_iter([lent]);
    let a = puts_from(&home, thread, note.clone(), from())
        .await
        .unwrap()[0]
        .0;
    let puts = async |thread: ThreadRef, tiles: Value| {
        puts_told(&home, None, (thread, tiles, ScopeSet::new())).await
    };
    let new = |named: &str, inside: Value| json!({ "as": named, "tile_kind": "note", "title": "New", "inside": inside });
    let here = ThreadRef::Own(thread);
    let both = ScopeSet::from_iter([own, lent]);
    let (put, read) = puts(here, note.clone()).await;
    assert!(put.is_ok());
    assert_eq!(read, ScopeSet::from_iter([own]));
    for (tiles, came) in [
        (
            json!([{ "tile": a, "base": 7, "title": "Z" }]),
            Err("0: stale at 1"),
        ),
        (json!([{ "tile": a, "base": 1, "title": "Z" }]), Ok(())),
        (json!([new("x", json!(a))]), Ok(())),
        (
            json!([{ "tile": a, "base": 2, "inside": a }]),
            Err("0: tile_loops"),
        ),
    ] {
        let (put, read) = puts(here, tiles.clone()).await;
        assert_eq!(put.map(drop), came.map_err(ToOwned::to_owned), "{tiles}");
        assert_eq!(read, both, "{tiles}");
    }
    // One that is new is between them.
    let gone = json!([dismissal(&home, thread, a).await]);
    revisions(acts(&home, me(), thread, gone).await);
    let chain = json!([new("x", json!("y")), new("y", json!(a))]);
    let (put, read) = puts(here, chain).await;
    assert_eq!(put.unwrap_err(), "0: tile_dismissed");
    assert_eq!(read, both);

    // In a shared thread, that there is no such tile is said of that.
    let unknown = json!([{ "tile": a, "base": 1, "title": "Z" }]);
    let (put, read) = puts(ThreadRef::Shared(shared), unknown).await;
    assert_eq!(put.unwrap_err(), "0: tile_not_found");
    assert_eq!(read, ScopeSet::from_iter([ScopeId::Shared(shared)]));
}

/// A page says that there is more: whoever is told that has read what the next
/// tile was written from.
#[tokio::test]
async fn whoever_is_told_that_there_are_more_tiles_has_read_what_the_next_is_from() {
    let lent = ScopeId::Athanor(athanor_of(people().seated[1]));
    let home = home(Scripted::default());
    let thread = home.say("k1", "Hi").await;
    let long = json!({ "tile_kind": "note", "title": "A", "text": "x".repeat(4_000) });
    let own = vec![long.clone(); 7];
    puts(&home, thread, json!(own)).await.unwrap();
    let list = async |key: &str| {
        let caller = person(me());
        let args = super::turns::raw(&json!({ "thread": thread }), key);
        let answered = home.sanctum.gate().answer::<TileList>(
            &caller,
            args,
            |call| {
                let aqua = home.aqua.clone();
                Box::pin(async move { TileHandlers::list(&*aqua, call).await })
            },
            |_| unreachable!("a list is no keyed call"),
        );
        let answered = answered.await.unwrap();
        let answer: Value = serde_json::from_str(answered.answer.get()).unwrap();
        (answer["tiles"]["next"].is_string(), answered.read)
    };
    // As many as one page has are from nowhere, and the one behind them is not.
    let (mut more, mut read) = list("a").await;
    assert!(!read.contains(&lent));
    if !more {
        let one = json!([long]);
        puts_from(&home, thread, one, ScopeSet::from_iter([lent]))
            .await
            .unwrap();
        (more, read) = list("b").await;
        assert!(more && read.contains(&lent), "{read:?}");
    }
}

#[tokio::test]
async fn a_turn_lists_the_tiles_of_its_own_thread_and_says_which_otherwise() {
    let lent = ScopeId::Athanor(athanor_of(people().seated[1]));
    let script = Scripted::default()
        .then(ended(&calls("tile-list", "{}")))
        .then(Ok(RunState::Running));
    let home = home(script);
    let thread = workspace(&home).await;
    let tiles = json!([{ "tile_kind": "note", "title": "Lent" }]);
    puts_from(&home, thread, tiles, ScopeSet::from_iter([lent]))
        .await
        .unwrap();
    home.answers_itself();
    let asks = json!({ "body": "What is there?", "thread": thread });
    home.send(&person(me()), "k1", asks).await.unwrap();
    // It goes on: what a turn has read is asked of one that does.
    let mut turn = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut turn).await, None);
    assert!(write(&home.runs.started()[1].input).contains("Lent"));
    let turn = *turns_of(&home, thread).await.last().unwrap();
    assert!(read_by(&home, turn).await.unwrap().contains(&lent));
    // A person says whose tiles they mean.
    let call = admitted::<TileList>(&home, me(), "l", &json!({})).await;
    let refused = TileHandlers::list(&*home.aqua, call).await.unwrap_err();
    assert_eq!(refused.class, Class::InvalidArgument);
}

#[tokio::test]
async fn long_lists_are_read_in_pages() {
    let home = home(Scripted::default());
    let thread = home.say("k1", "Hi").await;
    let long = "x".repeat(4_000);
    let tiles: Vec<_> = (0..20)
        .map(|n| json!({ "tile_kind": "note", "title": format!("{n}"), "text": long }))
        .collect();
    puts(&home, thread, json!(tiles)).await.unwrap();
    let (mut titles, mut args) = (Vec::new(), json!({ "thread": thread }));
    loop {
        let call = admitted::<TileList>(&home, me(), "l", &args).await;
        let TileListAnswer::Tiles { tiles, next } =
            TileHandlers::list(&*home.aqua, call).await.unwrap();
        assert!((1..=7).contains(&tiles.len()), "{}", tiles.len());
        titles.extend(tiles.into_iter().map(|it| it.title));
        match next {
            Some(next) => args["after"] = json!(next),
            None => break,
        }
    }
    let all: Vec<_> = (0..20).map(|n| n.to_string()).collect();
    assert_eq!(titles, all);
}

#[tokio::test]
async fn a_link_is_opened_where_the_tile_holds_it_now() {
    let home = home(Scripted::default());
    let thread = home.say("k1", "Hi").await;
    let text = "See (https://a.example/x), or xhttps://b.example.";
    let tiles = json!([{ "tile_kind": "note", "title": "A", "text": text }]);
    let tile = puts(&home, thread, tiles).await.unwrap()[0].0;
    let opens = async |who: PersonId, revision: u64, url: &str| {
        let args = json!({ "thread": thread, "tile": tile, "revision": revision, "url": url });
        let call = admitted::<TileOpenLink>(&home, who, "o", &args).await;
        let opened = TileHandlers::open_link(&*home.aqua, call).await;
        opened.map(|it| match it {
            TileOpenLinkAnswer::Found {} => "found".to_owned(),
            TileOpenLinkAnswer::Refused { reason } => format!("{reason:?}"),
        })
    };
    let link = "https://a.example/x";
    assert_eq!(opens(me(), 1, link).await.unwrap(), "found");
    // Exactly as it is spelt, and no part of another word.
    for other in [
        "https://a.example",
        "https://a.example/x)",
        "https://b.example",
    ] {
        assert_eq!(opens(me(), 1, other).await.unwrap(), "NoLink", "{other}");
    }
    assert_eq!(opens(me(), 2, link).await.unwrap(), "Stale");
    let moves = json!([{ "tile": tile, "base": 1, "text": "Nothing." }]);
    puts(&home, thread, moves).await.unwrap();
    assert_eq!(opens(me(), 1, link).await.unwrap(), "Stale");
    assert_eq!(opens(me(), 2, link).await.unwrap(), "NoLink");
    let refused = opens(people().seated[1], 2, link).await.unwrap_err();
    assert_eq!(refused.class, Class::NotFound);
}

/// Whatever a page of tiles holds, a turn is told all of it, and where to go
/// on.
#[tokio::test]
async fn a_page_of_tiles_fits_what_a_turn_is_told() {
    let home = home(Scripted::default());
    let thread = home.say("k1", "Hi").await;
    // Most of each is its choices, and what is written of its parameters
    // twice over.
    let choices: Vec<_> = (0..8).map(|n| format!("{n}{}", "\"".repeat(99))).collect();
    let params = json!({ "a": "\"".repeat(1_500) });
    let tile = |n: usize| {
        json!({ "tile_kind": "question", "title": format!("{n}"), "asks": "one",
            "choices": choices, "params": params })
    };
    let tiles: Vec<_> = (0..20).map(tile).collect();
    puts(&home, thread, json!(tiles)).await.unwrap();
    let (mut titles, mut args) = (Vec::new(), json!({ "thread": thread }));
    loop {
        let (tiles, next) = told_page(&home, &args).await;
        assert!(tiles.len() > 1 || next.is_none(), "{}", tiles.len());
        titles.extend(tiles.into_iter().map(|it| it.title));
        match next {
            Some(next) => args["after"] = json!(next),
            None => break,
        }
    }
    assert_eq!(titles, (0..20).map(|n| n.to_string()).collect::<Vec<_>>());
}

/// What a turn is told of an answer of `tile.list`, which is all of it.
async fn told_page(home: &Home, args: &Value) -> (Vec<Tile>, Option<TileId>) {
    let call = admitted::<TileList>(home, me(), "l", args).await;
    let answer = TileHandlers::list(&*home.aqua, call).await.unwrap();
    let written = serde_json::to_string(&answer).unwrap();
    let told = aqua_core::ToolOutcome::of(prima::json::read(written.as_bytes()).unwrap());
    let aqua_core::ToolOutcome::Done(told) = told else {
        panic!("{told:?}")
    };
    let told = write(told.value());
    assert!(
        told.len() <= prima::answer::MAX_RESULT_BYTES,
        "{}",
        told.len()
    );
    // One that was cut as text would be no such answer.
    let TileListAnswer::Tiles { tiles, next } = serde_json::from_str(&told).unwrap();
    (tiles, next)
}

/// One tile may be more than a turn is told at once. Its words end early then,
/// which it says, and what comes after it is reached all the same.
#[tokio::test]
async fn a_tile_too_long_to_tell_is_cut_and_the_next_one_is_reached() {
    let home = home(Scripted::default());
    let thread = home.say("k1", "Hi").await;
    let wave = "\u{1f30a}".repeat(4_096);
    // Written as six bytes each, beside the most of all else a tile holds.
    let bell = "\u{7}".repeat(4_096);
    let choices: Vec<_> = (0..8)
        .map(|n| format!("{n}{}", "\u{1f30a}".repeat(99)))
        .collect();
    let params = json!("\"".repeat(2_047));
    for (text, words, tile) in [
        (&wave, Some(&wave), json!({ "asks": "words" })),
        (
            &bell,
            Some(&bell),
            json!({ "asks": "many", "choices": choices, "params": params }),
        ),
        (&bell, None, json!({ "params": params })),
    ] {
        let mut long = tile;
        long["tile_kind"] = json!("question");
        long["title"] = json!("\u{1f30a}".repeat(120));
        long["text"] = json!(text);
        let short = json!({ "tile_kind": "note", "title": "Whole", "text": "All of it." });
        let put = puts(&home, thread, json!([long, short])).await.unwrap();
        let (long, last) = (put[0].0, put[1].0);
        // A person who reads the one tile reads all of it, whatever a turn
        // is told of it.
        let of = list(&home, thread, json!({ "tile": long })).await.remove(0);
        assert_eq!((&of.text, of.cut), (text, None));
        if let Some(words) = words {
            let picked: Vec<_> = (0..of.choices.map_or(0, |it| it.len())).collect();
            let answer = json!([{ "answer": {
                "tile": long, "question": asked(&home, thread, long).await,
                "picked": picked, "words": words,
            } }]);
            revisions(acts(&home, me(), thread, answer).await);
        }

        let mut args = json!({ "thread": thread });
        let (tiles, next) = told_page(&home, &args).await;
        let [first] = &tiles[..] else {
            panic!("{} tiles", tiles.len())
        };
        let expected = (long, Some(true), Some(long));
        assert_eq!((first.tile, first.cut, next), expected);
        // Each is a beginning of what is there, and as much as fits is told.
        let told = first.answer.as_ref().map_or("", |it| it.words.as_str());
        assert!(text.starts_with(&first.text) && !first.text.is_empty());
        assert!(words.is_none_or(|it| it.starts_with(told) && !told.is_empty()));
        let whole = serde_json::to_string(first).unwrap().len();
        assert!(whole > prima::answer::MAX_RESULT_BYTES - 1_100, "{whole}");

        args["after"] = json!(next);
        let (tiles, next) = told_page(&home, &args).await;
        let [second] = &tiles[..] else {
            panic!("{} tiles", tiles.len())
        };
        assert_eq!((second.tile, second.cut, next), (last, None, None));
        assert_eq!(second.text, "All of it.");
        let gone = json!([
            dismissal(&home, thread, long).await,
            dismissal(&home, thread, last).await,
        ]);
        revisions(acts(&home, me(), thread, gone).await);
    }
}

/// A dismissal drops what is inside a tile with it, so it names what stood
/// there when the tile was shown: a tile that came in since is not dropped
/// unseen.
#[tokio::test]
async fn a_dismissal_drops_nothing_that_came_into_the_tile_after_it_was_shown() {
    let home = home(Scripted::default());
    let thread = home.say("k1", "Hi").await;
    let tiles = json!([{ "tile_kind": "group", "title": "Move" }]);
    let group = puts(&home, thread, tiles).await.unwrap()[0].0;
    let shown = dismissal(&home, thread, group).await;
    let child = json!([{ "tile_kind": "task", "title": "Pack", "inside": group }]);
    puts(&home, thread, child).await.unwrap();
    // The group itself is at the revision it was shown at.
    let stale = acts(&home, me(), thread, json!([shown])).await.unwrap();
    assert!(matches!(stale, TileActAnswer::Refused { revision: 1, .. }));
    assert_eq!(list(&home, thread, json!({})).await.len(), 2);
    let now = json!([dismissal(&home, thread, group).await]);
    assert_eq!(revisions(acts(&home, me(), thread, now).await), [2]);
    assert!(list(&home, thread, json!({})).await.is_empty());
}

/// Whoever is to dismiss a tile reads first what goes with it: all inside it,
/// however deep, that is open or done, and nothing that is dropped already or
/// is beside it.
#[tokio::test]
async fn what_a_dismissal_drops_with_a_tile_is_listed_before_it() {
    let home = home(Scripted::default());
    let thread = home.say("k1", "Hi").await;
    let tiles = json!([
        { "as": "move", "tile_kind": "group", "title": "Move" },
        { "as": "pack", "tile_kind": "group", "title": "Pack", "inside": "move" },
        { "tile_kind": "task", "title": "Books", "inside": "pack", "mark": "done" },
        { "tile_kind": "task", "title": "Lamps", "inside": "pack", "mark": "dropped" },
        { "tile_kind": "task", "title": "Tea" },
    ]);
    let put = puts(&home, thread, tiles).await.unwrap();
    let (group, tea) = (put[0].0, put[4].0);
    let inside = async |of: TileId| {
        let listed = list(&home, thread, json!({ "inside": of })).await;
        listed.into_iter().map(|it| it.title).collect::<Vec<_>>()
    };
    assert_eq!(inside(group).await, ["Pack", "Books"]);
    assert!(inside(tea).await.is_empty());
    let gone = json!([dismissal(&home, thread, group).await]);
    revisions(acts(&home, me(), thread, gone).await);
    assert!(inside(group).await.is_empty());
    // A tile that is not in the thread has nothing inside it to read.
    let args = json!({ "thread": thread, "inside": TileId::mint(1, [9; 10]) });
    let call = admitted::<TileList>(&home, me(), "l", &args).await;
    let refused = TileHandlers::list(&*home.aqua, call).await.unwrap_err();
    assert_eq!(refused.class, Class::NotFound);
}

/// What an entry leaves out of a tile stays, and an empty `inside` takes it
/// out of the one it was in.
#[tokio::test]
async fn a_tile_is_taken_out_of_its_group_by_an_empty_inside_and_by_nothing_else() {
    let home = home(Scripted::default());
    let thread = home.say("k1", "Hi").await;
    let tiles = json!([
        { "as": "move", "tile_kind": "group", "title": "Move" },
        { "tile_kind": "task", "title": "Pack", "inside": "move" },
    ]);
    let put = puts(&home, thread, tiles).await.unwrap();
    let (group, task) = (put[0].0, put[1].0);
    let inside = async || {
        let of = list(&home, thread, json!({ "tile": task })).await;
        of[0].inside
    };
    assert_eq!(inside().await, Some(group));
    let edits = json!([{ "tile": task, "base": 1, "title": "Pack the books" }]);
    puts(&home, thread, edits).await.unwrap();
    assert_eq!(inside().await, Some(group));
    let edits = json!([{ "tile": task, "base": 2, "inside": "" }]);
    puts(&home, thread, edits).await.unwrap();
    assert_eq!(inside().await, None);
    // What becomes of the group is nothing to it any more.
    let gone = json!([dismissal(&home, thread, group).await]);
    revisions(acts(&home, me(), thread, gone).await);
    let open = list(&home, thread, json!({})).await;
    assert_eq!(open.iter().map(|it| it.tile).collect::<Vec<_>>(), [task]);
}

type Changes = Source<Event<Projected<Document>>>;

async fn changes(home: &Home, thread: ThreadRef) -> Changes {
    let subject = json!({ "thread": thread });
    let subject = RawSubject(to_raw_value(&subject).unwrap().into());
    let caller = person(me());
    let grant = home.sanctum.gate().open::<TilesChanges>(&caller, subject);
    TilesHandlers::changes(&*home.aqua, grant.await.unwrap(), None)
        .await
        .unwrap()
}

/// Whoever comes back is drawn it all anew, whatever they had.
#[tokio::test]
async fn a_canvas_that_comes_back_is_drawn_anew_past_its_place() {
    let home = home(Scripted::default());
    let thread = workspace(&home).await;
    let subject = to_raw_value(&json!({ "thread": thread })).unwrap();
    let gate = home.sanctum.gate();
    let caller = person(me());
    let grant = gate.open::<TilesChanges>(&caller, RawSubject(subject.into()));
    let after = Some(prima::Seq(40));
    let changes = TilesHandlers::changes(&*home.aqua, grant.await.unwrap(), after);
    let mut changes = changes.await.unwrap();
    let first = changes.next().await.unwrap();
    assert_eq!((first.seq.0, first.data), (41, Projected::Resync {}));
    assert!(matches!(
        changes.next().await.unwrap().data,
        Projected::Item { refresh: true, .. }
    ));
    let last = changes.next().await.unwrap();
    assert!(last.seq.0 == 43 && matches!(last.data, Projected::Snapshot { .. }));
}

/// Everything `changes` has to say by now: each item, and whether it is of a
/// picture; and the other things that were said, in a word, where they were.
async fn told(changes: &mut Changes) -> Vec<Result<(bool, Value), String>> {
    let mut told = Vec::new();
    loop {
        let mut next: BoxFuture<'_, _> = Box::pin(changes.next());
        let Some(event) = until_it_waits(&mut next).await else {
            return told;
        };
        told.push(match event.unwrap().data {
            Projected::Item { refresh, data } => {
                Ok((refresh, serde_json::from_str(&write(data.value())).unwrap()))
            }
            Projected::Snapshot { .. } => Err("snapshot".to_owned()),
            Projected::Resync {} => Err("resync".to_owned()),
        });
    }
}

/// The one picture `changes` begins with, and what comes before it.
async fn picture(changes: &mut Changes) -> (Vec<Value>, Vec<String>) {
    let (mut items, mut before) = (Vec::new(), Vec::new());
    let told = told(changes).await;
    let last = told.len() - 1;
    for (at, said) in told.into_iter().enumerate() {
        match said {
            Ok((true, item)) => items.push(item),
            Ok((false, item)) => before.push(item["kind"].as_str().unwrap().to_owned()),
            Err(said) if at == last => assert_eq!(said, "snapshot"),
            Err(said) => before.push(said),
        }
    }
    (items, before)
}

/// The picture of `thread` after a change `changes` has said of it: by a
/// `reset` and no more, after which whoever reads it reads it again.
async fn again(home: &Home, changes: &mut Changes, thread: impl Into<Named>) -> Vec<Value> {
    let thread = thread.into().0;
    let said = told(changes).await;
    let [Ok((false, reset))] = &said[..] else {
        panic!("{said:?}")
    };
    let of = (&reset["kind"], &reset["id"]);
    assert_eq!(of, (&json!("reset"), &json!(thread)));
    assert_eq!(
        names(reset),
        BTreeSet::from(["at", "id", "kind", "revision"].map(str::to_owned))
    );
    *changes = self::changes(home, thread).await;
    picture(changes).await.0
}

/// The names of the members of each kind of item, as the canvas reads them.
fn shapes() -> BTreeMap<(String, bool), BTreeSet<String>> {
    let fixture = include_str!("../../../../contracts/vectors/tiles_stream.json");
    let fixture: Value = serde_json::from_str(fixture).unwrap();
    let mut shapes = BTreeMap::new();
    for binding in fixture["bindings"].as_object().unwrap().values() {
        for item in binding["picture"].as_array().unwrap() {
            let own = item["id"] == binding["subject"];
            shapes.insert(shape(item, own), names(item));
        }
    }
    shapes
}

/// What `item`, which names tiles and threads, names each as.
fn parsed<Id: std::str::FromStr<Err: std::fmt::Debug>>(id: &Value) -> Id {
    id.as_str()
        .unwrap()
        .parse()
        .unwrap_or_else(|why| panic!("{id}: {why:?}"))
}

/// Whoever reads the vector reads what this home can say: threads and tiles,
/// each by an id of its own, and nothing it never sends.
#[test]
fn the_vector_has_what_a_canvas_can_be_told_and_no_more() {
    let kinds: Vec<_> = shapes().into_keys().collect();
    let all = [("thread", false), ("thread", true), ("tile", false)];
    assert_eq!(kinds, all.map(|(kind, own)| (kind.to_owned(), own)));
    let fixture = include_str!("../../../../contracts/vectors/tiles_stream.json");
    let fixture: Value = serde_json::from_str(fixture).unwrap();
    for binding in fixture["bindings"].as_object().unwrap().values() {
        parsed::<ThreadRef>(&binding["subject"]);
        let picture = binding["picture"].as_array().unwrap();
        assert_eq!(picture[0]["id"], binding["subject"]);
        let mut drawn = BTreeMap::new();
        for item in picture {
            if item["kind"] == "thread" {
                parsed::<ThreadRef>(&item["id"]);
                assert_eq!(item["at_work"], json!([]), "{item}");
                let changed = item["revision"].as_u64().unwrap() / 1_000;
                assert_eq!(item["at"], opus::utc(changed), "{item}");
                continue;
            }
            let id: TileId = parsed(&item["id"]);
            assert!(drawn.insert(item["order"].as_u64(), id).is_none(), "{item}");
            if !item["inside"].is_null() {
                parsed::<TileId>(&item["inside"]);
            }
            for after in item["after"].as_array().unwrap() {
                parsed::<TileId>(after);
            }
            assert_eq!(
                (&item["jobs_more"], &item["files_more"]),
                (&json!(0), &json!(0))
            );
            let words = |of: &str| item[of].as_str().unwrap();
            let asks = item["asks"].as_str().unwrap_or("none");
            let choices: Vec<String> =
                serde_json::from_value(item["choices"].clone()).unwrap_or_default();
            let question = aqua_core::Question {
                title: words("title"),
                text: words("text"),
                asks: aqua_core::Asks::parse(asks).unwrap(),
                choices: &choices,
            };
            assert_eq!(item["question"], json!(question.digest()), "{item}");
            for at in ["at", "made_at"] {
                assert_eq!(words(at).len(), opus::utc(0).len(), "{item}");
            }
        }
        let named = binding["tiles"].as_array().unwrap();
        let named: Vec<TileId> = named.iter().map(parsed).collect();
        assert_eq!(named, drawn.into_values().collect::<Vec<_>>());
    }
}

/// What a thread of a home that was made before held is there when it is
/// opened now, by the names of now: its tiles, how they are linked, the canvas
/// that shows one, what an undo of it brings back, and what one of the crew
/// may use.
#[tokio::test]
async fn an_older_homes_thread_has_its_tiles_and_a_canvas_that_shows_them() {
    let (place, release) = (Place::new(), Release::of("v1"));
    let opens = || {
        let parts = Parts {
            catalog: canvas::ops::declare(Catalog::default()),
            ..Parts::default()
        };
        let (home, lease) = place.opens_of(parts, aqua::DOMAIN, &release);
        has_first(&home);
        (home, lease)
    };
    let (home, lease) = opens();
    testing::resident(&home.sanctum, me()).await;
    let thread = workspace(&home).await;
    let own = ThreadRef::Own(thread);
    let tiles = json!([
        { "as": "move", "tile_kind": "group", "title": "Move" },
        { "as": "write", "tile_kind": "task", "title": "Write", "inside": "move" },
        { "tile_kind": "question", "title": "Where?", "asks": "words", "after": ["write"] },
    ]);
    let put = puts(&home, thread, tiles).await.unwrap();
    let [group, task, question] = [0, 1, 2].map(|at| put[at].0);
    let frames = json!([
        { "add": { "node": "plan", "is": { "box": { "title": "Plan", "shows": task } } } },
        { "add": { "node": "ask", "is": { "box": { "shows": question } } } },
    ]);
    draws(&home, own, 0, frames).await;
    let other = json!([{ "set": { "node": "plan", "to": { "box": { "shows": group } } } }]);
    draws(&home, own, 1, other).await;
    draws(&home, own, 2, json!([{ "remove": "ask" }])).await;
    let args = json!({ "name": "ada", "title": "Ada", "seen": 0, "text": "You count.", "tools": ["tile.list"], "brain": { "model": { "reagent": "r:local.openrouter", "model": "m-1" } } });
    let sets = home.sanctum.store().write(Lane::Normal, move |tx| {
        let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(me())));
        let args: CrewSetArgs = serde_json::from_value(args).unwrap();
        Crew::set(&rows, &args, None, |_| Ok(None)).map(drop)
    });
    sets.await.unwrap();
    let shows = async |home: &Home| {
        let all = json!({ "thread": own });
        let call = admitted::<CanvasRead>(home, me(), "r", &all).await;
        let CanvasReadAnswer::Canvas { nodes, .. } = home.canvas.read(call).await.unwrap() else {
            panic!("the whole of it")
        };
        let nodes = nodes.iter().map(|it| serde_json::to_value(it).unwrap());
        let shown = nodes.map(|it| (it["node"].to_string(), it["is"]["box"]["shows"].clone()));
        shown.collect::<BTreeMap<_, _>>()
    };
    let stands = async |home: &Home| {
        let listed = list(home, thread, json!({})).await;
        (home.read(me(), thread).await, listed, shows(home).await)
    };
    let stood = stands(&home).await;
    assert_eq!(
        stood.2,
        BTreeMap::from([(r#""plan""#.to_owned(), json!(group))])
    );
    drop(home);
    lease.release().await.unwrap();
    by_hand(&place.0, aqua::testkit::BEFORE_TILES);
    by_hand(&place.0, canvas::testkit::BEFORE_BOXES);
    let old = "SELECT (SELECT count(*) FROM aqua_cards WHERE card_id LIKE 'tcd_%') AS tiles,
        (SELECT count(*) FROM canvas_nodes WHERE kind = 'card') AS frames";
    let old = read_by_hand(&place.0, old).remove(0).into_iter();
    assert_eq!(old.map(|(_, value)| value).collect::<Vec<_>>(), ["3", "1"]);

    let (home, lease) = opens();
    assert_eq!(stands(&home).await, stood);
    draws(&home, own, 3, json!([{ "undo": 3 }])).await;
    draws(&home, own, 4, json!([{ "undo": 2 }])).await;
    let was = [("plan", task), ("ask", question)];
    let was = was.map(|(node, tile)| (format!("{node:?}"), json!(tile)));
    assert_eq!(shows(&home).await, BTreeMap::from(was));
    drop(home);
    lease.release().await.unwrap();
    let may = "SELECT tools FROM aqua_crew_revisions WHERE name = 'ada'";
    assert_eq!(read_by_hand(&place.0, may)[0][0].1, r#"["tile.list"]"#);
}

/// A thread is drawn as the one a canvas is open on, or as another beside it.
fn shape(item: &Value, own: bool) -> (String, bool) {
    let kind = item["kind"].as_str().unwrap();
    (kind.to_owned(), kind == "thread" && own)
}

fn names(item: &Value) -> BTreeSet<String> {
    item.as_object().unwrap().keys().cloned().collect()
}

#[tokio::test]
async fn a_canvas_is_drawn_every_tile_it_shows_and_drawn_anew_after_each_change() {
    let home = home(Scripted::default());
    let thread = workspace(&home).await;
    let tiles = json!([
        { "as": "move", "tile_kind": "group", "title": "Move" },
        { "as": "write", "tile_kind": "task", "title": "Write", "inside": "move" },
        { "as": "pick", "tile_kind": "task", "title": "Pick", "inside": "move", "mark": "done" },
        { "tile_kind": "task", "title": "Not now", "inside": "move", "mark": "dropped" },
        { "tile_kind": "question", "title": "Where?", "asks": "many", "choices": ["A", "B"],
          "after": ["write", "pick"], "params": [1, { "a": null }] },
        { "tile_kind": "group", "title": "Gone", "as": "gone" },
        { "tile_kind": "task", "title": "Gone too", "inside": "gone" },
    ]);
    let put = puts(&home, thread, tiles).await.unwrap();
    let gone = json!([dismissal(&home, thread, put[5].0).await]);
    revisions(acts(&home, me(), thread, gone).await);

    let mut changes = changes(&home, ThreadRef::Own(thread)).await;
    let (items, before) = picture(&mut changes).await;
    assert!(before.is_empty(), "{before:?}");
    let shapes = shapes();
    for item in &items {
        let own = item["id"] == thread.to_string();
        assert_eq!(&names(item), &shapes[&shape(item, own)], "{item}");
    }
    // Its own item first, then those that wait, the others, and the closed.
    let titles: Vec<_> = items
        .iter()
        .map(|it| it["title"].as_str().unwrap())
        .collect();
    assert_eq!(titles[..2], ["Mornings", "Where?"]);
    let shown: BTreeSet<_> = titles.iter().copied().collect();
    assert_eq!(
        shown,
        BTreeSet::from(["Mornings", "Where?", "Move", "Write", "Pick", "Not now"])
    );
    let own = &items[0];
    assert_eq!(
        (&own["status"], &own["done"], &own["of"]),
        (&json!("needs_you"), &json!(1), &json!(2))
    );
    assert_eq!(
        (&own["at_work"], &own["open_more"]),
        (&json!([]), &json!(0))
    );
    let of = |title: &str| items.iter().find(|it| it["title"] == title).unwrap();
    assert_eq!(
        (&of("Move")["done"], &of("Move")["of"]),
        (&json!(1), &json!(2))
    );
    assert_eq!(
        (&of("Move")["order"], &of("Where?")["order"]),
        (&json!(0), &json!(4))
    );
    assert_eq!(of("Write")["inside"], of("Move")["id"]);
    assert_eq!(
        of("Where?")["after"],
        json!([of("Write")["id"], of("Pick")["id"]])
    );
    assert_eq!(of("Where?")["params"], json!([1, { "a": null }]));
    assert_eq!(
        (&of("Where?")["waits"], &of("Write")["question"]),
        (&json!(true), &Value::Null)
    );
    assert!(told(&mut changes).await.is_empty());

    // An act on two at once is one change, and what it said is there.
    let asks = of("Where?")["question"].clone();
    let done = json!([
        { "answer": { "tile": of("Where?")["id"], "question": asks, "picked": [1, 0] } },
        { "change": { "tile": of("Write")["id"], "set": { "params": "7" }, "base": 1 } },
    ]);
    assert_eq!(revisions(acts(&home, me(), thread, done).await), [2, 2]);
    let items = again(&home, &mut changes, thread).await;
    let of = |title: &str| items.iter().find(|it| it["title"] == title).unwrap();
    assert_eq!(of("Where?")["answer"]["picked"], json!(["A", "B"]));
    assert_eq!(
        names(&of("Where?")["answer"]),
        BTreeSet::from(["at", "picked", "words"].map(str::to_owned))
    );
    assert_eq!(
        (&items[0]["status"], &of("Write")["params"]),
        (&json!("open"), &json!(7))
    );
    // What is done elsewhere is no change here.
    puts(
        &home,
        home.say("k1", "Hi").await,
        json!([{ "tile_kind": "note", "title": "A" }]),
    )
    .await
    .unwrap();
    assert!(told(&mut changes).await.is_empty());
}

#[tokio::test]
async fn a_day_draws_what_is_open_of_the_days_before_and_every_workspace() {
    // The day before the one a test begins on.
    let clock = arca::testkit::clock();
    clock.set_back_ms(DAY_MS);
    let parts = Parts {
        clock: clock.clone(),
        ..Parts::default()
    };
    let home = home_of(Scripted::default(), parts, |parts| {
        AllowGate::default().sanctum(parts)
    });
    let first = home.say("k1", "Hi").await;
    let tiles = json!([
        { "tile_kind": "task", "title": "Call the plumber" },
        { "tile_kind": "task", "title": "Pay the rent", "mark": "done" },
    ]);
    let earlier = puts(&home, first, tiles).await.unwrap();
    let day = home.sanctum.store().now().0 / DAY_MS;
    clock.advance_ms(DAY_MS);
    let today = home.say("k2", "Hi again").await;
    assert_ne!(first, today);
    let tiles = json!([{ "tile_kind": "question", "title": "Lunch?", "asks": "words" }]);
    puts(&home, today, tiles.clone()).await.unwrap();
    let busy = workspace(&home).await;
    puts(&home, busy, tiles).await.unwrap();

    let mut changes = changes(&home, ThreadRef::Own(today)).await;
    let (items, _) = picture(&mut changes).await;
    let shapes = shapes();
    for item in &items {
        let own = item["id"] == today.to_string();
        assert_eq!(&names(item), &shapes[&shape(item, own)], "{item}");
    }
    let written = |day: u64| opus::utc(day * DAY_MS)[..10].to_owned();
    assert_eq!(items[0]["title"], written(day + 1));
    assert_eq!(
        (&items[0]["status"], &items[0]["threads_more"]),
        (&Value::Null, &json!(0))
    );
    let keys: Vec<_> = items[1..].iter().map(|it| it["tile_key"].clone()).collect();
    let before = format!("{}/T1", written(day));
    // What closed on a day before is drawn no more.
    assert_eq!(keys, [json!("T1"), json!(before), Value::Null]);
    assert_eq!(
        (&items[3]["id"], &items[3]["status"]),
        (&json!(busy), &json!("needs_you"))
    );
    // What is still open is acted on where it is shown.
    let drops = json!([dismissal(&home, today, earlier[0].0).await]);
    assert_eq!(revisions(acts(&home, me(), today, drops).await), [2]);
    assert_eq!(
        home_said(&home, today).await,
        [format!(r#"Dismissed {before} "Call the plumber""#)]
    );
    // A workspace that is renamed or put away is told as a tile is.
    again(&home, &mut changes, today).await;
    let away = json!({ "thread": busy, "archived": true });
    let call = admitted::<ThreadUpdate>(&home, me(), "u", &away).await;
    ThreadHandlers::update(&*home.aqua, call).await.unwrap();
    let items = again(&home, &mut changes, today).await;
    assert_eq!(items.len(), 2, "{items:?}");
}

#[tokio::test]
async fn so_many_tiles_are_drawn_and_the_rest_counted() {
    let home = home(Scripted::default());
    let thread = workspace(&home).await;
    for batch in 0..13 {
        let mark = if batch < 3 { "done" } else { "open" };
        let tiles: Vec<_> = (0..20)
            .map(|n| json!({ "tile_kind": "note", "title": format!("{batch}/{n}"), "mark": mark }))
            .collect();
        puts(&home, thread, json!(tiles)).await.unwrap();
    }
    let more = json!([{ "tile_kind": "question", "title": "Which?", "asks": "words" }]);
    puts(&home, thread, more).await.unwrap();
    let (items, _) = picture(&mut changes(&home, ThreadRef::Own(thread)).await).await;
    assert_eq!(items.len(), 1 + 200 + 50);
    assert_eq!(
        (&items[0]["open_more"], &items[0]["closed_more"]),
        (&json!(1), &json!(10))
    );
    assert_eq!(
        (&items[1]["title"], &items[1]["order"]),
        (&json!("Which?"), &json!(260))
    );
}

/// A shared thread's canvas is of several people, and is told of no one's.
#[tokio::test]
async fn a_shared_thread_draws_its_tiles_and_itself_and_wakes_nobody() {
    let home = home(Scripted::default());
    let shared: SharedThreadId = people().thread;
    let mine = json!([{ "tile_kind": "note", "title": "Mine alone" }]);
    puts(&home, home.say("k1", "Hi").await, mine).await.unwrap();
    let begun = home.begun();
    let tiles = json!([{ "tile_kind": "task", "title": "Book the train" }]);
    let tile = puts(&home, shared, tiles).await.unwrap()[0].0;
    let mut changes = changes(&home, ThreadRef::Shared(shared)).await;
    let (items, _) = picture(&mut changes).await;
    let titles: Vec<_> = items
        .iter()
        .map(|it| it["kind"].as_str().unwrap())
        .collect();
    assert_eq!(titles, ["thread", "tile"]);
    assert_eq!(
        (&items[0]["status"], &items[0]["at_work"]),
        (&json!("active"), &json!([]))
    );
    assert_eq!(items[1]["title"], "Book the train");
    // Whoever sits there acts on it, and no Aqua is told.
    let other = people().seated[1];
    let done = json!([
        { "change": { "tile": tile, "set": { "title": "Book two seats" }, "base": 1 } },
    ]);
    assert_eq!(revisions(acts(&home, other, shared, done).await), [2]);
    let items = again(&home, &mut changes, shared).await;
    assert_eq!(items[1]["title"], "Book two seats");
    assert!(begun.is_some() && home.begun().is_none());
    let said = home.read(me(), ThreadRef::Shared(shared)).await;
    assert_eq!(said.len(), 1, "{said:?}");
}
