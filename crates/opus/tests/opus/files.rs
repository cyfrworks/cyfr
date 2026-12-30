// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A person's files, and what they offer of them, in a home whose Gate
//! decides by its own rows: each call as it comes over the wire, and each
//! answer as it goes.

#[path = "files/crash.rs"]
mod crash;
#[path = "files/erased.rs"]
mod erased;
#[path = "files/offers.rs"]
mod offers;
#[path = "files/tree.rs"]
mod tree;

use std::collections::BTreeMap;
use std::path::Path;
use std::sync::{Arc, Mutex};

use arca::testkit::{self, Clock};
use arca::{AthanorRead, DomainSpec, FileStanding, LeaseKeeper, Opening, Quota, StorageCeiling};
use compendium::Compendium;
use compendium::testkit::Shelf;
use opus::ops::{
    FileAccept, FileDecline, FileDelete, FileHandlers, FileList, FileLook, FileMove, FileOffer,
    FileOffers, FileRead, FileWithdraw, FileWrite,
};
use opus::{EgressPolicy, LocusClient, Opus};
use prima::limits::CapacityCeiling;
use prima::task::{BoxFuture, Exit};
use prima::{AthanorId, Catalog, Generation, PersonId, Refusal, SharedThreadId, TurnId};
use sanctum::testing::{
    Directory, Inline, Outside, Parts, alice, athanor_of, by_device, neighbour, numbered, sits,
    unhurried,
};
use sanctum::{
    Caller, Execution, ExecutionFences, Foundation, Outcome, RawCall, Sanctum, TurnClaim,
};
use serde_json::value::to_raw_value;
use serde_json::{Value, json};

use crate::support::Folder;
use crate::support::signed_in;

/// What Opus says of an execution, as a home asks it. Every turn is at work.
struct Fences;

impl ExecutionFences for Fences {
    fn holds(&self, rows: &AthanorRead<'_, '_>, execution: Execution) -> Result<bool, Refusal> {
        match execution {
            Execution::Run { run, attempt } => opus::ports::Fences.holds(rows, run, attempt),
            Execution::Turn { .. } => Ok(true),
        }
    }
}

/// The most each person may store, where a test says so.
#[derive(Clone, Default)]
struct Rooms(Arc<Mutex<BTreeMap<AthanorId, u64>>>);

impl Rooms {
    fn at(&self, person: PersonId, most: u64) {
        self.0.lock().unwrap().insert(athanor_of(person), most);
    }
}

impl Quota for Rooms {
    fn ceiling(&self, payer: AthanorId) -> BoxFuture<'_, Result<StorageCeiling, Refusal>> {
        let most = self.0.lock().unwrap().get(&payer).copied();
        let ceiling = most.map_or(CapacityCeiling::Unlimited, CapacityCeiling::At);
        Box::pin(async move { Ok(ceiling.into()) })
    }
}

const DOMAINS: &[DomainSpec] = &[sanctum::DOMAIN, compendium::DOMAIN, opus::DOMAIN];

/// Four people the home lets in, beside whoever administers it where there
/// is a folder of it. The first three sit in one thread.
struct Home {
    sanctum: Arc<Sanctum>,
    compendium: Arc<Compendium>,
    opus: Arc<Opus>,
    clock: Clock,
    tasks: Arc<Inline>,
    rooms: Rooms,
    lease: LeaseKeeper,
    sender: PersonId,
    recipient: PersonId,
    other: PersonId,
    outsider: PersonId,
    thread: SharedThreadId,
}

impl Home {
    /// One whose rows are in memory.
    async fn new() -> Self {
        let clock = testkit::clock();
        let home = Self::over(testkit::opening_with_domains(&clock, DOMAINS), clock);
        home.settles().await;
        home
    }

    /// The home in `folder`, made there if there is none.
    async fn within(folder: &Path, clock: Clock) -> Self {
        let opening = testkit::opening_in(folder, None, DOMAINS, &clock).unwrap();
        let fresh = opening.standing == FileStanding::Fresh;
        let home = Self::over(opening, clock);
        if fresh {
            signed_in(&home.sanctum).await;
            home.settles().await;
        }
        home
    }

    fn over(opening: Opening, clock: Clock) -> Self {
        let Opening {
            store, cap, lease, ..
        } = opening;
        let tasks = Arc::new(Inline::default());
        let ports = Parts {
            clock: clock.clone(),
            catalog: opus::ops::declare(sanctum::ops::declare(Catalog::default())),
            fences: Arc::new(Fences),
            directory: Arc::new(Directory::holding(&[&alice()])),
            tasks: tasks.clone(),
            ..Parts::default()
        };
        let sanctum = Arc::new(Foundation::new(store, cap).open(ports.ports()));
        let compendium = Arc::new(Shelf::default().compendium(sanctum.clone()));
        let rooms = Rooms::default();
        let opus = Opus::new(
            sanctum.clone(),
            compendium.clone(),
            Arc::new(LocusClient::new(sanctum.store().home(), None)),
            EgressPolicy::default(),
            Arc::new(Outside::default()),
            Arc::new(rooms.clone()),
            Arc::new(opus::testkit::NobodyWaits),
        );
        let [sender, recipient, other, outsider] =
            [1, 2, 3, 4].map(|n| PersonId::mint(1, numbered(n)));
        let thread = SharedThreadId::mint(1, [1; 10]);
        Self {
            sanctum,
            compendium,
            opus: Arc::new(opus),
            clock,
            tasks,
            rooms,
            lease,
            sender,
            recipient,
            other,
            outsider,
            thread,
        }
    }

    async fn settles(&self) {
        for number in 1..=4 {
            neighbour(&self.sanctum, number).await;
        }
        let seated = [self.sender, self.recipient, self.other];
        sits(&self.sanctum, self.thread, &seated).await;
    }

    /// Lets the home go, for whoever opens it next.
    async fn closes(self) -> Clock {
        self.lease.release().await.unwrap();
        self.clock
    }

    /// Makes one call of the family by its operation's last word.
    async fn asks(&self, who: PersonId, named: &str, key: Option<&str>, args: Value) -> Outcome {
        self.asks_as(by_device(who), named, key, args).await
    }

    /// The same by a turn of theirs, which nothing was allowed.
    async fn asks_in_a_turn(&self, who: PersonId, named: &str, args: Value) -> Outcome {
        let turn = TurnId::mint(1, [1; 10]);
        let claim = TurnClaim::new(turn, Generation::FIRST, who, None);
        self.asks_as(Caller::Turn(claim), named, None, args).await
    }

    async fn asks_as(
        &self,
        caller: Caller,
        named: &str,
        key: Option<&str>,
        args: Value,
    ) -> Outcome {
        let gate = self.sanctum.gate();
        let raw = RawCall {
            idem: key.map(str::to_owned),
            ..RawCall::new(to_raw_value(&args).unwrap().into())
        };
        macro_rules! by {
            ($op:ty, $first:ident) => {{
                let first = self.opus.clone();
                let first = move |call| -> BoxFuture<'static, _> {
                    Box::pin(async move { FileHandlers::$first(&*first, call).await })
                };
                gate.answer::<$op>(&caller, raw, first, sanctum::unrepeatable)
                    .await
            }};
        }
        match named {
            "accept" => by!(FileAccept, accept),
            "decline" => by!(FileDecline, decline),
            "delete" => by!(FileDelete, delete),
            "list" => by!(FileList, list),
            "look" => by!(FileLook, look),
            "move" => by!(FileMove, r#move),
            "offers" => by!(FileOffers, offers),
            "read" => by!(FileRead, read),
            "withdraw" => by!(FileWithdraw, withdraw),
            "write" => by!(FileWrite, write),
            "offer" => {
                let (first, again) = (self.opus.clone(), self.opus.clone());
                gate.answer::<FileOffer>(
                    &caller,
                    raw,
                    move |call| Box::pin(async move { FileHandlers::offer(&*first, call).await }),
                    move |call| {
                        Box::pin(async move { FileHandlers::offer_repeat(&*again, call).await })
                    },
                )
                .await
            }
            _ => panic!("the family has no {named}"),
        }
    }

    /// What the call is answered.
    async fn ask(&self, who: PersonId, named: &str, args: Value) -> Value {
        answer(self.asks(who, named, None, args).await)
    }

    /// Why the call is refused.
    async fn refused(&self, who: PersonId, named: &str, args: Value) -> String {
        why(self.asks(who, named, None, args).await)
    }

    async fn writes(&self, who: PersonId, path: &str, text: &str) {
        // However often a test does.
        unhurried(&self.sanctum);
        let args = json!({ "path": path, "content": { "text": text } });
        let wrote = self.ask(who, "write", args).await;
        assert!(wrote.get("written").is_some(), "{wrote}");
    }

    /// The text of a file, or none where there is no file.
    async fn text(&self, who: PersonId, path: &str) -> Option<String> {
        let read = self.asks(who, "read", None, json!({ "path": path })).await;
        let read = read.map(|read| serde_json::from_str::<Value>(read.get()).unwrap());
        read.ok().map(|read| {
            read["piece"]["content"]["text"]
                .as_str()
                .unwrap()
                .to_owned()
        })
    }

    /// Every file a person has, by its path, with its text.
    async fn everything(&self, who: PersonId) -> BTreeMap<String, String> {
        let (mut folders, mut found) = (vec!["data/".to_owned()], BTreeMap::new());
        while let Some(folder) = folders.pop() {
            let listed = self.ask(who, "list", json!({ "folder": folder })).await;
            for entry in listed["files"]["files"].as_array().unwrap() {
                if let Some(name) = entry["folder"].as_str() {
                    folders.push(format!("{folder}{name}/"));
                } else {
                    let path = format!("{folder}{}", entry["file"]["name"].as_str().unwrap());
                    let text = self.text(who, &path).await.unwrap();
                    found.insert(path, text);
                }
            }
        }
        found
    }

    /// The sender offers these files of theirs to the recipient, some time
    /// after whatever was offered before.
    async fn offers(&self, paths: &[&str]) -> String {
        self.clock.advance_ms(1);
        let args = json!({ "thread": self.thread, "to": self.recipient, "files": paths });
        let offered = self.ask(self.sender, "offer", args).await;
        offered["offered"]["offer"].as_str().unwrap().to_owned()
    }

    /// What `who` is told of the offers in the thread.
    async fn sees(&self, who: PersonId) -> Vec<Value> {
        let listed = self.ask(who, "offers", json!({ "thread": self.thread }));
        let listed = listed.await;
        listed["offers"]["offers"].as_array().unwrap().clone()
    }

    /// How each offer stands, as `who` is told.
    async fn stands(&self, who: PersonId) -> Vec<String> {
        let offers = self.sees(who).await.into_iter();
        offers
            .map(|offer| offer["state"].as_str().unwrap().to_owned())
            .collect()
    }

    /// What names `offer` in a call about it.
    fn names(&self, offer: &str) -> Value {
        json!({ "thread": self.thread, "offer": offer })
    }

    fn takes(&self, offer: &str, folder: &str) -> Value {
        json!({ "thread": self.thread, "offer": offer, "folder": folder })
    }

    /// How many bytes a person is charged for, once what nobody holds is
    /// collected.
    async fn used(&self, who: PersonId) -> u64 {
        const ALL: u64 = 1 << 24;
        self.sanctum.store().collect().await.unwrap();
        let rooms = Rooms::default();
        rooms.at(who, ALL);
        let blobs = self.sanctum.store().blobs(Arc::new(rooms));
        let (mut fits, mut over) = (0, ALL + 1);
        while over - fits > 1 {
            let tried = (fits + over) / 2;
            match blobs.charge(athanor_of(who), tried).await {
                Ok(_) => fits = tried,
                Err(_) => over = tried,
            }
        }
        ALL - fits
    }

    /// Whether the thread has a copy of `bytes`.
    async fn copied(&self, bytes: &[u8]) -> bool {
        let blob = arca::BlobRef {
            scope: prima::ScopeId::Shared(self.thread),
            digest: prima::digest::Digest::of(bytes),
            size: bytes.len() as u64,
        };
        let blobs = self.sanctum.store().blobs(Arc::new(self.rooms.clone()));
        blobs.read(&blob).await.is_ok()
    }

    /// One round of the sweep Opus starts, which is told to end before it
    /// waits for the next.
    async fn sweeps(&self) {
        self.opus.start();
        let (cancel, sweep) = self.tasks.take("opus.files").expect("Opus sweeps");
        cancel.cancel();
        assert_eq!(sweep.await, Exit::Done);
    }
}

/// Gives `who`, who has had a file, so many under `data/many/` in the home of
/// `folder`, each at a revision of its own and written from one of so many
/// `threads`, as nothing writes them: nobody asks for their bytes.
fn has_many(folder: &Path, who: PersonId, files: u64, threads: u64) {
    let (athanor, digest) = (athanor_of(who), prima::digest::Digest::of(b""));
    let many = format!(
        "WITH RECURSIVE n (i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < {files}) \
         INSERT INTO opus_files (athanor_id, path, folder, digest, holder, size, revision, placed, \
         written_at, source_scopes, name_scopes, folder_scopes) SELECT '{athanor}', format('data/many/%06d', i), 'data/many/', \
         '{digest}', 'none:' || i, 0, i + t.revision, i + t.revision, 0, \
         json_array(format('sth_00000000-0001-7101-8101-%012x', i % {threads})), '[]', '[]' || char(10) \
         FROM n, opus_file_trees t WHERE t.athanor_id = '{athanor}'; \
         UPDATE opus_file_trees SET revision = revision + {files} WHERE athanor_id = '{athanor}'"
    );
    testkit::by_hand(folder, &many);
}

fn answer(answered: Outcome) -> Value {
    let answered = answered.unwrap_or_else(|why| panic!("{why}"));
    serde_json::from_str(answered.get()).unwrap()
}

fn why(answered: Outcome) -> String {
    let refused = answered.map(|answer| answer.answer).unwrap_err();
    refused.refusal().reason.as_str().to_owned()
}
