// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home whose Gate lets everyone of `people()` do what they ask, or decides
//! by its own rows, and what another domain hears of what Compendium did
//! there.

use std::sync::{Arc, Mutex};

use arca::{
    Consumer, ConsumerSpec, Delivered, Delivery, Domain, DomainSpec, Migration, Reaction,
    RecordKind, SearchIndex, Statement, Statements, Table, TableScope, WriteTx,
};
use compendium::ops::source::Content;
use compendium::ops::{
    EntryActivate, EntryActivateAnswer, EntryActivateArgs, EntryDeactivate, EntryDeactivateAnswer,
    EntryDeactivateArgs, EntryHandlers, SourceHandlers, SourceWrite, SourceWriteAnswer,
    SourceWriteArgs,
};
use compendium::ports::{Facts, Fences, Scrolls};
use compendium::testkit::{FakeBuilds, fill, seed_folder};
use compendium::{
    Acted, ActiveScroll, BUILD_ENDED, BuildRunner, Compendium, ENTRY_ACTIVATED, ENTRY_DEACTIVATED,
    ENTRY_REMOVED, Shipped,
};
use prima::{AthanorId, EntryRef, Operation, PersonId, Refusal};
use sanctum::testing::{
    AllowGate, FakeCustody, Inline, LiveGate, NoQuota, Outside, Parts, athanor_of, people, person,
};
use sanctum::{Admitted, Caller, RawCall, Sanctum};
use serde::Serialize;

pub fn entry(text: &str) -> EntryRef {
    EntryRef::parse(text).unwrap()
}

/// What was done for somebody whom nobody asks.
pub fn done<T>(acted: Acted<T>) -> T {
    match acted {
        Acted::Done(done) => done,
        Acted::Asked(card) => panic!("{card} is asked"),
    }
}

/// Whoever asks, unless a test says otherwise.
pub fn me() -> PersonId {
    people().seated[0]
}

pub struct Home {
    pub sanctum: Arc<Sanctum>,
    pub compendium: Arc<Compendium>,
    pub tasks: Arc<Inline>,
    /// `me`, in the one session they call in.
    pub me: Caller,
    /// Whoever is asked without a credential.
    pub outside: Outside,
}

impl Home {
    pub fn new() -> Self {
        Self::with(FakeBuilds::default(), &FakeCustody::default())
    }

    pub fn with(builds: FakeBuilds, custody: &FakeCustody) -> Self {
        let parts = Parts {
            custody: custody.custody(),
            ..Self::parts()
        };
        Self::of(Arc::new(builds), parts)
    }

    /// What a home is made of, for a test that changes some of it.
    pub fn parts() -> Parts {
        Parts {
            catalog: compendium::ops::declare(Parts::default().catalog),
            entries: Arc::new(Facts),
            fences: Arc::new(Fences),
            ..Parts::default()
        }
    }

    pub fn of(builds: Arc<dyn BuildRunner>, parts: Parts) -> Self {
        Self::judged(builds, parts, |parts| AllowGate::default().sanctum(parts))
    }

    /// The same, whose Gate decides by its own rows, where they hold nobody
    /// until a test says so.
    pub fn live(builds: Arc<dyn BuildRunner>, parts: Parts) -> Self {
        Self::judged(builds, parts, |parts| LiveGate.sanctum(parts))
    }

    fn judged(
        builds: Arc<dyn BuildRunner>,
        parts: Parts,
        sanctum: impl FnOnce(Parts) -> Sanctum,
    ) -> Self {
        let tasks = Arc::new(Inline::default());
        let parts = Parts {
            tasks: tasks.clone(),
            ..parts
        };
        Self::started_by(tasks, builds, parts, sanctum)
    }

    /// The same, where `parts` have who starts its tasks. `tasks` are those a
    /// test awaits.
    pub fn started_by(
        tasks: Arc<Inline>,
        builds: Arc<dyn BuildRunner>,
        parts: Parts,
        sanctum: impl FnOnce(Parts) -> Sanctum,
    ) -> Self {
        let parts = parts.with_domains(&[compendium::DOMAIN, HEARD]);
        let sanctum = Arc::new(sanctum(parts));
        let quota = Arc::new(NoQuota);
        let outside = Outside::default();
        let outward = Arc::new(outside.clone());
        let compendium = Compendium::new(sanctum.clone(), builds, outward, quota, Vec::new());
        Self {
            sanctum,
            compendium: Arc::new(compendium),
            tasks,
            me: person(me()),
            outside,
        }
    }

    /// The same home, holding what the release fills an athanor with.
    pub async fn filled() -> Self {
        let home = Self::new();
        let shipped = Shipped::all(&seed_folder()).unwrap();
        home.fill(athanor_of(me()), &shipped).await.unwrap();
        home
    }

    pub async fn fill(&self, athanor: AthanorId, shipped: &[Shipped]) -> Result<usize, Refusal> {
        let filled = fill(&self.compendium, athanor, shipped).await;
        filled.map(|filled| filled.len())
    }

    /// A call of `O` the Gate let `me` make.
    pub async fn admit<O: Operation<Args: Serialize>>(&self, args: O::Args) -> Admitted<O> {
        self.admit_as(&self.me, args).await
    }

    pub async fn admit_as<O: Operation<Args: Serialize>>(
        &self,
        caller: &Caller,
        args: O::Args,
    ) -> Admitted<O> {
        let raw = RawCall::of(&args).unwrap();
        let admitted = self.sanctum.gate().admit(caller, raw).await;
        admitted.unwrap_or_else(|why| panic!("{}: {why}", O::NAME))
    }

    /// `f` over the rows of `athanor`.
    pub async fn read<T: Send + 'static>(
        &self,
        athanor: AthanorId,
        f: impl FnOnce(&Compendium, &arca::AthanorRead<'_, '_>) -> Result<T, Refusal> + Send + 'static,
    ) -> Result<T, Refusal> {
        let compendium = self.compendium.clone();
        let read = self.sanctum.store().read(move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            f(&compendium, &tx.athanor(&grant))
        });
        read.await
    }

    pub async fn activate(&self, named: &str) -> Result<u64, Refusal> {
        let args = EntryActivateArgs {
            entry: entry(named),
            changes: None,
        };
        let call = self.admit::<EntryActivate>(args).await;
        let answer = EntryHandlers::activate(&*self.compendium, call).await?;
        match answer {
            EntryActivateAnswer::Activated { revision, .. } => Ok(revision),
            EntryActivateAnswer::Asked { card } => panic!("{card} is asked"),
        }
    }

    /// Its person switches `named` off.
    pub async fn deactivate(&self, named: &str) -> Result<(), Refusal> {
        let args = EntryDeactivateArgs {
            entry: entry(named),
        };
        let call = self.admit::<EntryDeactivate>(args).await;
        match EntryHandlers::deactivate(&*self.compendium, call).await? {
            EntryDeactivateAnswer::Deactivated { entry } => {
                assert_eq!(entry.to_string(), named);
                Ok(())
            }
            EntryDeactivateAnswer::Asked { card } => panic!("{card} is asked"),
        }
    }

    /// The scrolls `me` uses, as whoever hands them to a program is told.
    pub async fn scrolls(&self) -> Vec<ActiveScroll> {
        let read = self.sanctum.store().read(|tx| {
            let grant = arca::testkit::athanor(tx, athanor_of(me()));
            Scrolls.active(tx, &grant)
        });
        read.await.unwrap()
    }

    /// Writes text files of a source, the first at the revision `at`, and
    /// answers what the last came to.
    pub async fn write(
        &self,
        named: &str,
        at: u64,
        files: &[(&str, &str)],
    ) -> Result<SourceWriteAnswer, Refusal> {
        let mut answer = SourceWriteAnswer::Written { revision: at };
        for (path, text) in files {
            // Each at what the one before it answered.
            let SourceWriteAnswer::Written { revision: at } = answer else {
                break;
            };
            let content = Some(Content::Text((*text).to_owned()));
            answer = self.write_one(named, at, path, content).await?;
        }
        Ok(answer)
    }

    /// Writes one file of a source, or removes it where it has no content.
    pub async fn write_one(
        &self,
        named: &str,
        at: u64,
        path: &str,
        content: Option<Content>,
    ) -> Result<SourceWriteAnswer, Refusal> {
        let args = SourceWriteArgs {
            entry: entry(named),
            at,
            path: path.to_owned(),
            remove: content.is_none().then_some(true),
            content,
        };
        let call = self.admit::<SourceWrite>(args).await;
        SourceHandlers::write(&*self.compendium, call).await
    }

    /// Every record another domain has been owed since it last looked: its
    /// kind and what it says.
    pub async fn heard(&self) -> Vec<(String, serde_json::Value)> {
        heard(self.sanctum.store()).await
    }
}

/// Every record a domain above Compendium has been owed in `store` since it
/// last looked: its kind and what it says.
pub async fn heard(store: &arca::Store) -> Vec<(String, serde_json::Value)> {
    let consumer = Arc::new(Hears(Mutex::default()));
    loop {
        match store.deliver(&consumer).await.unwrap() {
            Delivery::Passed(_) => {}
            Delivery::Idle => break,
            other => panic!("{other:?}"),
        }
    }
    let mut heard = consumer.0.lock().unwrap();
    std::mem::take(&mut heard)
}

/// A domain above Compendium that hears all it says, as Sanctum, Opus and
/// Aqua each hear some of it.
enum Heard {}

impl Domain for Heard {
    const PREFIX: &'static str = "heard_";
    const AFTER: &'static [&'static str] = &["compendium_"];
    const MIGRATIONS: &'static [Migration] = &[Migration {
        name: "0001_places",
        sql: "CREATE TABLE heard_cursors (consumer TEXT NOT NULL PRIMARY KEY, \
              seq INTEGER NOT NULL) STRICT; \
              CREATE TABLE heard_parked (consumer TEXT NOT NULL, seq INTEGER NOT NULL, \
              at INTEGER NOT NULL, PRIMARY KEY (consumer, seq)) STRICT",
    }];
    const TABLES: &'static [Table] = &[
        Table {
            name: "heard_cursors",
            scope: TableScope::Home,
        },
        Table {
            name: "heard_parked",
            scope: TableScope::Home,
        },
    ];
    const SEARCH: &'static [SearchIndex] = &[];
}

impl Statements for Heard {
    const ALL: &'static [Statement] = &[];
}

pub const HEARD: DomainSpec = DomainSpec::of::<Heard>().consuming(&[Hears::SPEC]);

struct Hears(Mutex<Vec<(String, serde_json::Value)>>);

const KINDS: [RecordKind; 4] = [
    ENTRY_ACTIVATED,
    ENTRY_DEACTIVATED,
    ENTRY_REMOVED,
    BUILD_ENDED,
];

impl Consumer for Hears {
    type Domain = Heard;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "heard.all",
        subscribes: &KINDS,
        cursors: "heard_cursors",
        parked: "heard_parked",
        undone: "It is not heard.",
    };

    fn react<'x>(&self, _tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let kind = KINDS.into_iter().find(|kind| record.is(*kind)).unwrap();
        let mut heard = self.0.lock().unwrap();
        heard.push((kind.name().to_owned(), record.read()?));
        Ok(Reaction::Done)
    }
}
