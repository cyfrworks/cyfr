// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! That nothing of a server is left once its athanor is erased, and nothing
//! of another's goes.

use std::sync::Arc;

use arca::testkit::{athanor, clock, opening_with_domains};
use arca::{Lane, Opening, PurgeCap, Reaction, StoreError, Value};
use prima::ScopeId;
use sanctum::testing::{athanor_of, numbered, people};

use super::rows::{self, Ask, Definition};
use super::*;
use crate::purge::batch;
use crate::tables::TOOLS_AFTER;

/// Two people have a server of the same name, each with its own tools and
/// its own time to be asked. One athanor is erased, a few rows at a time.
#[tokio::test]
async fn a_purge_leaves_nothing_of_a_server_and_another_s_of_the_same_name_stays() {
    let domains = [sanctum::DOMAIN, compendium::DOMAIN, crate::DOMAIN];
    let Opening { store, cap, .. } = opening_with_domains(&clock(), &domains);
    let owners = [0, 1].map(|n| people().seated[n]);
    let [gone, stays] = owners.map(athanor_of);
    for (n, person) in owners.into_iter().enumerate() {
        let id = RunId::mint(1, numbered(n as u64));
        let filled = store.write(Lane::Normal, move |tx| {
            let grant = athanor(tx, athanor_of(person));
            let (rows, home) = (tx.athanor(&grant), tx.home::<OpusTables>());
            let definition = Definition {
                name: "github".to_owned(),
                at: At::Program("tools".to_owned()),
                patterns: None,
                call_key: None,
            };
            rows::add(&rows, &definition, 1, id)?;
            let server = rows::server(&rows, "github")?.unwrap();
            let place = server.place();
            let mut taking = tools::Taking::of(None, &place);
            for n in 0..7 {
                let tool = json::object([("name", format!("t{n}").as_str().into())]);
                taking.takes(&tool, None).unwrap();
            }
            let tools = taking.kept();
            rows::connected(&rows, &server, &tools, tools::digest_of(&tools))?;
            let ask = Ask {
                id,
                person,
                revision: 1,
                used_at: 1,
                asked_at: None,
                due_at: Some(1),
                failed: 0,
            };
            rows::add_ask(&home, grant.athanor(), &ask)
        });
        filled.await.unwrap();
    }
    let cap = Arc::new(cap);
    let mut batches = 0;
    loop {
        let cap = cap.clone();
        let went = store.write(Lane::Normal, move |tx| {
            batch(tx, &PurgeCap::mint(&cap, tx, ScopeId::Athanor(gone)), 3)
        });
        batches += 1;
        if went.await.unwrap() == Reaction::Done {
            break;
        }
    }
    assert!(batches > 2, "{batches}");
    let left = store.write(Lane::Normal, move |tx| {
        let left = [gone, stays].map(|of| {
            let rows = tx.athanor(&athanor(tx, of));
            // Whether or not there is a server they are of.
            let all = [
                ("server", Value::Text("github")),
                ("after", Value::Text("")),
                ("most", Value::Integer(10)),
            ];
            let tools: Vec<Declared> = rows.many(TOOLS_AFTER, all)?;
            Ok::<_, StoreError>((rows::server(&rows, "github")?.is_some(), tools.len()))
        });
        let due = rows::due(&tx.home::<OpusTables>(), 1, 10)?;
        let due: Vec<_> = due.into_iter().map(|ask| ask.person).collect();
        Ok::<_, StoreError>((left, due))
    });
    let (left, due) = left.await.unwrap();
    assert_eq!(left, [Ok((false, 0)), Ok((true, 7))]);
    assert_eq!(due, [owners[1]]);
}

/// Of the times a server is asked at once the last is heard, of the one it is
/// now, and what is said to be known is what was kept.
#[tokio::test(start_paused = true)]
async fn an_asking_is_of_a_server_as_it_is_and_known_once_something_of_it_is_kept() {
    let (links, ask) = (Arc::new(Links::default()), RunId::mint(1, [1; 10]));
    let first = links.looks(ask, 2).unwrap();
    assert!(links.looks(ask, 1).is_none() && first.is_last());
    let second = links.looks(ask, 2).unwrap();
    assert!(second.is_last() && !first.is_last());
    drop(second);
    // The one that took its place came to nothing.
    assert!(!links.is_known(ask, 2, first.number).await);
    let third = links.looks(ask, 2).unwrap();
    let (known, ()) = tokio::join!(links.is_known(ask, 2, first.number), async {
        tokio::task::yield_now().await;
        third.is_kept();
        drop(third);
    });
    assert!(known);

    // What is kept is known at once, whoever asks it again meanwhile.
    let began = Instant::now();
    let later = links.looks(ask, 2).unwrap();
    assert!(links.is_known(ask, 2, first.number).await);
    assert_eq!(began.elapsed(), Duration::ZERO);
    // One that does not end is waited for no longer than a server has.
    assert!(!links.is_known(ask, 2, later.number).await);
    assert_eq!(began.elapsed(), ASK_WITHIN);

    // Of a server that was changed nothing is waited for.
    let changed = links.looks(ask, 3).unwrap();
    assert!(links.looks(ask, 2).is_none() && changed.is_last());
    let began = Instant::now();
    assert!(!links.is_known(ask, 2, later.number).await);
    assert_eq!(began.elapsed(), Duration::ZERO);
    changed.is_kept();
    assert!(links.is_known(ask, 3, changed.number).await);
}
