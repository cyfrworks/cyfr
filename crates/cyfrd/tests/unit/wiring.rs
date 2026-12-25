// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home of every part there is, over rows in memory.

use std::collections::BTreeSet;

use prima::ScopeId;
use sanctum::testing::{NoQuota, athanor_of, people};
use tokio::runtime::Handle;

use super::*;
use crate::conformance;
use crate::description::tests::{described, least};

/// A home of the least description there is, over rows in memory.
fn opened() -> (Home, Scope) {
    let opening = arca::testkit::opening(&arca::testkit::clock());
    let mut description = described(&least()).ok().unwrap();
    let custody = Custody::new(&description.teller);
    let prepared = Prepared::of(&mut description).ok().unwrap();
    let base = Foundation::new(opening.store, opening.cap);
    let root = Scope::root(Handle::current());
    (home(base, custody, prepared, &root), root)
}

#[tokio::test]
async fn a_part_nothing_calls_is_kept_by_the_home() {
    let (home, root) = opened();
    // Memory answers no operation, so nobody else would.
    root.close(Instant::now() + Duration::from_secs(10)).await;
    assert_eq!(Arc::strong_count(&home.aqua_memory), 1);
}

#[tokio::test]
async fn what_a_home_began_ends_with_its_scopes_though_nobody_drained_it() {
    let (home, root) = opened();
    home.start();
    // Each part is at work before it is told to stop.
    tokio::time::sleep(Duration::from_millis(50)).await;
    let began = Instant::now();
    let dropped = root.close(began + Duration::from_secs(10)).await;
    assert_eq!(dropped, Vec::<String>::new());
    assert!(began.elapsed() < Duration::from_secs(5));
}

/// Leaves `text` with nobody to hold it, as a crash or a change of mind does.
async fn abandons(store: &Store, text: &str) {
    let owner = athanor_of(people().seated[0]);
    let (blobs, bytes) = (store.blobs(Arc::new(NoQuota)), text.as_bytes().to_vec());
    let charge = blobs.charge(owner, bytes.len() as u64).await.unwrap();
    let staged = blobs.stage(ScopeId::Athanor(owner), &charge, bytes).await;
    drop(staged.unwrap());
}

#[tokio::test(start_paused = true)]
async fn bytes_that_nobody_holds_go_when_the_home_starts_and_now_and_then_after() {
    let (home, root) = opened();
    let store = home.sanctum.store().clone();
    abandons(&store, "before anyone is there").await;
    // They stay for as long as nobody collects them.
    assert_eq!(store.collect().await, Ok(1));
    abandons(&store, "left by the last opening").await;
    home.start();
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_eq!(store.collect().await, Ok(0));

    abandons(&store, "let go of since").await;
    tokio::time::sleep(COLLECT_EVERY / 2).await;
    assert!(root.names().contains(&"domains.blobs".to_owned()));
    tokio::time::sleep(COLLECT_EVERY).await;
    assert_eq!(store.collect().await, Ok(0));
    let deadline = Instant::now() + Duration::from_secs(10);
    assert_eq!(root.close(deadline).await, Vec::<String>::new());
    assert_eq!(root.names(), Vec::<String>::new());
}

#[tokio::test]
async fn a_home_answers_every_name_of_the_catalog() {
    let (home, _root) = opened();
    // The examples every surface is held to are the catalog, name for
    // name.
    let (operations, streams) = conformance::names();
    assert_eq!((operations.len(), streams.len()), (8, 2));
    let catalog = home.sanctum.gate().catalog();
    let known = catalog.operations().map(|decl| decl.name.to_string());
    assert_eq!(BTreeSet::from_iter(known), operations);
    let known = catalog.streams().map(|decl| decl.name.to_string());
    assert_eq!(BTreeSet::from_iter(known), streams);
    let (_, receiving) = mailbox();
    let Home {
        sanctum,
        compendium,
        opus,
        aqua,
        aqua_memory,
        ..
    } = &home;
    let roster = Roster::new(receiving, sanctum, compendium, opus, aqua, aqua_memory);
    let (answered, opened) = roster.names();
    assert_eq!(BTreeSet::from_iter(answered), operations);
    assert_eq!(BTreeSet::from_iter(opened), streams);
}

#[tokio::test]
async fn what_a_description_names_and_is_not_there_opens_nothing() {
    for (member, value) in [
        ("prism", "/nowhere/prism"),
        ("seed", "/nowhere/seed"),
        ("telegram_api", "http://api.telegram.org/"),
        ("blobs", r#"{"path": "/nowhere/blobs"}"#),
        (
            "blobs",
            r#"{"s3": {"bucket": "homes", "region": "us-east-1", "access_key_id": "an-id",
                "secret_access_key": "a-key"}}"#,
        ),
    ] {
        let mut whole = least();
        whole[member] = serde_json::from_str(value).unwrap_or_else(|_| value.into());
        let mut description = described(&whole).ok().unwrap();
        let refused = Prepared::of(&mut description).map(drop);
        let Err(Stop::Refused(why)) = refused else {
            panic!("{member} is there")
        };
        assert!(
            why.starts_with(&format!("the description: {member}: ")),
            "{why}"
        );
    }
    // Its own place for them may be said outright.
    let mut whole = least();
    whole["blobs"] = serde_json::json!({ "path": "/nowhere/home/blobs" });
    let mut description = described(&whole).ok().unwrap();
    assert!(Prepared::of(&mut description).is_ok());
    let seed = concat!(env!("CARGO_MANIFEST_DIR"), "/../../seed");
    let seed = std::fs::canonicalize(seed).unwrap();
    let mut whole = least();
    whole["seed"] = seed.to_str().into();
    let mut description = described(&whole).ok().unwrap();
    assert_eq!(
        Prepared::of(&mut description).ok().unwrap().shipped.len(),
        3
    );
}
