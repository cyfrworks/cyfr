// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What stood on the version of an entry that ran, once another version runs
//! or the entry is gone. Compendium owes word of it and Sanctum ends it, each
//! with its own declaration of what the word says.

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use arca::{AthanorRead, Delivery, Lane};
use compendium::ops::{
    EntryActivate, EntryActivateAnswer, EntryActivateArgs, EntryDeactivate, EntryDeactivateArgs,
    EntryHandlers, EntryRemove, EntryRemoveArgs,
};
use compendium::ports::Facts;
use compendium::testkit::{FakeBuilds, fill};
use compendium::{Compendium, EntryActivated, EntryDeactivated, EntryRemoved, Shipped};
use prima::digest::Digest;
use prima::entry::EntryKind;
use prima::{Actor, AthanorId, CardId, EntryRef, Generation, Operation, Refusal, RunId};
use sanctum::cards::{Checked, Line, LineKind};
use sanctum::ops::system::Verdict;
use sanctum::ops::{SystemSettle, SystemSettleArgs};
use sanctum::testing::{
    Directory, LiveGate, NoQuota, Outside, Parts, alice, athanor_kept, card_state, entry_changed,
    numbered,
};
use sanctum::{Admitted, Caller, EntryFacts, Execution, ExecutionFences, RawCall, Sanctum};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};

use crate::seed::{release, scroll, signs_in, tincture};
use crate::support::entry;

/// Every run goes on.
struct UnderWay;

impl ExecutionFences for UnderWay {
    fn holds(&self, _: &AthanorRead<'_, '_>, execution: Execution) -> Result<bool, Refusal> {
        Ok(matches!(execution, Execution::Run { .. }))
    }
}

/// `named`, at its version, as a release ships it.
fn shipped(named: &str) -> Shipped {
    let named = entry(named);
    let (name, version) = (named.name(), named.version().unwrap());
    let root = match named.kind {
        EntryKind::Reagent => release("activation", name, version, ""),
        EntryKind::Tincture => tincture(name, version),
        EntryKind::Scroll => scroll(name, version, &[("SKILL.md", version.as_bytes())]),
    };
    Shipped::read(&root, &named).unwrap()
}

/// What one version of an entry was given while it ran.
struct Given {
    entry: EntryRef,
    manifest: Digest,
    open: CardId,
    left: CardId,
}

/// How that stands.
#[derive(Debug, PartialEq, Eq)]
struct Stands {
    open: &'static str,
    left: &'static str,
    /// What its code is told where its person said "always".
    always: &'static str,
}

/// All that it was given.
const ALL: Stands = Stands {
    open: "open",
    left: "left",
    always: "allowed",
};

const NOTHING: Stands = Stands {
    open: "withdrawn",
    left: "withdrawn",
    always: "asked",
};

/// A home whose Gate decides by its own rows and whose every run goes on, and
/// somebody signed in to it.
struct Live {
    sanctum: Arc<Sanctum>,
    compendium: Arc<Compendium>,
    alice: Caller,
}

impl Live {
    async fn new() -> Self {
        let parts = Parts {
            entries: Arc::new(Facts),
            fences: Arc::new(UnderWay),
            directory: Arc::new(Directory::holding(&[&alice()])),
            catalog: compendium::ops::declare(sanctum::ops::declare(prima::Catalog::default())),
            ..Parts::default()
        };
        let sanctum = Arc::new(LiveGate.sanctum(parts.with_domains(&[compendium::DOMAIN])));
        let (builds, quota) = (Arc::new(FakeBuilds::default()), Arc::new(NoQuota));
        let compendium = Compendium::new(
            sanctum.clone(),
            builds,
            Arc::new(Outside::default()),
            quota,
            Vec::new(),
        );
        let alice = signs_in(&sanctum, &alice()).await;
        Self {
            sanctum,
            compendium: Arc::new(compendium),
            alice,
        }
    }

    async fn athanor(&self) -> AthanorId {
        athanor_kept(&self.sanctum, self.alice.person().unwrap()).await
    }

    async fn holds(&self, named: &str) {
        let athanor = self.athanor().await;
        let filled = fill(&self.compendium, athanor, &[shipped(named)]).await;
        assert_eq!(filled.unwrap().len(), 1);
    }

    /// The manifest the Gate is told `named` has.
    async fn manifest(&self, named: &str) -> Digest {
        let (athanor, named) = (self.athanor().await, entry(named));
        let read = self.sanctum.store().read(move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            Facts.manifest(&tx.athanor(&grant), &named)
        });
        read.await.unwrap().unwrap()
    }

    async fn admitted<O: Operation<Args: Serialize>>(&self, args: O::Args) -> Admitted<O> {
        let raw = RawCall::of(&args).unwrap();
        let admitted = self.sanctum.gate().admit(&self.alice, raw).await;
        admitted.unwrap_or_else(|why| panic!("{}: {why}", O::NAME))
    }

    /// A run of `entry`'s code asks to reach `host`.
    async fn asks(&self, entry: &EntryRef, manifest: Digest, host: &str) -> Checked {
        static RUNS: AtomicU64 = AtomicU64::new(0);
        let run = RunId::mint(1, numbered(RUNS.fetch_add(1, Ordering::Relaxed)));
        let line = Line {
            by: Actor::Run {
                id: run,
                principal: self.alice.person().unwrap(),
            },
            fence: Generation::FIRST,
            number: 1,
            manifest,
            entry: Some(entry.clone()),
            digest: Digest::of(host.as_bytes()),
            kind: LineKind::Http {
                host: host.to_owned(),
            },
            facts: Vec::new(),
            until: None,
        };
        let cards = self.sanctum.cards();
        let store = self.sanctum.store();
        let checked = store.write(Lane::Normal, move |tx| cards.check(tx, line));
        checked.await.unwrap()
    }

    async fn raises(&self, entry: &EntryRef, manifest: Digest, host: &str) -> CardId {
        match self.asks(entry, manifest, host).await {
            Checked::Asked(card) => card,
            Checked::Allowed(_) => panic!("{entry} was allowed {host}"),
            Checked::Refused(why) => panic!("{entry}: {why}"),
        }
    }

    /// The version of `named` that runs was told "always" once, and waits for
    /// two answers, one of which was left for its person.
    async fn gives(&self, named: &str) -> Given {
        let (entry, manifest) = (entry(named), self.manifest(named).await);
        let always = SystemSettleArgs {
            card: self.raises(&entry, manifest, "always.example").await,
            revision: 0,
            signed: None,
            verdict: Verdict::AllowAlways,
        };
        let call = self.admitted::<SystemSettle>(always).await;
        let _ = self.sanctum.cards().settle(call).await.unwrap();
        let open = self.raises(&entry, manifest, "open.example").await;
        let left = self.raises(&entry, manifest, "left.example").await;
        let (cards, store) = (self.sanctum.cards(), self.sanctum.store());
        let leaves = store.write(Lane::Normal, move |tx| cards.leave(tx, left));
        leaves.await.unwrap();
        Given {
            entry,
            manifest,
            open,
            left,
        }
    }

    async fn stands(&self, given: &Given) -> Stands {
        let asked = self.asks(&given.entry, given.manifest, "always.example");
        Stands {
            open: card_state(&self.sanctum, given.open).await,
            left: card_state(&self.sanctum, given.left).await,
            always: match asked.await {
                Checked::Allowed(_) => "allowed",
                Checked::Asked(_) => "asked",
                Checked::Refused(_) => "refused",
            },
        }
    }

    async fn activates(&self, named: &str) {
        let args = EntryActivateArgs {
            entry: entry(named),
            changes: None,
        };
        let call = self.admitted::<EntryActivate>(args).await;
        let activated = EntryHandlers::activate(&*self.compendium, call).await;
        let activated = activated.unwrap();
        assert!(matches!(activated, EntryActivateAnswer::Activated { .. }));
    }

    async fn switches_off(&self, named: &str) {
        let args = EntryDeactivateArgs {
            entry: entry(named),
        };
        let call = self.admitted::<EntryDeactivate>(args).await;
        let off = EntryHandlers::deactivate(&*self.compendium, call).await;
        drop(off.unwrap());
    }

    async fn removes(&self, named: &str) {
        let args = EntryRemoveArgs {
            entry: entry(named),
        };
        let call = self.admitted::<EntryRemove>(args).await;
        let removed = EntryHandlers::remove(&*self.compendium, call).await;
        drop(removed.unwrap());
    }

    /// A newer release ships `named`, and the athanor follows it.
    async fn follows(&self, named: &str) {
        let athanor = self.athanor().await;
        let (compendium, ships) = (self.compendium.clone(), [shipped(named)]);
        let staged = compendium.seed().stage(athanor, &ships).await.unwrap();
        let followed = self.sanctum.store().write(Lane::Normal, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            compendium.seed().follow(tx, &grant, &ships, staged)
        });
        assert_eq!(followed.await.unwrap().len(), 1);
    }

    /// Sanctum hears all that Compendium owes it: so many records.
    async fn hears(&self) -> usize {
        let mut heard = 0;
        loop {
            match entry_changed(&self.sanctum).await.unwrap() {
                Delivery::Passed(_) => heard += 1,
                Delivery::Idle => return heard,
                other => panic!("{other:?}"),
            }
        }
    }
}

const KINDS: [&str; 3] = ["r", "t", "s"];

/// Its person chooses another version or none, a release ships one, or the
/// entry is removed: nothing the code that ran was given is there for anyone, and
/// what other entries were given is as it was.
#[tokio::test]
async fn what_a_version_was_given_ends_when_it_runs_no_more() {
    for how in ["chosen", "shipped", "switched off", "removed"] {
        let home = Live::new().await;
        let (mut over, mut beside) = (Vec::new(), Vec::new());
        for kind in KINDS {
            for (name, given) in [("over", &mut over), ("beside", &mut beside)] {
                let named = format!("{kind}:local.{name}");
                home.holds(&format!("{named}:1.0.0")).await;
                given.push(home.gives(&named).await);
            }
        }
        home.hears().await;
        for given in over.iter().chain(&beside) {
            assert_eq!(home.stands(given).await, ALL, "{}", given.entry);
        }

        for kind in KINDS {
            let named = format!("{kind}:local.over");
            let next = format!("{named}:2.0.0");
            match how {
                "chosen" => {
                    home.holds(&next).await;
                    home.activates(&next).await;
                }
                "shipped" => home.follows(&next).await,
                "switched off" => home.switches_off(&named).await,
                _ => home.removes(&named).await,
            }
        }
        assert_eq!(home.hears().await, KINDS.len(), "{how}");
        for given in &over {
            let stands = home.stands(given).await;
            assert_eq!(stands, NOTHING, "{how}: {}", given.entry);
        }
        for given in &beside {
            let stands = home.stands(given).await;
            assert_eq!(stands, ALL, "{how}: {}", given.entry);
        }

        // What runs from here on was told nothing: another version, or the
        // very one that was removed or switched off, put back.
        for given in &over {
            let named = given.entry.to_string();
            match how {
                "removed" => home.holds(&format!("{named}:1.0.0")).await,
                "switched off" => home.activates(&format!("{named}:1.0.0")).await,
                _ => {}
            }
            let manifest = home.manifest(&named).await;
            let is_the_same = matches!(how, "removed" | "switched off");
            assert_eq!(manifest == given.manifest, is_the_same, "{named}");
            home.raises(&given.entry, manifest, "always.example").await;
        }
    }
}

/// Choosing the version that runs already changes nothing of what it was
/// given, though its person chose it from then on.
#[tokio::test]
async fn a_version_that_is_chosen_again_keeps_what_it_was_given() {
    let home = Live::new().await;
    for kind in KINDS {
        let named = format!("{kind}:local.kept");
        home.holds(&format!("{named}:1.0.0")).await;
        let given = home.gives(&named).await;
        home.hears().await;
        for _ in 0..2 {
            home.activates(&format!("{named}:1.0.0")).await;
            assert_eq!(home.hears().await, 0);
            assert_eq!(home.stands(&given).await, ALL, "{named}");
        }
    }
}

/// `said`, as Sanctum reads it. It reads nothing that says less, or more.
fn read<T: DeserializeOwned>(said: &impl Serialize) -> T {
    let said = serde_json::to_value(said).unwrap();
    let reads = |said: Value| serde_json::from_value::<T>(said);
    let members = said.as_object().unwrap();
    for member in members.keys() {
        let mut less = members.clone();
        less.remove(member);
        assert!(reads(less.into()).is_err(), "it reads without {member}");
    }
    let mut more = members.clone();
    more.insert("more".to_owned(), json!(null));
    assert!(reads(more.into()).is_err(), "it reads with more");
    reads(said).unwrap()
}

#[test]
fn sanctum_reads_all_that_compendium_says_of_an_entry() {
    let [manifest, before] = ["now", "before"].map(|text| Digest::of(text.as_bytes()));
    for replaced in [None, Some(before)] {
        let owed = EntryActivated {
            entry: entry("r:local.kept:2.0.0"),
            manifest,
            replaced,
        };
        let sanctum::EntryActivated {
            entry,
            manifest,
            replaced,
        } = read(&owed);
        let heard = EntryActivated {
            entry,
            manifest,
            replaced,
        };
        assert_eq!(heard, owed);
    }
    let owed = EntryRemoved {
        entry: entry("r:local.kept"),
        manifests: vec![manifest, before],
    };
    let off = EntryDeactivated {
        entry: entry("r:local.kept"),
        manifest,
    };
    let heard = read::<sanctum::EntryDeactivated>(&off);
    assert_eq!((heard.entry, heard.manifest), (off.entry, off.manifest));
    let sanctum::EntryRemoved { entry, manifests } = read(&owed);
    assert_eq!(EntryRemoved { entry, manifests }, owed);
}
