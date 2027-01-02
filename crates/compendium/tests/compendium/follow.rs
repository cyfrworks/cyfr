// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home in a file that one release after another opens, and what becomes of
//! the entries in its athanors.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use arca::testkit::{Clock, MARK, by_hand, clock, opening_in, read_by_hand, seated};
use arca::{
    BlobColumn, Domain, DomainSpec, HolderId, Lane, LeaseKeeper, Migration, Quota, ScopedTx,
    SearchIndex, Statements, StorageCeiling, Table, TableScope, Value,
};
use compendium::ops::{
    EntryActivate, EntryActivateArgs, EntryDeactivate, EntryDeactivateArgs, EntryFork,
    EntryForkArgs, EntryHandlers, EntryInspect, EntryInspectAnswer, EntryRemove, EntryRemoveArgs,
    EntrySearch, EntrySearchAnswer, EntrySearchArgs,
};
use compendium::ports::{Facts, Fences};
use compendium::testkit::FakeBuilds;
use compendium::{Compendium, Provenance, Shipped};
use prima::digest::Digest;
use prima::entry::EntryKind;
use prima::limits::CapacityCeiling;
use prima::task::BoxFuture;
use prima::{AthanorId, Class, Operation, PersonId, Reason, Refusal, ScopeId};
use sanctum::testing::{
    Directory, NoQuota, Outside, Parts, alice, archive, athanor_kept, athanor_of, deny, people,
    resident,
};
use sanctum::{Admitted, Caller, EntryFacts, Followed, Foundation, Sanctum, Unfollowed};
use serde::Serialize;

use crate::seed::{holding, release, scroll, signs_in, tincture};
use crate::support::{done, entry};

/// What each person may store, and who asked what that is.
struct Ceiling {
    /// What is answered of the person it is said of, and nothing of anybody
    /// else.
    of: Mutex<Option<(AthanorId, Result<u64, Refusal>)>>,
    asked: AtomicUsize,
}

impl Quota for Ceiling {
    fn ceiling(&self, payer: AthanorId) -> BoxFuture<'_, Result<StorageCeiling, Refusal>> {
        self.asked.fetch_add(1, Ordering::Relaxed);
        let of = self.of.lock().unwrap().clone();
        let of = of.filter(|(athanor, _)| *athanor == payer);
        Box::pin(async move {
            let ceiling = match of {
                None => CapacityCeiling::Unlimited,
                Some((_, ceiling)) => CapacityCeiling::At(ceiling?),
            };
            Ok(ceiling.into())
        })
    }
}

/// The folder of a home, gone when its test is.
struct Place(PathBuf, Clock);

impl Drop for Place {
    fn drop(&mut self) {
        drop(std::fs::remove_dir_all(&self.0));
    }
}

/// How many a release waits for the next opening in: whose person has no
/// room, and which the disk has none for.
fn waiting(followed: Followed) -> (usize, usize) {
    (followed.full, followed.unstored)
}

/// One opening of the home there.
struct Open {
    sanctum: Arc<Sanctum>,
    compendium: Arc<Compendium>,
    ceiling: Arc<Ceiling>,
    lease: LeaseKeeper,
}

impl Place {
    fn new() -> Self {
        static MADE: AtomicU64 = AtomicU64::new(0);
        let (process, made) = (std::process::id(), MADE.fetch_add(1, Ordering::Relaxed));
        let folder = Path::new(env!("CARGO_TARGET_TMPDIR"));
        Self(folder.join(format!("follow-{process}-{made}")), clock())
    }

    fn opens(&self, shipped: &[Shipped]) -> Open {
        self.opens_with(compendium::DOMAIN, shipped)
    }

    /// The same, whose tables of Compendium's are those `domain` declares.
    fn opens_with(&self, domain: DomainSpec, shipped: &[Shipped]) -> Open {
        let parts = Parts {
            entries: Arc::new(Facts),
            fences: Arc::new(Fences),
            directory: Arc::new(Directory::holding(&[&alice()])),
            catalog: compendium::ops::declare(sanctum::ops::declare(prima::Catalog::default())),
            ..Parts::default()
        };
        let parts = parts.with_domains(&[domain]);
        let opening = opening_in(&self.0, None, &parts.domains(), &self.1);
        let opening = opening.unwrap_or_else(|why| panic!("{why:?}"));
        let base = Foundation::new(opening.store, opening.cap);
        let sanctum = Arc::new(base.open(parts.ports()));
        let ceiling = Arc::new(Ceiling {
            of: Mutex::default(),
            asked: AtomicUsize::new(0),
        });
        let builds = Arc::new(FakeBuilds::default());
        let shipped = shipped.to_vec();
        let compendium = Compendium::new(
            sanctum.clone(),
            builds,
            Arc::new(Outside::default()),
            ceiling.clone(),
            shipped,
        );
        Open {
            sanctum,
            compendium: Arc::new(compendium),
            ceiling,
            lease: opening.lease,
        }
    }

    /// The home as `shipped` opens it, which every athanor follows, with
    /// `alice` at it.
    async fn followed(&self, shipped: &[Shipped]) -> (Open, Caller) {
        let open = self.opens(shipped);
        assert_eq!(open.follows().await.map(waiting), Ok((0, 0)));
        let alice = open.alice().await;
        (open, alice)
    }

    /// A home made by the release that ships `shipped`, with `alice` in it.
    async fn made(shipped: &[Shipped]) -> Self {
        let place = Self::new();
        let open = place.opens(shipped);
        open.alice().await;
        assert_eq!(open.follows().await.map(waiting), Ok((0, 0)));
        open.closes().await;
        place
    }

    /// The one number `sql` answers with.
    fn count(&self, sql: &str) -> u64 {
        read_by_hand(&self.0, sql)[0][0].1.parse().unwrap()
    }

    /// All that a follow could write of entries, and every blob there is.
    fn written(&self) -> Vec<Vec<Vec<(String, String)>>> {
        let tables = [
            "compendium_entries",
            "compendium_versions",
            "compendium_activations",
            "compendium_seeded",
            "compendium_shipped",
            "blobs",
        ];
        let sorted = |table| {
            let mut rows = read_by_hand(&self.0, &format!("SELECT * FROM {table}"));
            rows.sort();
            rows
        };
        tables.map(sorted).to_vec()
    }
}

impl Open {
    /// What a home does of it as it opens.
    async fn follows(&self) -> Result<Followed, Unfollowed> {
        let owed = self.compendium.seed().owes().await?;
        self.compendium.seed().brings(&owed).await
    }

    async fn closes(self) {
        drop((self.sanctum, self.compendium));
        self.lease.release().await.unwrap();
    }

    async fn alice(&self) -> Caller {
        signs_in(&self.sanctum, &alice()).await
    }

    fn ceiling_of(&self, athanor: AthanorId, ceiling: Result<u64, Refusal>) {
        *self.ceiling.of.lock().unwrap() = Some((athanor, ceiling));
    }

    async fn athanor(&self, of: &Caller) -> AthanorId {
        athanor_kept(&self.sanctum, of.person().unwrap()).await
    }

    async fn admit<O: Operation<Args: Serialize>>(
        &self,
        by: &Caller,
        args: O::Args,
    ) -> Admitted<O> {
        let raw = sanctum::RawCall::of(&args).unwrap();
        let admitted = self.sanctum.gate().admit(by, raw).await;
        admitted.unwrap_or_else(|why| panic!("{}: {why}", O::NAME))
    }

    async fn removes(&self, by: &Caller, named: &str) {
        let entry = entry(named);
        let call = self.admit::<EntryRemove>(by, EntryRemoveArgs { entry });
        let removed = EntryHandlers::remove(&*self.compendium, call.await).await;
        drop(removed.unwrap());
    }

    async fn forks(&self, by: &Caller, from: &str, into: &str) {
        let (entry, into) = (entry(from), entry(into));
        let call = self.admit::<EntryFork>(by, EntryForkArgs { entry, into });
        done(self.compendium.entries().fork(call.await).await.unwrap());
    }

    async fn activates(&self, by: &Caller, named: &str) {
        let (entry, changes) = (entry(named), None);
        let call = self.admit::<EntryActivate>(by, EntryActivateArgs { entry, changes });
        let activated = self.compendium.entries().activate(call.await).await;
        done(activated.unwrap());
    }

    async fn switches_off(&self, by: &Caller, named: &str) {
        let entry = entry(named);
        let call = self.admit::<EntryDeactivate>(by, EntryDeactivateArgs { entry });
        let off = self.compendium.entries().deactivate(call.await).await;
        done(off.unwrap());
    }

    /// The scrolls `athanor` uses, each at its version.
    async fn scrolls(&self, athanor: AthanorId) -> Vec<String> {
        let read = self.sanctum.store().read(move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            compendium::ports::Scrolls.active(tx, &grant)
        });
        let found = read.await.unwrap().into_iter();
        found.map(|it| it.entry.to_string()).collect()
    }

    /// The version of `named` that `athanor` runs, where its bytes are there
    /// to be run.
    async fn runs(&self, athanor: AthanorId, named: &str) -> Option<String> {
        let (compendium, named) = (self.compendium.clone(), entry(named));
        let read = self.sanctum.store().read(move |tx| {
            let rows = tx.athanor(&arca::testkit::athanor(tx, athanor));
            compendium.entries().runnable(&rows, &named)
        });
        let runnable = read.await.ok()?;
        let entries = self.compendium.entries();
        let bytes = entries.artifact(&runnable.artifact).await;
        assert!(!bytes.unwrap().is_empty());
        runnable.entry.version().map(str::to_owned)
    }
}

/// `named` at its version, as the release `of` ships it.
fn ships_as(of: &str, named: &str) -> Shipped {
    let named = entry(named);
    let (name, version) = (named.name(), named.version().unwrap());
    let root = match named.kind {
        EntryKind::Reagent => release(of, name, version, ""),
        EntryKind::Tincture => tincture(name, version),
        EntryKind::Scroll => scroll(name, version, &[("SKILL.md", version.as_bytes())]),
    };
    Shipped::read(&root, &named).unwrap()
}

fn ships(named: &[&str]) -> Vec<Shipped> {
    named.iter().map(|it| ships_as("one", it)).collect()
}

fn someone() -> PersonId {
    people().seated[1]
}

const UNAVAILABLE: Refusal = Refusal::new(Class::Unavailable, Reason::new("why"), "No.");

fn version(version: &str) -> Option<String> {
    Some(version.to_owned())
}

#[tokio::test]
async fn an_entry_that_is_new_in_a_release_arrives_and_runs_and_follows_the_next() {
    let place = Place::made(&ships(&["r:local.old:1.0.0"])).await;
    let shipped = ships(&["r:local.old:1.0.0", "r:local.new:1.0.0"]);
    let (open, alice) = place.followed(&shipped).await;
    let hers = open.athanor(&alice).await;
    assert_eq!(open.runs(hers, "r:local.new").await, version("1.0.0"));
    open.closes().await;

    let shipped = ships(&["r:local.old:1.0.0", "r:local.new:1.1.0"]);
    let (open, _) = place.followed(&shipped).await;
    assert_eq!(open.runs(hers, "r:local.new").await, version("1.1.0"));
    assert_eq!(open.runs(hers, "r:local.old").await, version("1.0.0"));
    open.closes().await;
}

/// What runs by its name is taken from its person as it is removed, as it is
/// when it is switched off. One that is off already ran nothing.
#[tokio::test]
async fn an_entry_that_is_removed_while_it_is_on_is_counted_as_taken_away() {
    let all = [
        "r:local.on:1.0.0",
        "s:local.on:1.0.0",
        "r:local.off:1.0.0",
        "s:local.off:1.0.0",
    ];
    let place = Place::made(&ships(&all)).await;
    let (open, alice) = place.followed(&ships(&all)).await;
    let count = async || open.sanctum.store().mark().await.unwrap().authority_rev;
    let mut counted = count().await;
    for named in ["r:local.off", "s:local.off"] {
        open.switches_off(&alice, named).await;
        assert_eq!(count().await, counted + 1, "{named} is switched off");
        open.removes(&alice, named).await;
        assert_eq!(count().await, counted + 1, "{named}");
        counted += 1;
    }
    for named in ["r:local.on", "s:local.on"] {
        open.removes(&alice, named).await;
        assert_eq!(count().await, counted + 1, "{named}");
        counted += 1;
    }
    open.closes().await;
}

/// Nor does a newer version of it, nor is anything staged or charged for it,
/// nor does one of their own that has its name since.
#[tokio::test]
async fn an_entry_its_person_removed_does_not_come_back_and_costs_nothing() {
    let all = [
        "r:local.gone:1.0.0",
        "r:local.mine:1.0.0",
        "r:local.kept:1.0.0",
    ];
    let place = Place::made(&ships(&all)).await;
    let (open, alice) = place.followed(&ships(&all)).await;
    let hers = open.athanor(&alice).await;
    open.removes(&alice, "r:local.gone").await;
    open.removes(&alice, "r:local.mine").await;
    open.forks(&alice, "r:local.kept", "r:local.mine").await;
    // What was let go of is collected as the home goes on.
    open.sanctum.store().collect().await.unwrap();
    open.closes().await;

    let before = place.written();
    for later in ["1.0.0", "2.0.0"] {
        let [gone, mine] = ["gone", "mine"].map(|name| format!("r:local.{name}:{later}"));
        let (open, _) = place.followed(&ships(&[&gone, &mine, all[2]])).await;
        assert_eq!(open.ceiling.asked.load(Ordering::Relaxed), 0);
        assert_eq!(open.runs(hers, "r:local.gone").await, None);
        // Hers, which she runs none of yet.
        assert_eq!(open.runs(hers, "r:local.mine").await, None);
        let mine = open.runs(hers, "r:local.mine:1.0.0").await;
        assert_eq!(mine, version("1.0.0"));
        open.closes().await;
        assert_eq!(place.written(), before, "{later}");
    }
}

#[tokio::test]
async fn an_entry_of_ones_own_stays_where_a_release_ships_one_of_its_name() {
    let place = Place::made(&ships(&["r:local.base:1.0.0"])).await;
    let (open, alice) = place.followed(&ships(&["r:local.base:1.0.0"])).await;
    let hers = open.athanor(&alice).await;
    resident(&open.sanctum, someone()).await;
    let theirs = athanor_of(someone());
    open.forks(&alice, "r:local.base", "r:local.same").await;
    // Of this one she has a source and no version yet.
    let content = compendium::ops::source::Content::Text("x".to_owned());
    let args = compendium::ops::SourceWriteArgs {
        entry: entry("r:local.source"),
        at: 0,
        path: "a.txt".to_owned(),
        remove: None,
        content: Some(content),
    };
    let call = open
        .admit::<compendium::ops::SourceWrite>(&alice, args)
        .await;
    done(open.compendium.sources().write(call).await.unwrap());
    open.closes().await;

    let before = place.written();
    let named = [
        "r:local.base:1.0.0",
        "r:local.same:1.0.0",
        "r:local.source:1.0.0",
    ];
    let (open, _) = place.followed(&ships(&named)).await;
    assert_eq!(open.runs(hers, "r:local.source").await, None);
    let origins = "SELECT origin FROM compendium_entries WHERE entry = 'r:local.same' \
                   ORDER BY origin";
    let origins = read_by_hand(&place.0, origins);
    // Hers is hers, and whoever has none of that name is given the release's.
    assert_eq!([&*origins[0][0].1, &*origins[1][0].1], ["forked", "seed"]);
    for named in ["r:local.base", "r:local.same", "r:local.source"] {
        assert_eq!(open.runs(theirs, named).await, version("1.0.0"), "{named}");
    }
    open.closes().await;
    let of_hers = |rows: &[Vec<(String, String)>]| {
        let hers = hers.to_string();
        let hers = rows.iter().filter(|row| row.iter().any(|it| it.1 == hers));
        hers.cloned().collect::<Vec<_>>()
    };
    let after = place.written();
    // Of everything but the bytes of the rest of the home.
    for (before, after) in before.iter().zip(&after) {
        assert_eq!(of_hers(before), of_hers(after));
    }
}

/// Pinned, or the base of one of their own: it is held for them, and what
/// they run is what they ran.
#[tokio::test]
async fn a_version_its_person_chose_or_forked_runs_on_and_the_next_is_held_for_them() {
    let names = ["left", "chosen", "forked"];
    let [first, next] = ["1.0.0", "1.1.0"].map(|version| {
        let named = names.map(|name| format!("r:local.{name}:{version}"));
        ships(&named.each_ref().map(String::as_str))
    });
    let place = Place::made(&first).await;
    let (open, alice) = place.followed(&first).await;
    let hers = open.athanor(&alice).await;
    open.activates(&alice, "r:local.chosen:1.0.0").await;
    open.forks(&alice, "r:local.forked", "r:local.mine").await;
    open.closes().await;
    let (open, _) = place.followed(&next).await;
    for (name, runs) in [("left", "1.1.0"), ("chosen", "1.0.0"), ("forked", "1.0.0")] {
        let named = format!("r:local.{name}");
        assert_eq!(open.runs(hers, &named).await, version(runs), "{name}");
        let next = format!("{named}:1.1.0");
        assert_eq!(open.runs(hers, &next).await, version("1.1.0"), "{name}");
    }
    open.closes().await;
}

/// It stays off at the next opening and at one that ships a newer version,
/// which is held for them, until they choose one themselves.
#[tokio::test]
async fn an_entry_its_person_switched_off_is_not_switched_on_by_a_release() {
    let all = |version: &str| {
        let named = ["r:local.off", "s:local.off", "r:local.left", "s:local.left"];
        let named = named.map(|it| format!("{it}:{version}"));
        ships(&named.each_ref().map(String::as_str))
    };
    let place = Place::made(&all("1.0.0")).await;
    let (open, alice) = place.followed(&all("1.0.0")).await;
    let hers = open.athanor(&alice).await;
    let both = ["s:local.left:1.0.0", "s:local.off:1.0.0"];
    assert_eq!(open.scrolls(hers).await, both);
    open.switches_off(&alice, "r:local.off").await;
    open.switches_off(&alice, "s:local.off").await;
    assert_eq!(open.runs(hers, "r:local.off").await, None);
    open.closes().await;

    for later in ["1.0.0", "1.1.0", "1.1.0", "2.0.0"] {
        let (open, _) = place.followed(&all(later)).await;
        assert_eq!(open.runs(hers, "r:local.off").await, None, "{later}");
        assert_eq!(open.scrolls(hers).await, [format!("s:local.left:{later}")]);
        assert_eq!(open.runs(hers, "r:local.left").await, version(later));
        // Every version is there for them to choose.
        let held = open.runs(hers, &format!("r:local.off:{later}")).await;
        assert_eq!(held, version(later));
        let first = open.runs(hers, "r:local.off:1.0.0").await;
        assert_eq!(first, version("1.0.0"));
        open.closes().await;
    }
    let (open, alice) = place.followed(&all("2.0.0")).await;
    open.activates(&alice, "r:local.off:1.1.0").await;
    open.activates(&alice, "s:local.off:1.1.0").await;
    assert_eq!(open.runs(hers, "r:local.off").await, version("1.1.0"));
    open.closes().await;
    let (open, _) = place.followed(&all("3.0.0")).await;
    assert_eq!(open.runs(hers, "r:local.off").await, version("1.1.0"));
    let used = ["s:local.left:3.0.0", "s:local.off:1.1.0"];
    assert_eq!(open.scrolls(hers).await, used);
    open.closes().await;
}

#[tokio::test]
async fn an_opening_that_ships_nothing_new_writes_a_record_and_nothing_else() {
    let shipped = ships(&["r:local.a:1.0.0", "r:local.b:1.0.0", "t:local.c:1.0.0"]);
    let place = Place::made(&shipped).await;
    let follows = "SELECT count(*) FROM outbox WHERE kind = 'sanctum.athanor.follow'";
    let all = "SELECT count(*) FROM outbox";
    let bytes = |folder: &Path| {
        let mut files = Vec::new();
        let mut folders = vec![folder.join("blobs")];
        while let Some(folder) = folders.pop() {
            for item in std::fs::read_dir(folder).unwrap() {
                let item = item.unwrap();
                if item.file_type().unwrap().is_dir() {
                    folders.push(item.path());
                } else {
                    let written = item.metadata().unwrap().modified().unwrap();
                    files.push((item.path(), written));
                }
            }
        }
        files.sort();
        files
    };
    let (before, blobs) = (place.written(), bytes(&place.0));
    // The two reagents are the same bytes.
    assert_eq!(blobs.len(), shipped.len() - 1);
    let (owed, records) = (place.count(follows), place.count(all));
    for nth in 1..=3 {
        let open = place.opens(&shipped);
        assert_eq!(open.follows().await.map(waiting), Ok((0, 0)));
        assert_eq!(open.ceiling.asked.load(Ordering::Relaxed), 0);
        open.closes().await;
        assert_eq!(place.count(follows), owed + nth);
        assert_eq!(place.count(all), records + nth);
        assert_eq!(
            (place.written(), bytes(&place.0)),
            (before.clone(), blobs.clone())
        );
    }
}

/// Whoever the release could not be brought to ends the opening, by the name
/// of who gave up on whom. What was given up on then keeps the next from
/// nothing, and the next brings them all they were not given.
#[tokio::test(start_paused = true)]
async fn an_athanor_that_was_given_up_on_shuts_that_opening_and_catches_up_at_the_next() {
    let shipped = ships(&["r:local.a:1.0.0", "r:local.b:1.0.0"]);
    let place = Place::new();
    let open = place.opens(&shipped);
    let hers = open.athanor(&open.alice().await).await;
    resident(&open.sanctum, someone()).await;
    let theirs = athanor_of(someone());
    open.ceiling_of(hers, Err(UNAVAILABLE));
    let gave_up = Unfollowed::GaveUp {
        consumer: "compendium.fill",
        athanor: hers,
        why: Some(UNAVAILABLE),
    };
    assert_eq!(open.follows().await, Err(gave_up.clone()));
    assert_eq!(
        gave_up.to_string(),
        format!("compendium.fill couldn't bring this release to {hers}: why: No.")
    );
    // What she was owed as her athanor was made, and what this opening owed.
    let parked = open.sanctum.store().parked().await.unwrap();
    let kinds: Vec<_> = parked.iter().map(|it| &*it.kind).collect();
    assert_eq!(kinds, ["sanctum.athanor.made", "sanctum.athanor.follow"]);
    assert_eq!(open.runs(hers, "r:local.a").await, None);
    open.closes().await;

    for _ in 0..2 {
        let open = place.opens(&shipped);
        assert_eq!(open.follows().await.map(waiting), Ok((0, 0)));
        assert_eq!(open.sanctum.store().parked().await.unwrap(), parked);
        for athanor in [hers, theirs] {
            for named in ["r:local.a", "r:local.b"] {
                assert_eq!(open.runs(athanor, named).await, version("1.0.0"));
            }
        }
        open.closes().await;
    }
}

/// A version that was stored under a rule which has become stricter since costs
/// itself alone: a list has it as it was written, whoever asks what it is, or has it
/// run, is told so, and it can be taken out or left for another.
#[tokio::test]
async fn a_stored_version_that_is_allowed_no_more_costs_itself_alone() {
    let shipped = ships(&["r:local.a:1.0.0", "r:local.b:1.0.0"]);
    let place = Place::made(&shipped).await;
    by_hand(
        &place.0,
        "UPDATE compendium_versions SET manifest = json_set(manifest, '$.no_such', 1, '$.description', 'As written') \
         WHERE entry = 'r:local.a'",
    );
    let open = place.opens(&shipped);
    let alice = open.alice().await;
    let hers = open.athanor(&alice).await;
    let args = EntrySearchArgs {
        after: None,
        kind: None,
        text: None,
    };
    let call = open.admit::<EntrySearch>(&alice, args).await;
    let found = EntryHandlers::search(&*open.compendium, call).await;
    let EntrySearchAnswer::Entries { entries, .. } = found.unwrap();
    let found = entries.iter();
    let found = found.map(|it| (it.entry.to_string(), &*it.description));
    let found: Vec<_> = found.collect();
    let both = [("r:local.a", "As written"), ("r:local.b", "")];
    assert_eq!(found, both.map(|(entry, says)| (entry.to_owned(), says)));

    // It is not in use, wherever that is said.
    let used: Vec<_> = entries.iter().map(|it| it.active.is_some()).collect();
    assert_eq!(used, [false, true]);

    let inspects = async |named: &str| {
        let args = serde_json::from_value(serde_json::json!({ "entry": named })).unwrap();
        let call = open.admit::<EntryInspect>(&alice, args).await;
        let answer = EntryHandlers::inspect(&*open.compendium, call).await;
        let used = |answer| match answer {
            EntryInspectAnswer::Entry { active, .. } => active.is_some(),
            _ => panic!("another answer"),
        };
        answer
            .map(used)
            .map_err(|why| why.reason.as_str().to_owned())
    };
    assert_eq!(inspects("r:local.a").await, Ok(false));
    let unusable = Err("version_unusable".to_owned());
    assert_eq!(inspects("r:local.a:1.0.0").await, unusable);
    assert_eq!(inspects("r:local.b:1.0.0").await, Ok(true));
    assert_eq!(open.runs(hers, "r:local.a").await, None);
    assert_eq!(open.runs(hers, "r:local.b").await, version("1.0.0"));
    // Nor does whoever asks what is in use fail for it.
    let uses = open.sanctum.store().read(move |tx| {
        let rows = tx.athanor(&arca::testkit::athanor(tx, hers));
        let used = |named| Ok::<_, Refusal>(Facts.in_use(&rows, &entry(named))?.is_some());
        Ok::<_, Refusal>((used("r:local.a")?, used("r:local.b")?))
    });
    assert_eq!(uses.await, Ok((false, true)));
    open.removes(&alice, "r:local.a").await;
    open.closes().await;
}

/// What an athanor lacks is read before anything is staged for it, and why that
/// cannot be told is why it is given up on. Whoever was tried before it, and
/// failed otherwise, has nothing to do with that.
#[tokio::test(start_paused = true)]
async fn an_athanor_whose_versions_do_not_tell_what_it_lacks_is_given_up_on_for_that() {
    let first = ships(&["r:local.a:1.0.0"]);
    let place = Place::made(&first).await;
    let open = place.opens(&first);
    let hers = open.athanor(&open.alice().await).await;
    resident(&open.sanctum, someone()).await;
    let theirs = athanor_of(someone());
    assert_eq!(open.follows().await.map(waiting), Ok((0, 0)));
    open.closes().await;
    let other = prima::digest::Digest::of(b"other bytes");
    let sql = format!(
        "UPDATE compendium_versions SET manifest_digest = '{other}' WHERE athanor_id = '{hers}'"
    );
    by_hand(&place.0, &sql);

    let next = ships(&["r:local.a:1.0.0", "r:local.b:1.0.0"]);
    let open = place.opens(&next);
    // They are tried first, and fail for as long as nobody says how much they
    // may store.
    open.ceiling_of(theirs, Err(UNAVAILABLE));
    let told = |why: &Unfollowed| match why {
        Unfollowed::GaveUp { athanor, why, .. } => (*athanor, why.clone()),
        why => panic!("{why}"),
    };
    let gave_up = open.follows().await.unwrap_err();
    assert_eq!(told(&gave_up), (theirs, Some(UNAVAILABLE)));
    open.closes().await;

    let open = place.opens(&next);
    let gave_up = open.follows().await.unwrap_err();
    let (of_hers, why) = told(&gave_up);
    let why = why.as_ref().map(|why| (why.class, why.reason.as_str()));
    let immutable = Some((Class::Conflict, "version_immutable"));
    assert_eq!((of_hers, why), (hers, immutable));
    assert!(
        gave_up.to_string().contains(": version_immutable: "),
        "{gave_up}"
    );
    assert_eq!(open.runs(theirs, "r:local.b").await, version("1.0.0"));
    open.closes().await;
}

/// Theirs is left whole, nobody waits for them, and they are brought it once
/// they have room: whether there is none for any of it, or for the first of two
/// and not for both.
#[tokio::test]
async fn a_person_who_is_full_keeps_what_runs_and_shuts_the_home_to_nobody() {
    let first = ships(&["r:local.a:1.0.0"]);
    let next = ships(&["r:local.a:1.1.0", "r:local.b:1.0.0"]);
    // What the first of the two takes: its artifact, and what its row keeps.
    let takes = "SELECT sum(artifact_bytes + stored_bytes) FROM compendium_versions";
    let takes = Place::made(&next[..1]).await.count(takes);
    for more in [0, takes] {
        let place = Place::made(&first).await;
        let open = place.opens(&first);
        let hers = open.athanor(&open.alice().await).await;
        resident(&open.sanctum, someone()).await;
        let theirs = athanor_of(someone());
        assert_eq!(open.follows().await.map(waiting), Ok((0, 0)));
        open.closes().await;

        let has = place.count(&format!(
            "SELECT (SELECT sum(size) FROM blobs WHERE charged_to = '{hers}' AND state = 'live')
                + (SELECT sum(stored_bytes) FROM compendium_versions WHERE athanor_id = '{hers}')"
        ));
        let of_hers = || {
            let versions = format!("SELECT * FROM compendium_versions WHERE athanor_id = '{hers}'");
            let blobs =
                format!("SELECT * FROM blobs WHERE charged_to = '{hers}' AND state = 'live'");
            [versions, blobs].map(|of| read_by_hand(&place.0, &of))
        };
        let before = of_hers();
        let open = place.opens(&next);
        open.ceiling_of(hers, Ok(has + more));
        let followed = open.follows().await.unwrap();
        assert_eq!((followed.brought, waiting(followed)), (1, (1, 0)), "{more}");
        assert_eq!(open.sanctum.store().parked().await, Ok(Vec::new()));
        assert_eq!(open.runs(hers, "r:local.a").await, version("1.0.0"));
        assert_eq!(open.runs(hers, "r:local.b").await, None);
        assert_eq!(open.runs(theirs, "r:local.a").await, version("1.1.0"));
        assert_eq!(open.runs(theirs, "r:local.b").await, version("1.0.0"));
        open.closes().await;
        assert_eq!(of_hers(), before, "{more}");

        // The first alone is brought in that very room, where there is any.
        let open = place.opens(&next[..1]);
        open.ceiling_of(hers, Ok(has + more));
        let waits = usize::from(more == 0);
        assert_eq!(open.follows().await.map(waiting), Ok((waits, 0)), "{more}");
        let runs = if more == 0 { "1.0.0" } else { "1.1.0" };
        assert_eq!(open.runs(hers, "r:local.a").await, version(runs));
        open.closes().await;

        let (open, _) = place.followed(&next).await;
        assert_eq!(open.runs(hers, "r:local.a").await, version("1.1.0"));
        assert_eq!(open.runs(hers, "r:local.b").await, version("1.0.0"));
        open.closes().await;
    }
}

/// One nobody may enter is passed over, and one whose file is put back is as
/// old as that is. Neither is written down anywhere to be behind.
#[tokio::test]
async fn an_athanor_that_was_passed_over_or_put_back_catches_up_at_the_next_opening() {
    let [first, next] = ["1.0.0", "1.1.0"].map(|it| ships(&[&format!("r:local.a:{it}")]));
    let place = Place::made(&first).await;
    let open = place.opens(&first);
    let caller = open.alice().await;
    let hers = open.athanor(&caller).await;
    open.closes().await;
    let file = place.0.join("home.db");
    let backup = std::fs::read(&file).unwrap();

    let (open, _) = place.followed(&next).await;
    assert_eq!(open.runs(hers, "r:local.a").await, version("1.1.0"));
    open.closes().await;
    std::fs::write(&file, backup).unwrap();

    // Put back, and nobody is let in: it is as it was.
    let open = place.opens(&next);
    deny(&open.sanctum, caller.person().unwrap()).await;
    assert_eq!(open.follows().await.map(waiting), Ok((0, 0)));
    assert_eq!(open.runs(hers, "r:local.a").await, version("1.0.0"));
    open.closes().await;
    let admits = "UPDATE sanctum_people SET state = 'admitted'";
    by_hand(&place.0, admits);
    let (open, _) = place.followed(&next).await;
    assert_eq!(open.runs(hers, "r:local.a").await, version("1.1.0"));
    open.closes().await;
}

#[tokio::test]
async fn an_athanor_that_is_archived_is_left_as_it_was() {
    let [first, next] = ["1.0.0", "1.1.0"].map(|it| ships(&[&format!("r:local.a:{it}")]));
    let place = Place::made(&first).await;
    let (open, alice) = place.followed(&first).await;
    let hers = open.athanor(&alice).await;
    archive(&open.sanctum, alice.person().unwrap()).await;
    open.closes().await;
    let before = place.written();
    let follows = "SELECT count(*) FROM outbox WHERE kind = 'sanctum.athanor.follow'";
    let owed = place.count(follows);
    let open = place.opens(&next);
    assert_eq!(open.follows().await.map(waiting), Ok((0, 0)));
    assert_eq!(open.runs(hers, "r:local.a").await, version("1.0.0"));
    open.closes().await;
    assert_eq!((place.count(follows), place.written()), (owed, before));
}

/// It is told by its name and version before anything is owed or staged,
/// whether or not anybody has it still. As it was shipped, it opens again.
#[tokio::test]
async fn a_shipped_version_with_other_bytes_opens_no_home_that_had_it() {
    let named = "r:local.a:1.0.0";
    let place = Place::made(&ships(&[named, "r:local.b:1.0.0"])).await;
    let changed = [ships_as("other", named), ships_as("one", "r:local.c:1.0.0")];
    let records = "SELECT count(*) FROM outbox";
    let is_refused = async || {
        let (before, owed) = (place.written(), place.count(records));
        let open = place.opens(&changed);
        let why = open.follows().await.unwrap_err();
        assert_eq!(why, Unfollowed::Changed(entry(named)));
        assert!(why.to_string().contains(named), "{why}");
        assert_eq!(open.ceiling.asked.load(Ordering::Relaxed), 0);
        assert_eq!(open.sanctum.store().parked().await, Ok(Vec::new()));
        open.closes().await;
        assert_eq!((place.written(), place.count(records)), (before, owed));
    };
    is_refused().await;
    let (open, alice) = place.followed(&ships(&[named])).await;
    open.removes(&alice, "r:local.a").await;
    open.closes().await;
    is_refused().await;
    // A version nobody was ever given is held to nothing.
    let (open, _) = place
        .followed(&[ships_as("other", "r:local.c:1.0.0")])
        .await;
    open.closes().await;
}

/// What a reagent says of itself in its WIT is of the version as its bytes
/// are, whoever has it: one of the files a release ships, and one it adds.
#[tokio::test]
async fn a_shipped_reagent_that_says_something_else_of_itself_opens_no_home_that_had_it() {
    let named = "r:local.files:1.1.1";
    let at = "entries/local/r/files/1.1.1";
    let copied = |more: &[(&str, &str)]| {
        let from = compendium::testkit::seed_folder().join(at);
        let mut files = Vec::new();
        let mut folders = vec![from.clone()];
        while let Some(folder) = folders.pop() {
            for item in std::fs::read_dir(folder).unwrap() {
                let path = item.unwrap().path();
                if path.is_dir() {
                    folders.push(path);
                    continue;
                }
                let name = path.strip_prefix(&from).unwrap().to_str().unwrap();
                files.push((name.to_owned(), std::fs::read(&path).unwrap()));
            }
        }
        for (path, text) in more {
            match files.iter_mut().find(|(name, _)| name == path) {
                Some((_, bytes)) => bytes.extend_from_slice(text.as_bytes()),
                None => files.push(((*path).to_owned(), text.as_bytes().to_vec())),
            }
        }
        let files: Vec<_> = files.iter().map(|(name, it)| (&**name, &**it)).collect();
        Shipped::read(&holding("r/files/1.1.1", &files), &entry(named)).unwrap()
    };
    let shipped = copied(&[]);
    let place = Place::made(std::slice::from_ref(&shipped)).await;
    for more in [
        ("wit/files.wit", "// Another word on it.\n"),
        ("wit/more.wit", "package local:files@1.0.0;\n"),
    ] {
        let changed = copied(&[more]);
        // It runs the same bytes under the same manifest.
        assert_eq!(changed.artifact(), shipped.artifact());
        assert_eq!(changed.manifest(), shipped.manifest());
        let before = place.written();
        let open = place.opens(&[changed]);
        let why = open.follows().await.unwrap_err();
        assert_eq!(why, Unfollowed::Changed(entry(named)), "{more:?}");
        open.closes().await;
        assert_eq!(place.written(), before, "{more:?}");
    }
    let (open, _) = place.followed(&[shipped]).await;
    open.closes().await;
}

/// With a byte more free than is kept so, the home takes on more, and has no
/// room for what a release ships. It opens as it is, however often, and is
/// brought the release once there is room.
#[tokio::test(start_paused = true)]
async fn a_disk_with_no_room_for_a_release_shuts_no_home() {
    let place = Place::made(&ships(&["r:local.a:1.0.0"])).await;
    let next = ships(&["r:local.a:1.1.0", "r:local.b:1.0.0"]);
    for (free, unstored, runs, has) in [
        (MARK + 1, 1, "1.0.0", None),
        (MARK + 1, 1, "1.0.0", None),
        (1 << 40, 0, "1.1.0", version("1.0.0")),
    ] {
        let open = place.opens(&next);
        let hers = open.athanor(&open.alice().await).await;
        place.1.leave_free(free);
        assert_eq!(open.follows().await.map(waiting), Ok((0, unstored)));
        assert_eq!(open.sanctum.store().parked().await, Ok(Vec::new()));
        assert_eq!(open.runs(hers, "r:local.a").await, version(runs));
        assert_eq!(open.runs(hers, "r:local.b").await, has);
        place.1.leave_free(1 << 40);
        open.closes().await;
    }
}

/// A release whose tables hold no more what a row held lets go of it as the
/// home opens. Its person paid for it until then, and is brought what is new in
/// the room it leaves, at that opening.
#[tokio::test]
async fn what_nobody_holds_any_more_makes_room_for_what_a_release_brings() {
    let place = Place::made(&ships(&["r:local.a:1.0.0", "r:local.b:1.0.0"])).await;
    let artifacts = "SELECT sum(size) FROM blobs WHERE state = 'live'";
    let beside = "SELECT sum(stored_bytes) FROM compendium_versions";
    let stored = || (place.count(artifacts), place.count(beside));
    let had = stored();
    let room = had.0 + had.1;
    let next = ships(&["r:local.a:1.0.0", "r:local.c:1.0.0"]);
    let opens = async || {
        let open = place.opens(&next);
        let hers = open.athanor(&open.alice().await).await;
        open.ceiling_of(hers, Ok(room));
        (open, hers)
    };
    // They have what fills it, and keep it.
    let (open, hers) = opens().await;
    assert_eq!(open.follows().await.map(waiting), Ok((1, 0)));
    assert_eq!(open.runs(hers, "r:local.c").await, None);
    assert_eq!(open.runs(hers, "r:local.b").await, version("1.0.0"));
    open.closes().await;

    for table in ["activations", "versions", "entries", "seeded"] {
        let gone = format!("DELETE FROM compendium_{table} WHERE entry = 'r:local.b'");
        by_hand(&place.0, &gone);
    }
    // What its row said is gone with it, and its artifact is there still.
    assert_eq!(stored(), (had.0, had.1 / 2));
    let (open, hers) = opens().await;
    assert_eq!(open.follows().await.map(waiting), Ok((0, 0)));
    assert_eq!(open.runs(hers, "r:local.c").await, version("1.0.0"));
    assert_eq!(open.runs(hers, "r:local.a").await, version("1.0.0"));
    open.closes().await;
    assert_eq!(stored(), had);
    assert_eq!(place.count("SELECT count(*) FROM blobs"), 2);
}

/// What the first migration alone makes beside the tables Compendium has.
enum First {}

impl Domain for First {
    const PREFIX: &'static str = "compendium_";
    const AFTER: &'static [&'static str] = &["sanctum_"];
    const MIGRATIONS: &'static [Migration] = &[compendium::DOMAIN.migrations[0]];
    const TABLES: &'static [Table] = &[
        table("compendium_frame_state", TableScope::Either),
        table("compendium_frame_sent", TableScope::Athanor),
        table("compendium_pages", TableScope::Shared),
        table("compendium_layouts", TableScope::Athanor),
        table("compendium_canvas_prefs", TableScope::Athanor),
        table("compendium_opened", TableScope::Either),
        table("compendium_served", TableScope::Home),
    ];
    const BLOBS: &'static [BlobColumn] = &[BlobColumn {
        table: "compendium_pages",
        digest: "files_digest",
        holder: "files_holder",
    }];
    const SEARCH: &'static [SearchIndex] = &[];
}

arca::statements! { First;
    ADD_PAGE = insert compendium_pages (entry, manifest, manifest_digest, files_digest,
        files_holder, files_bytes, revision);
    ADD_LAYOUT = insert compendium_layouts (document, revision);
}

const fn table(name: &'static str, scope: TableScope) -> Table {
    Table { name, scope }
}

/// Compendium's domain as the first migration leaves a home, with `more`
/// statements beside those of what is there no longer. Without any, it has
/// none of the tables that a later migration makes.
fn first(more: &[arca::Statement]) -> DomainSpec {
    let now = compendium::DOMAIN;
    let is_there = |table: &&Table| {
        !more.is_empty() || LATER_TABLES.iter().all(|(later, _)| table.name != *later)
    };
    let tables: Vec<Table> = now.tables.iter().filter(is_there).cloned().collect();
    DomainSpec {
        migrations: First::MIGRATIONS,
        tables: [tables.as_slice(), First::TABLES].concat().leak(),
        blobs: [now.blobs, First::BLOBS].concat().leak(),
        row_bytes: if more.is_empty() { &[] } else { now.row_bytes },
        statements: [more, First::ALL].concat().leak(),
        ..now
    }
}

/// The tables that later migrations make, and what is in each.
const LATER_TABLES: [(&str, &str); 3] = [
    (
        "compendium_chosen",
        "athanor_id TEXT NOT NULL, entry TEXT NOT NULL, version TEXT NOT NULL,
         PRIMARY KEY (athanor_id, entry, version)",
    ),
    (
        "compendium_source_revisions",
        "athanor_id TEXT NOT NULL, revision INTEGER NOT NULL, PRIMARY KEY (athanor_id, revision)",
    ),
    (
        "compendium_changes",
        "athanor_id TEXT NOT NULL, entry TEXT NOT NULL, changes TEXT NOT NULL,
         source_scopes TEXT NOT NULL, used_addresses TEXT NOT NULL,
         told_addresses TEXT NOT NULL, stored_bytes INTEGER NOT NULL CHECK (stored_bytes >= 0),
         PRIMARY KEY (athanor_id, entry)",
    ),
];

/// The column that a later migration takes from a table of the first.
const GONE: (&str, &str) = ("compendium_activations", "changes");

/// The columns that a later migration adds to the tables of the first, each
/// with its type.
const LATER: [(&str, &str); 8] = [
    ("compendium_versions", "scroll_files TEXT"),
    (
        "compendium_versions",
        "stored_bytes INTEGER NOT NULL DEFAULT 0 CHECK (stored_bytes >= 0)",
    ),
    ("compendium_versions", SOURCES),
    (
        "compendium_versions",
        "libraries INTEGER NOT NULL DEFAULT 0",
    ),
    ("compendium_sources", SOURCES),
    ("compendium_builds", SOURCES),
    ("compendium_entries", "activation_revision INTEGER"),
    ("compendium_orders", "record INTEGER NOT NULL DEFAULT 0"),
];
const SOURCES: &str = "source_scopes TEXT NOT NULL DEFAULT '[]'";

/// A home from before a version said whether anybody chose it knows it of those
/// that run, and of no other. One that was let in by a signature is a tool of its
/// own, since nobody wrote down whose key that was, and it may not be another's.
#[tokio::test]
async fn a_home_from_before_versions_were_chosen_knows_it_of_those_that_run() {
    let place = Place::new();
    let now = compendium::DOMAIN;
    let tables = now
        .tables
        .iter()
        .filter(|it| it.name != "compendium_chosen");
    let tables: Vec<Table> = tables.cloned().collect();
    let before = DomainSpec {
        migrations: &now.migrations[..10],
        tables: tables.leak(),
        statements: &[],
        ..now
    };
    place.opens_with(before, &[]).closes().await;
    let [first, second] = [Digest::of(b"first"), Digest::of(b"second")];
    let pulled = |digest: Digest, more: &str| {
        format!(
            r#"{{"origin":"pulled","registry":"https://a.example","repository":"alice/r/a","digest":"{digest}"{more}}}"#
        )
    };
    let signature = r#","signature":"{\"mediaType\":\"a bundle\"}""#;
    by_hand(
        &place.0,
        "INSERT INTO compendium_entries (athanor_id, entry, origin, revision)
         VALUES ('one', 'r:alice.a', 'pulled', 1), ('other', 'r:alice.a', 'pulled', 1)",
    );
    for (athanor, version, from) in [
        ("one", "1.0.0", &pulled(first, signature)),
        ("one", "2.0.0", &pulled(second, "")),
        ("one", "3.0.0", &pulled(second, signature)),
        ("other", "1.0.0", &r#"{"origin":"seed"}"#.to_owned()),
    ] {
        let row = format!(
            "INSERT INTO compendium_versions (athanor_id, entry, version, manifest,
                 manifest_digest, artifact_digest, artifact_holder, artifact_bytes, provenance,
                 stored_at, stored_bytes)
             VALUES ('{athanor}', 'r:alice.a', '{version}', '', '', '', '', 0, '{from}', 1,
                 length('{from}'))"
        );
        by_hand(&place.0, &row);
    }
    by_hand(
        &place.0,
        "INSERT INTO compendium_activations (athanor_id, entry, version, follows, revision)
         VALUES ('one', 'r:alice.a', '1.0.0', 'pinned', 1)",
    );
    place.opens(&[]).closes().await;
    let rows = "SELECT v.athanor_id || ' ' || v.version || ' ' || (SELECT count(*)
                FROM compendium_chosen c WHERE c.athanor_id = v.athanor_id
                    AND c.entry = v.entry AND c.version = v.version) AS it,
            provenance, stored_bytes - length(provenance) AS uncounted
        FROM compendium_versions v ORDER BY it";
    let rows = read_by_hand(&place.0, rows);
    let read: Vec<_> = rows
        .iter()
        .map(|row| {
            let from: Provenance = serde_json::from_str(&row[1].1).unwrap();
            assert_eq!(row[2].1, "0");
            let Provenance::Pulled {
                signature, signer, ..
            } = from
            else {
                return (row[0].1.as_str(), None);
            };
            assert_eq!(signature.is_some(), signer.is_some());
            (row[0].1.as_str(), signer.map(|key| key.hex()))
        })
        .collect();
    assert_eq!(
        read,
        [
            ("one 1.0.0 1", Some(first.hex())),
            ("one 2.0.0 0", None),
            ("one 3.0.0 0", Some(second.hex())),
            ("other 1.0.0 0", None)
        ]
    );
}

/// A home where only the first migration ran keeps a shared thread's page,
/// with its files, and how somebody's screen is arranged. It opens with their
/// tables gone, and every entry as it was.
#[tokio::test]
async fn a_home_of_the_first_migration_opens_with_its_entries_and_none_of_its_pages() {
    let place = Place::new();
    let there = || {
        let tables = First::TABLES.iter().map(|table| {
            let named = format!(
                "SELECT count(*) FROM sqlite_schema WHERE name = '{}'",
                table.name
            );
            place.count(&named)
        });
        tables.sum::<u64>()
    };
    let shipped = ships(&["r:local.a:1.0.0", "t:local.c:1.0.0"]);
    // Its rows are written by the statements there are now, for which it has
    // the later columns and tables, and none that is gone, until it is closed.
    let now = compendium::DOMAIN.statements;
    place.opens_with(first(&[]), &[]).closes().await;
    for (table, column) in LATER {
        by_hand(
            &place.0,
            &format!("ALTER TABLE {table} ADD COLUMN {column}"),
        );
    }
    for (table, columns) in LATER_TABLES {
        by_hand(
            &place.0,
            &format!("CREATE TABLE {table} ({columns}) STRICT"),
        );
    }
    let (of, gone) = GONE;
    by_hand(&place.0, &format!("ALTER TABLE {of} DROP COLUMN {gone}"));
    let open = place.opens_with(first(now), &shipped);
    let alice = open.alice().await;
    assert_eq!(open.follows().await.map(waiting), Ok((0, 0)));
    let hers = open.athanor(&alice).await;
    open.closes().await;
    let entries = place.written();

    let open = place.opens_with(first(now), &shipped);
    let (thread, blobs) = (
        people().thread,
        open.sanctum.store().blobs(Arc::new(NoQuota)),
    );
    let charge = blobs.charge(hers, 5).await.unwrap();
    let staged = blobs.stage(ScopeId::Shared(thread), &charge, b"files".to_vec());
    let staged = staged.await.unwrap();
    let files = staged.blob();
    let digest = files.digest.to_string();
    let kept = open.sanctum.store().write(Lane::Normal, move |tx| {
        let page = tx.shared(&seated(tx, thread, someone()));
        let row = [
            ("entry", Value::Text("t:local.c:1.0.0")),
            ("manifest", Value::Text("{}")),
            ("manifest_digest", Value::Text(&digest)),
            ("files_digest", Value::Text(&digest)),
            ("files_holder", Value::Text("page")),
            ("files_bytes", Value::Integer(5)),
            ("revision", Value::Integer(1)),
        ];
        page.run(ADD_PAGE, row)?;
        page.publish_blob(staged, HolderId("page".to_owned()), charge)?;
        let layout = [
            ("document", Value::Text("{}")),
            ("revision", Value::Integer(1)),
        ];
        let rows = tx.athanor(&arca::testkit::athanor(tx, hers));
        rows.run(ADD_LAYOUT, layout)?;
        Ok::<_, Refusal>(())
    });
    kept.await.unwrap();
    // Somebody holds the files as long as the page is there.
    open.sanctum.store().collect().await.unwrap();
    assert_eq!(blobs.read(&files).await.unwrap(), b"files");
    open.closes().await;
    assert_eq!(there(), 7);
    for (table, column) in LATER {
        let named = column.split(' ').next().unwrap();
        by_hand(
            &place.0,
            &format!("ALTER TABLE {table} DROP COLUMN {named}"),
        );
    }
    for (table, _) in LATER_TABLES {
        by_hand(&place.0, &format!("DROP TABLE {table}"));
    }
    by_hand(
        &place.0,
        &format!("ALTER TABLE {of} ADD COLUMN {gone} TEXT"),
    );
    // What they changed of an entry's defaults is kept, and counted.
    let changes = r#"{"days":5}"#;
    let changed = format!("UPDATE {of} SET {gone} = '{changes}' WHERE entry = 'r:local.a'");
    by_hand(&place.0, &changed);

    let (open, _) = place.followed(&shipped).await;
    assert_eq!(open.runs(hers, "r:local.a").await, version("1.0.0"));
    open.sanctum.store().collect().await.unwrap();
    let blobs = open.sanctum.store().blobs(Arc::new(NoQuota));
    assert!(blobs.read(&files).await.is_err());
    open.closes().await;
    assert_eq!(there(), 0);
    assert_eq!(place.written(), entries);
    let kept =
        format!("SELECT sum(stored_bytes) FROM compendium_changes WHERE changes = '{changes}'");
    assert_eq!(place.count(&kept), changes.len() as u64);
}

/// That an athanor was made was given up on, the next opening gave it all that is
/// shipped, and its person switched two of it off and removed one. They stay so,
/// though its making is tried again.
#[tokio::test]
async fn what_its_person_took_away_stays_away_once_the_making_is_tried_again() {
    let all = ships(&[
        "r:local.off:1.0.0",
        "s:local.off:1.0.0",
        "r:local.gone:1.0.0",
    ]);
    let place = Place::made(&all).await;
    let (open, alice) = place.followed(&all).await;
    let hers = open.athanor(&alice).await;
    open.switches_off(&alice, "r:local.off").await;
    open.switches_off(&alice, "s:local.off").await;
    open.removes(&alice, "r:local.gone").await;
    open.closes().await;
    let made = place.count("SELECT seq FROM outbox WHERE kind = 'sanctum.athanor.made'");
    let parked = format!("INSERT INTO compendium_parked VALUES ('compendium.fill', {made}, 1)");
    by_hand(&place.0, &parked);

    let (open, _) = place.followed(&all).await;
    let is = async |open: &Open| {
        let gone = open.compendium.clone();
        let read = open.sanctum.store().read(move |tx| {
            let rows = arca::Tx::read_athanor(tx, &arca::testkit::athanor(tx, hers));
            Ok::<_, Refusal>(
                gone.entries()
                    .inspect(&rows, &entry("r:local.gone"))
                    .is_ok(),
            )
        });
        let gone = read.await.unwrap();
        (
            open.runs(hers, "r:local.off").await,
            open.scrolls(hers).await,
            gone,
        )
    };
    let away = (None, Vec::<String>::new(), false);
    assert_eq!(is(&open).await, away);
    let again = open.sanctum.store().retry(prima::Seq(made)).await;
    assert_eq!(again.unwrap().len(), 1);
    open.closes().await;
    let (open, _) = place.followed(&all).await;
    assert_eq!(open.sanctum.store().parked().await, Ok(vec![]));
    let done = open.sanctum.store().seen_to(1).await.unwrap();
    assert_eq!(done[0].what, arca::Became::Passed);
    assert_eq!(is(&open).await, away, "(runs, scrolls in use, is there)");
}
