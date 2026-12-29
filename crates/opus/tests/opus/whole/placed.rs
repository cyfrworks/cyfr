// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home with no Locus of its own, whose runs and builds go to the node its
//! person's programs are on. One node speaks for nothing that is on another.

use std::collections::BTreeMap;
use std::sync::Mutex;

use compendium::BuildRunner;
use opus::ports::{LocusPlaces, NoPlace, Placed, Room};
use opus::testkit::Outside;
use opus::testkit::locus::builds::Reply;
use opus::testkit::locus::homes::Homes;
use opus::testkit::locus::worker::report;
use opus::{EgressPolicy, Loci, LocusClient};
use prima::entry::EntryKind;
use prima::task::{BoxFuture, Computing, Tasks, Token, Work};

use super::*;
use crate::builds::{made, order};

/// What a home starts goes on by itself.
struct Going;

#[expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]
impl Tasks for Going {
    fn effect(&self, _name: &'static str, work: BoxFuture<'static, ()>) {
        tokio::spawn(work);
    }

    fn computes(&self, _name: &'static str, work: Computing) {
        work();
    }

    fn run(&self, _name: &'static str, work: Work) {
        tokio::spawn(work(Token::default()));
    }
}

/// The nodes there are, each with room for one athanor.
struct Nodes(Mutex<BTreeMap<String, Option<FakeLocus>>>);

impl LocusPlaces for Nodes {
    fn place<'a>(
        &'a self,
        _handle: &'a str,
        _room: Room,
        node: Option<&'a str>,
    ) -> BoxFuture<'a, Result<Placed, NoPlace>> {
        Box::pin(async move {
            assert_eq!(node, None, "each is placed once");
            let mut nodes = self.0.lock().unwrap();
            let next = nodes.iter_mut().find(|(_, locus)| locus.is_some());
            let (node, locus) = next.ok_or(NoPlace::Full)?;
            let locus = locus.take().unwrap();
            Ok(Placed {
                node: node.clone(),
                endpoint: locus.endpoint(home()),
            })
        })
    }

    fn release<'a>(
        &'a self,
        _handle: &'a str,
        _node: &'a str,
        _memory_bytes: u64,
        _last: bool,
    ) -> BoxFuture<'a, bool> {
        Box::pin(async { true })
    }
}

/// Such a home, and the Loci of its two nodes: the first who runs anything is on
/// the first.
async fn placed() -> (Home, [FakeLocus; 2], opus::ports::BuildClient) {
    let node = |secret| Homes::of([(home(), [secret; 32])]);
    let loci = [
        FakeLocus::of(node(3), Default::default()).await,
        FakeLocus::of(node(4), Default::default()).await,
    ];
    let named = ["1", "2"].map(|n| n.repeat(32));
    let nodes = named.into_iter().zip(loci.clone().map(Some));
    let nodes: Arc<dyn LocusPlaces> = Arc::new(Nodes(Mutex::new(nodes.collect())));
    let parts = Parts {
        home: home(),
        tasks: Arc::new(Going),
        catalog: opus::ops::declare(sanctum::ops::declare(Catalog::default())),
        entries: Arc::new(compendium::ports::Facts),
        fences: Arc::new(RunFences),
        ..Parts::default()
    };
    let parts = parts.with_domains(&[compendium::DOMAIN, opus::DOMAIN]);
    let gate = lines(vec![LineAnswer::Allow; 4]);
    let sanctum = Arc::new(gate.sanctum(parts));
    let none = Arc::new(LocusClient::new(home(), None));
    let at = Loci::new(sanctum.clone(), none, Some(nodes));
    let builds = Arc::new(compendium::testkit::FakeBuilds::default());
    let quota = Arc::new(NoQuota);
    let compendium = Compendium::new(sanctum.clone(), builds, quota.clone(), Vec::new());
    let compendium = Arc::new(compendium);
    let shipped = Shipped::all(&seed()).unwrap();
    for of in [people().seated[0], people().seated[1]] {
        let filled = compendium::testkit::fill(&compendium, athanor_of(of), &shipped);
        filled.await.unwrap();
    }
    let opus = Arc::new(Opus::new(
        sanctum.clone(),
        compendium,
        at.clone(),
        EgressPolicy::default(),
        Arc::new(Outside::default()),
        quota,
    ));
    opus.start();
    let home = Home {
        sanctum,
        opus,
        tasks: Arc::default(),
        me: people().seated[0],
    };
    (home, loci, opus::ports::BuildClient::new(at))
}

impl Home {
    fn of_the_other(&self) -> Self {
        Self {
            sanctum: self.sanctum.clone(),
            opus: self.opus.clone(),
            tasks: self.tasks.clone(),
            me: people().seated[1],
        }
    }
}

#[tokio::test]
async fn runs_and_builds_go_to_the_node_of_their_athanor() {
    let (one, [first, second], builds) = placed().await;
    let other = one.of_the_other();
    for (locus, home) in [(&first, &one), (&second, &other)] {
        locus.is_called_by(&home.opus);
        locus.plays(HTTP, |guest| async move {
            let called = guest.called_with();
            // It is not over by itself.
            if json::write(&called).contains("returns") {
                guest.returns(&called).await.ok();
            } else {
                std::future::pending::<()>().await;
            }
        });
    }
    let run = one.starts(json!({ "url": "returns" })).await;
    assert!(matches!(one.ends(run).await, RunEnd::Completed(_)));
    let run = other.starts(json!({ "url": "returns" })).await;
    let goes_on = other.starts(json!({ "url": "goes on" })).await;
    assert_eq!((first.given().len(), second.given().len()), (1, 2));
    assert!(second.given()[0].ends_with(&run.to_string()));

    first.builds().replies(Reply::built(made()));
    assert!(builds.run(order(EntryKind::Reagent)).await.is_ok());
    let ordered = first.builds().ordered().await.unwrap();
    assert_eq!(ordered.athanor, athanor_of(one.me).to_string());

    // One that is stopped is ended where it runs.
    other.stops(goes_on).await;
    let told = async {
        while second.told_to_end().is_empty() {
            tokio::time::sleep(Duration::from_millis(2)).await;
        }
    };
    let told = tokio::time::timeout(Duration::from_secs(10), told).await;
    told.expect("its own node is told");
    assert!(first.told_to_end().is_empty());
}

/// What the first node says of a run that is on the second is nobody's word: not
/// that its runner is gone, nor any call for it, whatever secret it is by.
#[tokio::test]
async fn a_node_speaks_for_no_run_of_another() {
    let (one, [first, second], _builds) = placed().await;
    let other = one.of_the_other();
    first.is_called_by(&one.opus);
    // The first has a place, and is the one whatever is said here comes from.
    first.plays(HTTP, |guest| async move {
        let called = guest.called_with();
        guest.returns(&called).await.ok();
    });
    let run = one.starts(json!({})).await;
    one.ends(run).await;
    let run = other.starts(json!({})).await;
    assert_eq!(second.given().len(), 1);
    let attempt = format!("{}/{run}.1", home());
    let member = one.sanctum.store().activation();
    let gone = json!({ "runner": "r", "member": member.to_string(), "attempts": [attempt] });
    let (status, _) = report(&one.opus, Callback::RunnerExited, &gone.to_string()).await;
    assert_eq!(status, 200);
    assert!(!matches!(other.stands(run).await, RunState::Ended(_)));
}
