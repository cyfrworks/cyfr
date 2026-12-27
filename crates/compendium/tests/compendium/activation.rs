// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What stood on the version of an entry that ran, once another version runs
//! or the entry is gone. Compendium owes word of it and Sanctum ends it, each
//! with its own declaration of what the word says.

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use arca::{AthanorRead, Delivery, Lane};
use compendium::ops::{
    EntryActivate, EntryActivateAnswer, EntryActivateArgs, EntryHandlers, EntryRemove,
    EntryRemoveArgs,
};
use compendium::ports::Facts;
use compendium::testkit::fill;
use compendium::{EntryActivated, EntryRemoved, Shipped};
use prima::digest::Digest;
use prima::entry::EntryKind;
use prima::{Actor, CardId, EntryRef, FrameId, Generation, Operation, Refusal, RunId};
use sanctum::cards::{Checked, Line, LineKind};
use sanctum::ops::system::Verdict;
use sanctum::ops::{SystemSettle, SystemSettleArgs};
use sanctum::testing::{card_state, entry_changed, numbered};
use sanctum::{Admitted, EntryFacts, Execution, ExecutionFences};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};

use crate::frames::{Live, raw};
use crate::seed::{release, tincture};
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
    };
    Shipped::read(&root, &named).unwrap()
}

/// What one version of an entry was given while it ran.
struct Given {
    entry: EntryRef,
    manifest: Digest,
    /// Of a tincture, which alone has a page.
    frame: Option<FrameId>,
    open: CardId,
    left: CardId,
}

/// How that stands.
#[derive(Debug, PartialEq, Eq)]
struct Stands {
    /// Whether its frame is entered.
    frame: Option<bool>,
    open: &'static str,
    left: &'static str,
    /// What its code is told where its person said "always".
    always: &'static str,
}

impl Given {
    fn all(&self) -> Stands {
        Stands {
            frame: self.frame.map(|_| true),
            open: "open",
            left: "left",
            always: "allowed",
        }
    }

    fn nothing(&self) -> Stands {
        Stands {
            frame: self.frame.map(|_| false),
            open: "withdrawn",
            left: "withdrawn",
            always: "asked",
        }
    }
}

impl Live {
    async fn holds(&self, named: &str) {
        let athanor = self.athanor(&self.alice).await;
        let filled = fill(&self.compendium, athanor, &[shipped(named)]).await;
        assert_eq!(filled.unwrap().len(), 1);
    }

    /// The manifest the Gate is told `named` has.
    async fn manifest(&self, named: &str) -> Digest {
        let (athanor, named) = (self.athanor(&self.alice).await, entry(named));
        let read = self.sanctum.store().read(move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            Facts.manifest(&tx.athanor(&grant), &named)
        });
        read.await.unwrap().unwrap()
    }

    async fn admitted<O: Operation<Args: Serialize>>(&self, args: O::Args) -> Admitted<O> {
        let admitted = self.sanctum.gate().admit(&self.alice, raw(&args)).await;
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

    /// The version of `named` that runs is shown in a frame, was told
    /// "always" once, and waits for two answers, one of which was left for
    /// its person.
    async fn gives(&self, named: &str) -> Given {
        let (entry, manifest) = (entry(named), self.manifest(named).await);
        let frame = match entry.kind {
            EntryKind::Tincture => Some(self.open(named, None).await.unwrap().0),
            EntryKind::Reagent => None,
        };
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
            frame,
            open,
            left,
        }
    }

    async fn enters(&self, frame: FrameId) -> bool {
        let frames = self.sanctum.frames();
        let store = self.sanctum.store();
        let entered = store.read(move |tx| frames.enter(tx, frame).map(drop));
        match entered.await {
            Ok(()) => true,
            Err(why) => {
                assert_eq!(why.reason.as_str(), "frame_not_found");
                false
            }
        }
    }

    async fn stands(&self, given: &Given) -> Stands {
        let asked = self.asks(&given.entry, given.manifest, "always.example");
        Stands {
            frame: match given.frame {
                Some(frame) => Some(self.enters(frame).await),
                None => None,
            },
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

    pub async fn removes(&self, named: &str) {
        let args = EntryRemoveArgs {
            entry: entry(named),
        };
        let call = self.admitted::<EntryRemove>(args).await;
        let removed = EntryHandlers::remove(&*self.compendium, call).await;
        drop(removed.unwrap());
    }

    /// A newer release ships `named`, and the athanor follows it.
    async fn follows(&self, named: &str) {
        let athanor = self.athanor(&self.alice).await;
        let (compendium, ships) = (self.compendium.clone(), [shipped(named)]);
        let staged = compendium.seed().stage(athanor, &ships).await.unwrap();
        let followed = self.sanctum.store().write(Lane::Normal, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            compendium.seed().follow(&tx.athanor(&grant), staged)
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

const KINDS: [&str; 2] = ["r", "t"];

/// Its person chooses another version, a release ships one, or the entry is
/// removed: nothing the code that ran was given is there for anyone, and
/// what other entries were given is as it was.
#[tokio::test]
async fn what_a_version_was_given_ends_when_it_runs_no_more() {
    for how in ["chosen", "shipped", "removed"] {
        let home = Live::with(Arc::new(UnderWay)).await;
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
            assert_eq!(home.stands(given).await, given.all(), "{}", given.entry);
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
                _ => home.removes(&named).await,
            }
        }
        assert_eq!(home.hears().await, KINDS.len(), "{how}");
        for given in &over {
            let stands = home.stands(given).await;
            assert_eq!(stands, given.nothing(), "{how}: {}", given.entry);
        }
        for given in &beside {
            let stands = home.stands(given).await;
            assert_eq!(stands, given.all(), "{how}: {}", given.entry);
        }

        // What runs from here on was told nothing: another version, or the
        // very one that was removed, put back.
        for given in &over {
            let named = given.entry.to_string();
            if how == "removed" {
                home.holds(&format!("{named}:1.0.0")).await;
            }
            let manifest = home.manifest(&named).await;
            assert_eq!(manifest == given.manifest, how == "removed", "{named}");
            home.raises(&given.entry, manifest, "always.example").await;
        }
    }
}

/// Choosing the version that runs already changes nothing of what it was
/// given, though its person chose it from then on.
#[tokio::test]
async fn a_version_that_is_chosen_again_keeps_what_it_was_given() {
    let home = Live::with(Arc::new(UnderWay)).await;
    for kind in KINDS {
        let named = format!("{kind}:local.kept");
        home.holds(&format!("{named}:1.0.0")).await;
        let given = home.gives(&named).await;
        home.hears().await;
        for _ in 0..2 {
            home.activates(&format!("{named}:1.0.0")).await;
            assert_eq!(home.hears().await, 0);
            assert_eq!(home.stands(&given).await, given.all(), "{named}");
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
    let sanctum::EntryRemoved { entry, manifests } = read(&owed);
    assert_eq!(EntryRemoved { entry, manifests }, owed);
}
