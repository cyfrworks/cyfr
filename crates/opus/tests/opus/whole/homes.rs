// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Two homes on one Locus, whose people have the same ids: what each has
//! there is its own, and what becomes of one is nothing to the other.

use compendium::{BuildRefusal, BuildRunner};
use opus::testkit::Hosts;
use opus::testkit::locus::builds::Reply;
use opus::testkit::locus::homes::Homes;
use opus::testkit::locus::pool::{Of, has, reads};
use prima::Class;
use prima::entry::EntryKind;
use prima::locus::pool::HolderKind;

use super::*;
use crate::builds::{made, order};
use crate::usage::told;

/// What each of the two shares with its Locus.
const SECRETS: [[u8; 32]; 2] = [[3; 32], [4; 32]];

fn ids() -> [HomeId; 2] {
    [HomeId::mint([1; 10]), HomeId::mint([2; 10])]
}

/// One Locus, and the two homes it has.
async fn two() -> (FakeLocus, [Home; 2]) {
    let homes = Homes::of(ids().into_iter().zip(SECRETS));
    let locus = FakeLocus::of(homes, Hosts::default()).await;
    let [one, other] = ids();
    let homes = [Home::of(one, &locus).await, Home::of(other, &locus).await];
    assert_eq!(homes[0].me, homes[1].me);
    (locus, homes)
}

impl Home {
    fn id(&self) -> HomeId {
        self.sanctum.store().home()
    }

    /// Opens a terminal of a program of its person's that keeps a folder.
    async fn opens_a_shell(&self) {
        let shell = json!({
            "program": "shell", "way": "terminal", "command": "the-shell",
            "folder": { "kept": { "megabytes": 64 } },
        });
        self.does::<ProgramCreate>(shell, |opus, call| {
            Box::pin(async move { ProgramHandlers::create(&*opus, call).await })
        })
        .await;
        let open = json!({ "program": "shell", "act": { "open": { "columns": 80, "rows": 24 } } });
        self.does::<ProgramSession>(open, |opus, call| {
            Box::pin(async move { ProgramHandlers::session(&*opus, call).await })
        })
        .await;
    }

    /// What its person is told of today: each kind of work, and its amount.
    async fn used(&self) -> Vec<(&'static str, u64)> {
        let args = json!({ "days": 1 });
        let (yours, others) = told(&self.sanctum, &self.opus, &person(self.me), args).await;
        assert!(others.is_empty());
        let yours = yours.into_iter().map(|(_, kind, amount)| (kind, amount));
        yours.collect()
    }
}

#[tokio::test]
async fn what_a_home_runs_and_builds_is_its_own() {
    let (locus, homes) = two().await;
    locus.plays(HTTP, |guest| async move {
        let called = guest.called_with();
        guest.returns(&called).await.ok();
    });
    // Both are asked for before either is over.
    let mut runs = Vec::new();
    for (home, of) in homes.iter().zip(["one", "other"]) {
        runs.push((home, of, home.starts(json!({ "url": of })).await));
    }
    for (home, of, run) in &runs {
        let RunEnd::Completed(called) = home.ends(*run).await else {
            panic!("it returned")
        };
        assert!(json::write(&called).contains(&format!("\"{of}\"")));
    }
    let given = runs
        .iter()
        .map(|(home, _, run)| format!("{}/{run}", home.id()));
    assert_eq!(locus.given(), given.collect::<Vec<_>>());

    for home in &homes {
        locus.builds().replies(Reply::built(made()));
        let builds = locus.builds().client(home.id());
        assert!(builds.run(order(EntryKind::Reagent)).await.is_ok());
        let ordered = locus.builds().ordered().await.unwrap();
        // The two have an athanor of one name.
        assert_eq!(ordered.home, home.id());
        assert_eq!(ordered.athanor, athanor_of(home.me).to_string());
    }
}

#[tokio::test]
async fn a_program_of_a_home_and_what_it_keeps_are_its_own() {
    let (locus, homes) = two().await;
    for (nth, home) in homes.iter().enumerate() {
        home.opens_a_shell().await;
        for (at, home) in homes.iter().enumerate() {
            let its = locus.backends().of(home.id());
            let count = usize::from(at <= nth);
            assert_eq!((its.running().len(), its.kept().len()), (count, count));
        }
    }
    let [one, other] = homes.map(|home| locus.backends().of(home.id()));
    let (one, other) = (one.running().remove(0).1, other.running().remove(0).1);
    assert_eq!(one.of.owner.athanor, other.of.owner.athanor);
}

/// Each role is asked by both, and answers each of its own alone: the page of
/// one ends where nothing of its own follows, whatever does of the other's.
#[tokio::test]
async fn what_a_home_used_is_told_to_that_home_alone() {
    let (locus, homes) = two().await;
    let pools = [locus.runs(), locus.builds().pool(), locus.backends().pool()];
    let kinds = [HolderKind::Run, HolderKind::Build, HolderKind::Program];
    let counts = |home: &Home, amounts: [u64; 3]| {
        let day = home.sanctum.store().now().0 / (24 * 60 * 60 * 1_000);
        for ((pool, kind), amount) in pools.iter().zip(kinds).zip(amounts) {
            let of = Of::one(home.id(), athanor_of(home.me), day, kind);
            pool.counts(of, amount * 1_000);
        }
    };
    let [one, other] = &homes;
    for home in &homes {
        has(&home.opus, home.me).await.unwrap();
    }
    counts(one, [3, 2, 1]);
    counts(other, [60, 50, 40]);
    counts(other, [90, 80, 70]);
    for home in &homes {
        reads(&home.opus).await;
    }
    assert_eq!(one.used().await, [("run", 3), ("build", 2), ("program", 1)]);
    let of_the_other = [("run", 90), ("build", 80), ("program", 70)];
    assert_eq!(other.used().await, of_the_other);
    reads(&one.opus).await;
    for pool in pools {
        assert_eq!(pool.asked(), [0, 0, 1]);
    }
}

/// Whoever runs the machine takes a home from its Locus, or gives it another
/// secret there: to that home nothing runs just now, whatever it asks for,
/// and the other goes on. It is on it again once the Locus knows it.
#[tokio::test]
async fn a_home_its_locus_knows_no_more_is_told_so_and_another_goes_on() {
    let (locus, homes) = two().await;
    locus.plays(HTTP, |guest| async move {
        guest.returns(&Value::Null).await.ok();
    });
    let [one, other] = &homes;
    let builds = [one, other].map(|home| locus.builds().client(home.id()));
    // How a run and a build of each come out.
    let ran = async |nth: usize| {
        let run = homes[nth].starts(json!({})).await;
        let ran = homes[nth].ends(run).await.returned().map(drop);
        ran.map_err(|why| (why.class, why.reason.as_str().to_owned()))
    };
    let built = async |nth: usize| {
        locus.builds().replies(Reply::built(made()));
        builds[nth].run(order(EntryKind::Reagent)).await.map(drop)
    };
    // A run that was given out as the stream ended may have gone on, so what
    // is asked is whether one comes to be `expected`.
    let until = async |expected: Result<(), (Class, String)>| {
        let comes = async {
            while ran(0).await != expected {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        };
        let comes = tokio::time::timeout(Duration::from_secs(20), comes).await;
        assert!(comes.is_ok(), "no run comes to {expected:?}");
    };
    assert_eq!((ran(0).await, built(0).await), (Ok(()), Ok(())));
    let change: [&dyn Fn(HomeId); 3] = [
        &|home| locus.homes().forgets(home),
        &|home| locus.homes().has(home, [9; 32]),
        &|home| locus.homes().says_nothing_of(home),
    ];
    for changes in change {
        changes(one.id());
        assert_eq!(built(0).await, Err(BuildRefusal::Unavailable));
        until(Err((Class::Unavailable, "locus_unavailable".to_owned()))).await;
        assert_eq!((ran(1).await, built(1).await), (Ok(()), Ok(())));
        locus.homes().has(one.id(), SECRETS[0]);
        until(Ok(())).await;
        assert_eq!(built(0).await, Ok(()));
    }
}
