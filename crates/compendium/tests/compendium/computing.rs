// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Going through what an entry is takes a processor for long, so it is done
//! where nobody else waits, and for few at a time.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use compendium::Shipped;
use compendium::ops::{
    BuildCompile, BuildCompileArgs, BuildHandlers, EntryFork, EntryForkArgs, EntryHandlers,
    EntryInspect, EntryInspectArgs,
};
use compendium::testkit::FakeBuilds;
use prima::Refusal;
use prima::task::{BoxFuture, Computing, Tasks, Work};
use sanctum::testing::{AllowGate, Inline, Parts, athanor_of};
use tokio::time::timeout;

use crate::seed::scroll;
use crate::support::{Home, entry, me};

/// Whatever is to be computed, held until a test does it.
#[derive(Default)]
struct Held(Arc<Inline>, Mutex<VecDeque<Computing>>);

impl Tasks for Held {
    fn effect(&self, name: &'static str, work: BoxFuture<'static, ()>) {
        self.0.effect(name, work);
    }

    fn computes(&self, name: &'static str, work: Computing) {
        assert_eq!(name, "compendium.entry");
        self.1.lock().unwrap().push_back(work);
    }

    fn run(&self, name: &'static str, work: Work) {
        self.0.run(name, work);
    }
}

type Asked<'a> = BoxFuture<'a, Result<(), Refusal>>;

impl Held {
    fn count(&self) -> usize {
        self.1.lock().unwrap().len()
    }

    /// Does the one that has waited longest.
    fn next(&self) {
        let work = self.1.lock().unwrap().pop_front();
        work.unwrap()();
    }

    /// Has `asked` go on until so many are held, none of them being answered,
    /// and a while longer.
    async fn holds(&self, count: usize, asked: &mut [Asked<'_>]) {
        let goes_on = async |asked: &mut [Asked<'_>]| {
            for one in asked {
                let answer = timeout(Duration::from_millis(5), one).await;
                assert!(answer.is_err(), "{answer:?}");
            }
        };
        let reaches = async {
            while self.count() < count {
                goes_on(asked).await;
            }
        };
        let within = Duration::from_secs(20);
        timeout(within, reaches)
            .await
            .expect("they are gone through");
        for _ in 0..4 {
            goes_on(asked).await;
        }
        assert_eq!(self.count(), count);
    }
}

/// Two are gone through at once, whoever asks for what, and one whose asker is
/// gone is one of them until it is done.
#[tokio::test]
async fn an_entry_is_gone_through_beside_everything_else() {
    let held = Arc::new(Held::default());
    let parts = Parts {
        tasks: held.clone(),
        ..Home::parts()
    };
    let builds = Arc::new(FakeBuilds::default());
    let home = Home::started_by(held.0.clone(), builds, parts, |parts| {
        AllowGate::default().sanctum(parts)
    });
    let named = entry("s:local.one:1.0.0");
    let root = scroll("one", "1.0.0", &[("SKILL.md", b"a")]);
    let shipped = Shipped::read(&root, &named).unwrap();
    assert_eq!(home.fill(athanor_of(me()), &[shipped]).await, Ok(1));
    let home = &home;
    let reads = || -> Asked<'_> {
        Box::pin(async {
            let args = EntryInspectArgs {
                entry: entry("s:local.one:1.0.0"),
                after: None,
                digest: None,
                file: Some("SKILL.md".to_owned()),
                from: None,
                functions: None,
                log: None,
            };
            let call = home.admit::<EntryInspect>(args).await;
            let read = EntryHandlers::inspect(&*home.compendium, call).await;
            read.map(drop)
        })
    };
    let forks: Asked<'_> = Box::pin(async {
        let args = EntryForkArgs {
            entry: entry("s:local.one"),
            into: entry("s:local.mine"),
        };
        let call = home.admit::<EntryFork>(args).await;
        let forked = EntryHandlers::fork(&*home.compendium, call).await;
        forked.map(drop)
    });

    let mut asked = vec![reads(), reads(), forks];
    held.holds(2, &mut asked).await;
    // Whoever asked for the first is gone, and it is still gone through.
    drop(asked.remove(0));
    held.holds(2, &mut asked).await;
    held.next();
    held.holds(2, &mut asked).await;
    held.next();
    assert_eq!(asked.remove(0).await, Ok(()));
    held.next();
    assert_eq!(asked.remove(0).await, Ok(()));

    // So is what a build made, or a scroll that is its own source.
    let source = r#"{"name":"mine","publisher":"local","version":"1.1.0","scroll":{}}"#;
    let made = home.write("s:local.mine", 1, &[("cyfr-manifest.json", source)]);
    made.await.unwrap();
    let args = BuildCompileArgs {
        entry: entry("s:local.mine"),
        libraries: None,
    };
    let call = home.admit::<BuildCompile>(args).await;
    BuildHandlers::compile(&*home.compendium, call)
        .await
        .unwrap();
    let mut builds: Vec<Asked<'_>> = vec![Box::pin(async {
        home.tasks.settle().await;
        Ok(())
    })];
    held.holds(1, &mut builds).await;
    held.next();
    assert_eq!(builds.remove(0).await, Ok(()));
    home.activate("s:local.mine:1.1.0").await.unwrap();
}
