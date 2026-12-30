// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person hears of their threads and those they share: that one of the
//! lists may be another, and nothing of what.

use aqua::ops::thread::Lists;
use aqua::ops::{
    CrewHandlers, CrewSet, ThreadChanges, ThreadCreate, ThreadCreateAnswer, ThreadHandlers,
    ThreadUpdate,
};
use opus::testkit::Scripted;
use prima::op::Projected;
use prima::task::BoxFuture;
use prima::{Class, SharedThreadId};
use sanctum::ops::{
    SharedThreadAdd, SharedThreadCreate, SharedThreadCreateAnswer, SharedThreadHandlers,
    SharedThreadRemove, SharedThreadUpdate,
};
use sanctum::testing::{alice, bob, let_in};
use sanctum::{Caller, Event, RawSubject, Source};
use serde_json::json;
use serde_json::value::to_raw_value;

use super::live::{live, say, signs_in};
use super::turns::{Home, raw, until_it_waits};

type Changes = Source<Event<Projected<Lists>>>;

async fn listens(home: &Home, who: &Caller) -> Changes {
    let subject = RawSubject(to_raw_value(&json!({})).unwrap().into());
    let grant = home.sanctum.gate().open::<ThreadChanges>(who, subject);
    let changes = ThreadHandlers::changes(&*home.aqua, grant.await.unwrap(), None);
    changes.await.unwrap()
}

/// The numbers `changes` has to say by now, each with whether it is the one it
/// began with. None once it ended.
async fn heard(changes: &mut Changes) -> Option<Vec<(bool, u64)>> {
    let mut heard = Vec::new();
    loop {
        let mut next: BoxFuture<'_, _> = Box::pin(changes.next());
        let Some(event) = until_it_waits(&mut next).await else {
            return Some(heard);
        };
        match event?.data {
            Projected::Item { refresh, data } => heard.push((refresh, data.change)),
            Projected::Snapshot { .. } => assert_eq!(heard, [(true, 1)]),
            Projected::Resync {} => panic!("it was never read before"),
        }
    }
}

/// Whether `changes` said, once and by the next number after `last`, that the
/// lists may be others.
async fn rose(changes: &mut Changes, last: &mut u64) -> bool {
    match heard(changes).await.unwrap()[..] {
        [] => false,
        [(false, now)] => {
            *last += 1;
            assert_eq!(now, *last);
            true
        }
        ref more => panic!("{more:?}"),
    }
}

/// What `$who` is answered as they call `$op`.
macro_rules! done {
    ($home:ident.$owner:ident, $who:expr, $handlers:ident :: $method:ident, $op:ty, $args:expr) => {{
        let call = $home
            .sanctum
            .gate()
            .admit::<$op>($who, raw(&$args, stringify!($op)));
        let call = call.await.unwrap();
        $handlers::$method(&*$home.$owner, call).await.unwrap()
    }};
}

#[tokio::test]
async fn each_hears_of_a_change_in_their_own_lists_and_of_no_other() {
    let (home, _) = live(Scripted::default());
    let (alice, _) = signs_in(&home, &alice()).await;
    let_in(&home.sanctum, &bob()).await;
    let (bob, bobs) = signs_in(&home, &bob()).await;
    let a = alice.person().unwrap();
    let mut heard_by = [listens(&home, &alice).await, listens(&home, &bob).await];
    let mut counts = [1; 2];
    for changes in &mut heard_by {
        assert_eq!(heard(changes).await.unwrap(), [(true, 1)]);
    }
    // Whether Alice heard of it, and whether Bob did.
    let mut told = async || {
        let [hers, his] = &mut heard_by;
        [
            rose(hers, &mut counts[0]).await,
            rose(his, &mut counts[1]).await,
        ]
    };
    assert_eq!(told().await, [false, false]);

    // What is somebody's own is told to them alone.
    let ada = json!({ "name": "ada", "seen": 0, "text": "You count." });
    done!(home.aqua, &bob, CrewHandlers::set, CrewSet, ada);
    let _ = told().await;
    let with = json!({ "title": "Sums", "member": "ada" });
    let ThreadCreateAnswer::Created { thread } =
        done!(home.aqua, &bob, ThreadHandlers::create, ThreadCreate, with);
    assert_eq!(told().await, [false, true]);
    for change in [json!({ "title": "Numbers" }), json!({ "archived": true })] {
        let mut args = change;
        args["thread"] = json!(thread);
        done!(home.aqua, &bob, ThreadHandlers::update, ThreadUpdate, args);
        assert_eq!(told().await, [false, true]);
    }
    let retired = json!({ "name": "ada", "seen": 1, "text": "You count.", "retired": true });
    done!(home.aqua, &bob, CrewHandlers::set, CrewSet, retired);
    assert_eq!(told().await, [false, true]);
    // The first words of a day make its thread, and the next ones none.
    say(&home, &alice, "Hi").await;
    assert_eq!(told().await, [true, false]);
    say(&home, &alice, "Ho").await;
    assert_eq!(told().await, [false, false]);

    // Of one that they share each hears by themselves.
    let garden = json!({ "title": "Garden" });
    let SharedThreadCreateAnswer::Created { thread } = done!(
        home.sanctum,
        &bob,
        SharedThreadHandlers::create,
        SharedThreadCreate,
        garden
    );
    assert_eq!(told().await, [false, true]);
    let seat = json!({ "thread": thread, "person": a });
    done!(
        home.sanctum,
        &bob,
        SharedThreadHandlers::add,
        SharedThreadAdd,
        seat
    );
    assert_eq!(told().await, [true, true]);
    renames(&home, &bob, thread, "Orchard").await;
    assert_eq!(told().await, [true, true]);
    let away = json!({ "thread": thread, "archived": true });
    done!(
        home.sanctum,
        &alice,
        SharedThreadHandlers::update,
        SharedThreadUpdate,
        away
    );
    assert_eq!(told().await, [true, false]);
    done!(
        home.sanctum,
        &bob,
        SharedThreadHandlers::remove,
        SharedThreadRemove,
        seat
    );
    assert_eq!(told().await, [true, true]);
    // Whoever sits there no more hears nothing of it.
    renames(&home, &bob, thread, "Meadow").await;
    assert_eq!(told().await, [false, true]);

    // Given a seat again, she hears of it from then on, on what she had open.
    done!(
        home.sanctum,
        &bob,
        SharedThreadHandlers::add,
        SharedThreadAdd,
        seat
    );
    assert_eq!(told().await, [true, true]);
    renames(&home, &bob, thread, "Hedge").await;
    assert_eq!(told().await, [true, true]);
    // What comes before anyone looks is one change.
    for title in ["Farm", "Hedge", "Farm"] {
        renames(&home, &bob, thread, title).await;
    }
    assert_eq!(told().await, [true, true]);

    // It ends with the session it was opened in.
    let [mut hers, mut his] = heard_by;
    let people = home.sanctum.people();
    people
        .sign_out(&bobs, "https://home.example")
        .await
        .unwrap();
    assert_eq!(heard(&mut his).await, None);
    assert_eq!(heard(&mut hers).await, Some(Vec::new()));
    let subject = RawSubject(to_raw_value(&json!({})).unwrap().into());
    let refused = home.sanctum.gate().open::<ThreadChanges>(&bob, subject);
    let refused = refused.await.map(drop).unwrap_err();
    assert_eq!(refused.class, Class::Unauthenticated);
}

async fn renames(home: &Home, who: &Caller, thread: SharedThreadId, title: &str) {
    let args = json!({ "thread": thread, "title": title });
    done!(
        home.sanctum,
        who,
        SharedThreadHandlers::update,
        SharedThreadUpdate,
        args
    );
}
