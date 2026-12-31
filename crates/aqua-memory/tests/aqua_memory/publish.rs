// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What was captured is made findable behind the capture, and only what it
//! was made from is still what there is.

use std::os::unix::fs::DirBuilderExt;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use aqua_memory::testkit::{
    FakeCaptureSource, FakeEmbedder, FakeRuns, drawn_from, message_of, posted,
};
use aqua_memory::{AquaMemory, Embedder};
use arca::testkit::{opening_in, read_by_hand};
use arca::{Delivery, Lane, MAX_FAILURES, StoreError};
use prima::task::BoxFuture;
use prima::{Refusal, ScopeId, ScopeSet, Seq, ThreadId, ThreadRef};
use sanctum::Foundation;
use sanctum::testing::{people, resident};
use serde_json::json;

use crate::capture::Troubled;
use crate::support::*;

fn embedded(
    home: &Home,
    source: FakeCaptureSource,
    embedder: impl Embedder + 'static,
) -> Arc<AquaMemory> {
    let memory = AquaMemory::scripted(home.sanctum.clone(), source, FakeRuns::default());
    Arc::new(memory.embedded_by(Arc::new(embedder)))
}

#[tokio::test]
async fn what_means_the_same_is_found_by_other_words() {
    let home = Home::new().await;
    let source = || {
        FakeCaptureSource::default()
            .message(
                own(),
                message_of(1, "The automobile needs oil", ScopeSet::new()),
            )
            .message(own(), message_of(2, "Water the garden", ScopeSet::new()))
    };
    let knows = || {
        FakeEmbedder::default()
            .alike(&["car", "automobile"])
            .alike(&["garden", "plants"])
    };
    let memory = embedded(&home, source(), knows());
    home.says(own(), [message_id(1), message_id(2)]).await;
    memory.catches_up().await.unwrap();
    assert_eq!(
        home.texts(&memory, me(), "car").await,
        ["The automobile needs oil"]
    );
    assert_eq!(
        home.texts(&memory, me(), "plants").await,
        ["Water the garden"]
    );
    // By its words, one is found with an embedder that knows none of them.
    assert_eq!(
        home.texts(&memory, me(), "oil").await,
        ["The automobile needs oil"]
    );
    // What both orders have comes before what one has.
    let caller = sanctum::testing::person(me());
    let (both, _) = home.recalls(&memory, &caller, "garden car").await;
    assert_eq!(both[0].text, "Water the garden");
    assert_eq!(both.len(), 2);
    // Without one, or with one that answers nobody, words are still found.
    let plain = home.memory(source());
    assert!(home.texts(&plain, me(), "car").await.is_empty());
    assert_eq!(
        home.texts(&plain, me(), "garden").await,
        ["Water the garden"]
    );
    let down = embedded(&home, source(), knows().down());
    assert_eq!(
        home.texts(&down, me(), "garden").await,
        ["Water the garden"]
    );
}

#[tokio::test]
async fn an_embedder_that_fails_holds_up_nothing() {
    let home = Home::new().await;
    let source =
        FakeCaptureSource::default().message(own(), message_of(1, "Oat milk", ScopeSet::new()));
    let down = FakeEmbedder::default().alike(&["milk"]).down();
    let memory = embedded(&home, source, down);
    home.says(own(), [message_id(1)]).await;
    memory.catches_up().await.unwrap();
    assert_eq!(home.texts(&memory, me(), "milk").await, ["Oat milk"]);
}

/// What is forgotten is found by its meaning no more than by its words.
#[tokio::test]
async fn what_is_forgotten_means_nothing_any_more() {
    let home = Home::new().await;
    let source =
        FakeCaptureSource::default().message(own(), message_of(1, "A dentist", ScopeSet::new()));
    let memory = embedded(
        &home,
        source,
        FakeEmbedder::default().alike(&["dentist", "teeth"]),
    );
    home.says(own(), [message_id(1)]).await;
    memory.catches_up().await.unwrap();
    assert_eq!(home.texts(&memory, me(), "teeth").await, ["A dentist"]);
    let this = json!({ "memory": message_id(1).to_string() });
    assert_eq!(home.forgets(&memory, me(), this).await, Ok(true));
    for about in ["teeth", "dentist"] {
        assert!(home.texts(&memory, me(), about).await.is_empty());
    }
}

/// What a turn meant when it ended first is let go of with its words.
#[tokio::test]
async fn what_is_learned_again_means_what_it_says_now() {
    let home = Home::new().await;
    let knows = || {
        FakeEmbedder::default()
            .alike(&["dentist", "teeth"])
            .alike(&["car", "automobile"])
    };
    let of = |revision, text| {
        let source =
            FakeCaptureSource::default().turn(own(), turn(revision, text, ScopeSet::new()));
        embedded(&home, source, knows())
    };
    home.ends_turn(turn_id(), 1).await;
    of(1, "Waits for a dentist").catches_up().await.unwrap();
    home.ends_turn(turn_id(), 2).await;
    let memory = of(2, "Sold the car");
    assert_eq!(
        home.texts(&memory, me(), "teeth").await,
        ["Waits for a dentist"]
    );
    memory.catches_up().await.unwrap();
    assert!(home.texts(&memory, me(), "teeth").await.is_empty());
    assert_eq!(
        home.texts(&memory, me(), "automobile").await,
        ["Sold the car"]
    );
}

/// Something that happens while what a text means is asked for: between the
/// transaction that read it and the one that publishes it.
struct Meanwhile(Mutex<Option<BoxFuture<'static, ()>>>);

impl Embedder for Meanwhile {
    fn id(&self) -> &'static str {
        "meanwhile"
    }

    fn embed<'a>(
        &'a self,
        _whose: ScopeId,
        _text: &'a str,
    ) -> BoxFuture<'a, Result<Vec<f32>, Refusal>> {
        let happens = self.0.lock().unwrap().take();
        Box::pin(async {
            if let Some(happens) = happens {
                happens.await;
            }
            Ok(vec![1.0])
        })
    }
}

fn meanwhile(happens: impl Future<Output = ()> + Send + 'static) -> Meanwhile {
    Meanwhile(Mutex::new(Some(Box::pin(happens))))
}

/// The base revision is the fence: what was made from an older one is not
/// published over what was learned since.
#[tokio::test]
async fn what_was_learned_again_meanwhile_is_what_is_published() {
    let home = Arc::new(Home::new().await);
    let first = turn(1, "Waits for a dentist", ScopeSet::new());
    let later = turn(2, "Booked a surgeon", drawn_from([studio()]));
    let after = home.memory(FakeCaptureSource::default().turn(own(), later));
    home.ends_turn(turn_id(), 1).await;
    let (at_home, learns) = (home.clone(), after.clone());
    let embedder = meanwhile(async move {
        at_home.ends_turn(turn_id(), 2).await;
        assert_eq!(learns.captures().await, Ok(Delivery::Passed(Seq(2))));
        assert!(at_home.texts(&learns, me(), "dentist").await.is_empty());
    });
    let memory = embedded(
        &home,
        FakeCaptureSource::default().turn(own(), first),
        embedder,
    );
    memory.catches_up().await.unwrap();
    // Asked by one that goes by words alone.
    let memory = after;
    assert!(home.texts(&memory, me(), "dentist").await.is_empty());
    assert_eq!(
        home.texts(&memory, me(), "surgeon").await,
        ["Booked a surgeon"]
    );
    // And it is there no more for whoever loses the thread it was drawn from.
    home.rights.unseat(me(), studio());
    assert!(home.texts(&memory, me(), "surgeon").await.is_empty());
}

#[tokio::test]
async fn what_was_forgotten_meanwhile_stays_forgotten() {
    let home = Arc::new(Home::new().await);
    let source =
        || FakeCaptureSource::default().message(own(), message_of(1, "A secret", ScopeSet::new()));
    home.says(own(), [message_id(1)]).await;
    let (at_home, forgets) = (home.clone(), home.memory(source()));
    let embedder = meanwhile(async move {
        let this = json!({ "memory": message_id(1).to_string() });
        assert_eq!(at_home.forgets(&forgets, me(), this).await, Ok(true));
    });
    let memory = embedded(&home, source(), embedder);
    memory.catches_up().await.unwrap();
    assert!(home.texts(&memory, me(), "secret").await.is_empty());
    let (listed, _) = home.lists(&memory, me(), json!({})).await.unwrap();
    assert!(listed.is_empty());
}

/// The home's lease is the other: an opening that lost it publishes nothing.
#[tokio::test]
async fn a_home_that_is_held_no_more_publishes_nothing() {
    let home = Home::new().await;
    let source =
        FakeCaptureSource::default().message(own(), message_of(1, "Oat milk", ScopeSet::new()));
    home.says(own(), [message_id(1)]).await;
    let clock = home.clock.clone();
    let embedder = meanwhile(async move { clock.pass_ms(60_000) });
    let memory = embedded(&home, source, embedder);
    assert_eq!(memory.captures().await, Ok(Delivery::Passed(Seq(1))));
    // It ends, since nothing of the home is this opening's to do any more.
    memory.publishes().await.unwrap();
    assert_eq!(memory.captures().await, Err(StoreError::NotOwner));
}

/// What a home was closed on is published by the next opening of Memory: it
/// is found by the place the publication has of its own.
#[tokio::test]
async fn what_was_captured_and_not_published_is_published_later() {
    let home = Home::new().await;
    let source = || {
        FakeCaptureSource::default()
            .message(own(), message_of(1, "Oat milk", ScopeSet::new()))
            .message(own(), message_of(2, "Goat milk", ScopeSet::new()))
    };
    home.says(own(), [message_id(1), message_id(2)]).await;
    let closed = home.memory(source());
    while closed.captures().await.unwrap() != Delivery::Idle {}
    let opened = home.memory(source());
    opened.publishes().await.unwrap();
    assert_eq!(
        home.texts(&opened, me(), "milk").await,
        ["Goat milk", "Oat milk"]
    );
}

/// What is written down says which writing of the home's lease it was
/// published under, as the file has it: neither the opening's generation nor
/// a lease since.
#[tokio::test]
async fn what_is_published_says_under_which_lease() {
    let folder = Folder::new();
    let parts = parts();
    let mut opening = opening_in(&folder.0, None, &parts.domains(), &parts.clock).unwrap();
    for _ in 0..3 {
        opening.lease.renew().await.unwrap();
    }
    let base = Foundation::new(opening.store, opening.cap);
    let sanctum = Arc::new(base.open(parts.ports()));
    resident(&sanctum, me()).await;
    let source =
        FakeCaptureSource::default().message(own(), message_of(1, "Oat milk", ScopeSet::new()));
    let memory = AquaMemory::scripted(sanctum.clone(), source, FakeRuns::default());
    let says = sanctum.store().write(Lane::Normal, |tx| {
        let grant = arca::testkit::athanor(tx, mine());
        let daily = ThreadRef::Own(ThreadId::mint(1, [1; 10]));
        posted(&tx.athanor(&grant), daily, message_id(1))
    });
    says.await.unwrap();
    memory.catches_up().await.unwrap();
    let one = |sql: &str| read_by_hand(&folder.0, sql).remove(0).remove(0).1;
    let fence = one("SELECT fence FROM leases");
    assert_ne!(fence, one("SELECT generation FROM leases"));
    let published = "SELECT published_fence FROM aqua_memory_items";
    assert_eq!(one(published), fence);
    opening.lease.renew().await.unwrap();
    assert_ne!(one("SELECT fence FROM leases"), fence);
    assert_eq!(one(published), fence);
}

/// A home's folder, which goes with the test however it ends.
struct Folder(std::path::PathBuf);

impl Folder {
    fn new() -> Self {
        let name = format!("aqua-memory-{}", std::process::id());
        let folder = std::env::temp_dir().join(name);
        let made = std::fs::DirBuilder::new().mode(0o700).create(&folder);
        made.unwrap();
        Self(folder)
    }
}

impl Drop for Folder {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// A record that the capture gives up on is past, and publishing goes on at
/// it: what its scope had captured and not published is found, though nothing
/// else is ever said.
#[tokio::test(start_paused = true)]
async fn a_capture_that_is_given_up_on_wakes_the_publishing() {
    let home = Home::new().await;
    let shared = ScopeId::Shared(studio());
    let is_down = Arc::new(AtomicBool::new(false));
    let source = Troubled {
        is_down: is_down.clone(),
        source: FakeCaptureSource::default()
            .message(shared, message_of(1, "Oat milk", ScopeSet::new())),
    };
    let memory = AquaMemory::scripted(home.sanctum.clone(), source, FakeRuns::default());
    let memory = Arc::new(memory);
    home.says(shared, [message_id(1)]).await;
    assert_eq!(memory.captures().await, Ok(Delivery::Passed(Seq(1))));
    // Nobody sits there as its turn comes, so it is left unpublished.
    let seated = people().seated;
    for person in seated {
        home.rights.unseat(person, studio());
    }
    memory.start();
    let (canceller, publishes) = home.tasks.take("aqua.memory.publish").unwrap();
    let rests = async || {
        for _ in 0..100 {
            tokio::task::yield_now().await;
        }
    };
    let goes = async {
        rests().await;
        for person in seated {
            home.rights.seat_again(person, studio());
        }
        is_down.store(true, Ordering::Relaxed);
        home.says(shared, [message_id(2)]).await;
        for times in 1..MAX_FAILURES {
            let failed = Ok(Delivery::Failed(Seq(2), times));
            assert_eq!(memory.captures().await, failed);
        }
        rests().await;
        assert!(home.texts(&memory, me(), "milk").await.is_empty());
        assert_eq!(memory.captures().await, Ok(Delivery::Parked(Seq(2))));
        rests().await;
        assert_eq!(home.texts(&memory, me(), "milk").await, ["Oat milk"]);
        canceller.cancel();
    };
    tokio::join!(publishes, goes);
}

/// Memory at work by itself, as a home starts it.
#[tokio::test(start_paused = true)]
async fn a_home_that_starts_it_remembers() {
    let home = Home::new().await;
    let source =
        FakeCaptureSource::default().message(own(), message_of(1, "Oat milk", ScopeSet::new()));
    let memory = home.memory(source);
    memory.start();
    let started = ["aqua.memory", "aqua.memory.publish", "aqua.memory.purge"];
    let started = started.map(|name| home.tasks.take(name).expect("it is started"));
    let (cancellers, works): (Vec<_>, Vec<_>) = started.into_iter().unzip();
    let finds = async {
        // It waits for something to be captured.
        tokio::task::yield_now().await;
        home.says(own(), [message_id(1)]).await;
        let mut found = Vec::new();
        for _ in 0..1_000 {
            found = home.texts(&memory, me(), "milk").await;
            if !found.is_empty() {
                break;
            }
            tokio::task::yield_now().await;
        }
        assert_eq!(found, ["Oat milk"]);
        cancellers.into_iter().for_each(|it| it.cancel());
    };
    let mut works = works.into_iter();
    let mut next = || works.next().expect("there are three");
    let (one, two, three) = (next(), next(), next());
    tokio::join!(one, two, three, finds);
}
