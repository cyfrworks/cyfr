// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! That nothing of a server is left once its athanor is erased, and nothing
//! of another's goes, and which greeting of one is good.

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
                looks: 0,
                heard: 0,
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

/// Two looks at a server were kept, the later one last, and whoever had the
/// first goes on after whoever had the second. It is spoken to as the second
/// was greeted, and by whoever is next as nobody was where that one failed.
#[tokio::test]
async fn a_server_is_spoken_to_as_the_last_look_that_was_kept_found_it() {
    let domains = [sanctum::DOMAIN, compendium::DOMAIN, crate::DOMAIN];
    let Opening { store, .. } = opening_with_domains(&clock(), &domains);
    let owner = athanor_of(people().seated[0]);
    let made = store.write(Lane::Normal, move |tx| {
        let rows = tx.athanor(&athanor(tx, owner));
        let definition = Definition {
            name: "github".to_owned(),
            at: At::Program("tools".to_owned()),
            patterns: None,
            call_key: None,
        };
        rows::add(&rows, &definition, 1, RunId::mint(1, numbered(1)))?;
        let [server, mut changed] = [(); 2].map(|()| rows::server(&rows, "github"));
        // The same as it is made since.
        if let Ok(Some(changed)) = &mut changed {
            changed.revision = 2;
        }
        Ok::<_, StoreError>((server?.unwrap(), changed?.unwrap()))
    });
    let (server, changed) = made.await.unwrap();
    let [first, second, used] = ["first", "second", "used"].map(Greeted::within);

    let links = Links::default();
    links.hears(&server, 1, Some(first.clone()));
    assert_eq!(links.greeted(&server), Some(first.clone()));
    links.hears(&server, 3, Some(second.clone()));
    links.hears(&server, 2, Some(first.clone()));
    assert_eq!(links.greeted(&server), Some(second));
    // A session that ended is greeted anew, and an earlier look says nothing
    // of that either.
    links.forgets(&server);
    links.hears(&server, 2, Some(first.clone()));
    assert_eq!(links.greeted(&server), None);
    links.greets(&server, used.clone());
    links.hears(&server, 2, Some(first.clone()));
    assert_eq!(links.greeted(&server), Some(used));
    links.hears(&server, 5, None);
    links.hears(&server, 4, Some(first.clone()));
    assert_eq!(links.greeted(&server), None);
    // One that was changed has looks and a greeting of its own.
    links.hears(&changed, 6, Some(first.clone()));
    links.hears(&server, 5, None);
    links.forgets(&server);
    assert_eq!(links.greeted(&server), None);
    assert_eq!(links.greeted(&changed), Some(first));
}
