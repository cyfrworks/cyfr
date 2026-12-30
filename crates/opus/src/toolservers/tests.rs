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

/// How a server was greeted is what whoever began that last found, whoever is
/// done last: neither a greeting nor its end counts of one that began before.
#[tokio::test]
async fn a_server_is_spoken_to_as_whoever_began_last_greeted_it() {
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
    let is = |server: &Server| links.greeted(server).map(|(_, greeted)| greeted);
    let [early, late] = [1, 2].map(|look| links.looks(&server, look));
    links.greets(&server, late, Some(second.clone()));
    // Whether the first answers, or is over with, or begins once more.
    links.greets(&server, early, Some(first.clone()));
    links.greets(&server, early, None);
    links.looks(&server, 1);
    assert_eq!(is(&server), Some(second.clone()));

    // A use begins to greet it, and a look after that. The look is heard first.
    let use_of_before = links.begins_to_greet(&server);
    let look = links.looks(&server, 3);
    assert_eq!(is(&server), None);
    links.greets(&server, look, Some(second.clone()));
    links.greets(&server, use_of_before, Some(first.clone()));
    assert_eq!(is(&server), Some(second.clone()));
    // Its session is over, and it takes none from whoever is there by now.
    links.greets(&server, use_of_before, None);
    assert_eq!(is(&server), Some(second));

    // One that is over is over for everybody, and a later use greets anew.
    links.greets(&server, look, None);
    assert_eq!(is(&server), None);
    let since = links.begins_to_greet(&server);
    links.greets(&server, since, Some(used.clone()));
    links.greets(&server, look, Some(first.clone()));
    assert_eq!(is(&server), Some(used));

    // One that was changed is greeted for itself, and nobody who asked it as it
    // was says anything of that.
    let look = links.looks(&changed, 4);
    links.greets(&changed, look, Some(first.clone()));
    links.looks(&server, 5);
    links.greets(&server, since, None);
    assert_eq!(is(&server), None);
    assert_eq!(is(&changed), Some(first));
}
