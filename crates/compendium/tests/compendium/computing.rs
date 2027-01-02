// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Going through what an entry is takes a processor for long, so it is done
//! where nobody else waits, and for few at a time.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use compendium::Shipped;
use compendium::ops::registry::Registry;
use compendium::ops::{
    BuildCompile, BuildCompileArgs, BuildHandlers, EntryFork, EntryForkArgs, EntryHandlers,
    EntryInspect, EntryInspectArgs,
};
use compendium::testkit::{FakeBuilds, chooses};
use prima::Refusal;
use prima::task::{BoxFuture, Computing, Tasks, Work};
use sanctum::testing::{AllowGate, FakeCustody, Inline, Parts, athanor_of, people, person};
use tokio::time::timeout;

use crate::registry::{AT, credential, published, pull, pull_as, settle};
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
        self.reaches(asked, || self.count() >= count).await;
        assert_eq!(self.count(), count);
    }

    /// The same until it is `there`.
    async fn reaches(&self, asked: &mut [Asked<'_>], there: impl Fn() -> bool) {
        let goes_on = async |asked: &mut [Asked<'_>]| {
            for one in asked {
                let answer = timeout(Duration::from_millis(5), one).await;
                assert!(answer.is_err(), "{answer:?}");
            }
        };
        let reaches = async {
            while !there() {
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
    }

    /// What `asked` is answered once all of it was computed, and how often it
    /// had to be.
    async fn does(&self, mut asked: Asked<'_>) -> (Result<(), Refusal>, usize) {
        let mut computed = 0;
        let answers = async {
            loop {
                if let Ok(answer) = timeout(Duration::from_millis(5), &mut asked).await {
                    return answer;
                }
                while self.count() > 0 {
                    self.next();
                    computed += 1;
                }
            }
        };
        let answer = timeout(Duration::from_secs(20), answers).await;
        (answer.expect("it is answered"), computed)
    }

    /// A home whose computing is held here.
    fn home(self: &Arc<Self>, parts: Parts) -> Home {
        let parts = Parts {
            tasks: self.clone(),
            ..parts
        };
        let builds = Arc::new(FakeBuilds::default());
        Home::started_by(self.0.clone(), builds, parts, |parts| {
            AllowGate::default().sanctum(parts)
        })
    }
}

/// A call to read `file` of `named`, or to list what its source holds.
fn reads<'a>(home: &'a Home, named: &str, file: Option<&str>) -> Asked<'a> {
    let args = EntryInspectArgs {
        entry: entry(named),
        after: None,
        digest: None,
        file: file.map(str::to_owned),
        from: None,
        functions: None,
        log: None,
        release: None,
        webhook: None,
    };
    Box::pin(async move {
        let call = home.admit::<EntryInspect>(args).await;
        let read = EntryHandlers::inspect(&*home.compendium, call).await;
        read.map(drop)
    })
}

/// Two are gone through at once, whoever asks for what, and one whose asker is
/// gone is one of them until it is done.
#[tokio::test]
async fn an_entry_is_gone_through_beside_everything_else() {
    let held = Arc::new(Held::default());
    let home = held.home(Home::parts());
    let named = entry("s:local.one:1.0.0");
    let root = scroll("one", "1.0.0", &[("SKILL.md", b"a")]);
    let shipped = Shipped::read(&root, &named).unwrap();
    assert_eq!(home.fill(athanor_of(me()), &[shipped]).await, Ok(1));
    let home = &home;
    let version = || reads(home, "s:local.one:1.0.0", Some("SKILL.md"));
    let forks: Asked<'_> = Box::pin(async {
        let args = EntryForkArgs {
            entry: entry("s:local.one"),
            into: entry("s:local.mine"),
        };
        let call = home.admit::<EntryFork>(args).await;
        let forked = EntryHandlers::fork(&*home.compendium, call).await;
        forked.map(drop)
    });

    let mut asked = vec![version(), version(), forks];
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

    // A source is read, listed and written in the same places.
    let source = || reads(home, "s:local.mine", Some("SKILL.md"));
    let lists = || reads(home, "s:local.mine", None);
    let mut asked = vec![version(), version(), source(), lists()];
    held.holds(2, &mut asked).await;
    for one in asked {
        assert_eq!(held.does(one).await.0, Ok(()));
    }
    for one in [source(), lists()] {
        assert_eq!(held.does(one).await, (Ok(()), 1));
    }
    let manifest = r#"{"name":"mine","publisher":"local","version":"1.1.0","scroll":{}}"#;
    let writes: Asked<'_> = Box::pin(async {
        let files = [("cyfr-manifest.json", manifest)];
        home.write("s:local.mine", 1, &files).await.map(drop)
    });
    assert_eq!(held.does(writes).await, (Ok(()), 1));

    // So is it read to be built, and what a build made, or a scroll that is its
    // own source, is gone through there.
    let orders: Asked<'_> = Box::pin(async {
        let args = BuildCompileArgs {
            entry: entry("s:local.mine"),
            libraries: None,
        };
        let call = home.admit::<BuildCompile>(args).await;
        let ordered = BuildHandlers::compile(&*home.compendium, call).await;
        ordered.map(drop)
    });
    assert_eq!(held.does(orders).await, (Ok(()), 1));
    let builds: Asked<'_> = Box::pin(async {
        home.tasks.settle().await;
        Ok(())
    });
    assert_eq!(held.does(builds).await, (Ok(()), 2));
    home.activate("s:local.mine:1.1.0").await.unwrap();
}

/// What a registry sends of a version is held for two pulls of one person at once, and
/// is checked where it is gone through. One more of theirs takes nothing of the kind
/// before one of them is done, and keeps nobody else from theirs.
#[tokio::test]
async fn what_registries_send_is_held_for_few_at_a_time_and_for_each_person() {
    const NAMED: &str = "r:alice.weather:1.0.0";
    let (mut shelf, _) = published().await;
    let parts = shelf.parts("1.0.0");
    let mut custody = FakeCustody::default();
    // Two of them wait for their layers until the first two are done.
    let (manifest, layers) = parts.split_at(1);
    for sent in [&parts[..], &parts, manifest, manifest, &parts] {
        custody = shelf.pull(custody, "1.0.0", sent);
    }
    for _ in 0..2 {
        custody = shelf.sends(custody, layers);
    }
    let held = Arc::new(Held::default());
    let home = held.home(Parts {
        custody: custody.custody(),
        ..Home::parts()
    });
    settle(&home, Vec::new()).await;
    // One person has no more than four open, and the fifth is another's.
    let other = people().seated[1];
    let used = Registry {
        address: AT.to_owned(),
        credential: Some(credential()),
    };
    chooses(&home.compendium, athanor_of(other), vec![used]).await;
    let (home, other) = (&home, &person(other));
    let pulls =
        |who| -> Asked<'_> { Box::pin(async move { pull_as(home, who, NAMED).await.map(drop) }) };
    let mut asked = Vec::new();
    // Each asks for its tag, its image, its manifest and its three layers, and one
    // that has to wait for none of the last.
    for (who, sent) in [
        (&home.me, 6),
        (&home.me, 12),
        (&home.me, 15),
        (&home.me, 18),
        (other, 24),
    ] {
        asked.push(pulls(who));
        held.reaches(&mut asked, || custody.asked().len() >= sent)
            .await;
        assert_eq!(custody.asked().len(), sent);
    }
    assert_eq!(held.count(), 2);
    for one in asked {
        assert_eq!(held.does(one).await.0, Ok(()));
    }
    assert_eq!(custody.asked().len(), 30);

    // A layer that is another's is found to be where it is gone through.
    for part in &parts[1..] {
        shelf.lies(*part);
        let custody = shelf.pull(FakeCustody::default(), "1.0.0", &parts);
        shelf.lies(*part);
        let held = Arc::new(Held::default());
        let home = held.home(Parts {
            custody: custody.custody(),
            ..Home::parts()
        });
        settle(&home, Vec::new()).await;
        let pulled = Box::pin(async { pull(&home, NAMED).await.map(drop) });
        let (answer, computed) = held.does(pulled).await;
        assert_eq!(answer.unwrap_err().reason.as_str(), "registry_digest_wrong");
        assert_eq!(computed, 1);
    }
}
