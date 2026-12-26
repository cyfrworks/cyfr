// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home for the tests of files: everyone sits in one shared thread and may
//! do whatever they ask, and a test says how much each may store.

use std::collections::{BTreeMap, VecDeque};
use std::sync::{Arc, Mutex};

use arca::testkit::Clock;
use arca::{AthanorRead, AthanorTx, BlobRef, Lane, Quota};
use compendium::testkit::Shelf;
use prima::digest::Digest;
use prima::limits::CapacityCeiling;
use prima::task::BoxFuture;
use prima::{
    AthanorId, Catalog, Class, Generation, OfferId, PersonId, Reason, Refusal, ScopeId, ScopeSet,
    SharedThreadId, TurnId,
};
use sanctum::testing::{self, AllowGate, LiveGate, Parts, Rights, athanor_of, by_device, people};
use sanctum::{Admitted, Caller, Execution, ExecutionFences, RawCall, Sanctum, TurnClaim};
use tokio::sync::oneshot;

use super::{Files, tree};
use crate::core::files::{FilePath, FolderPath};
use crate::ops::{FileOffer, FileOfferArgs};
use crate::testkit::NoPacks;
use crate::{LocusClient, Opus};

/// What Opus says of an execution, as a home asks it. A turn's step is open
/// where a test says so.
struct Fences(testing::Fences);

impl ExecutionFences for Fences {
    fn holds(&self, rows: &AthanorRead<'_, '_>, execution: Execution) -> Result<bool, Refusal> {
        match execution {
            Execution::Run { run, attempt } => crate::ports::Fences.holds(rows, run, attempt),
            Execution::Turn { .. } => self.0.holds(rows, execution),
        }
    }
}

/// How much each person may store, and who is made to wait as they are
/// asked: everyone is asked before anything of theirs is copied.
#[derive(Clone, Default)]
pub(super) struct Rooms(Arc<Mutex<Asked>>);

#[derive(Default)]
struct Asked {
    most: BTreeMap<AthanorId, u64>,
    /// How often anybody was asked.
    times: u32,
    unanswered: bool,
    waits: VecDeque<(oneshot::Sender<()>, oneshot::Receiver<()>)>,
}

/// Somebody who waits to be told how much there is room for.
pub(super) struct Waits {
    pub(super) came: oneshot::Receiver<()>,
    pub(super) go: oneshot::Sender<()>,
}

impl Rooms {
    pub(super) fn at(&self, person: PersonId, most: u64) {
        self.0.lock().unwrap().most.insert(athanor_of(person), most);
    }

    /// How often something was charged, or found no room.
    pub(super) fn asked(&self) -> u32 {
        self.0.lock().unwrap().times
    }

    /// Nobody can say how much there is room for, or somebody can again.
    pub(super) fn unanswered(&self, unanswered: bool) {
        self.0.lock().unwrap().unanswered = unanswered;
    }

    /// Whoever asks next waits until they are let go.
    pub(super) fn holds_next(&self) -> Waits {
        let ((reached, came), (go, held)) = (oneshot::channel(), oneshot::channel());
        self.0.lock().unwrap().waits.push_back((reached, held));
        Waits { came, go }
    }
}

const UNANSWERED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("quota_unread"),
    "Nobody can say.",
);

impl Quota for Rooms {
    fn ceiling(&self, payer: AthanorId) -> BoxFuture<'_, Result<CapacityCeiling, Refusal>> {
        let (most, unanswered, waits) = {
            let mut asked = self.0.lock().unwrap();
            asked.times += 1;
            let most = asked.most.get(&payer).copied();
            (most, asked.unanswered, asked.waits.pop_front())
        };
        Box::pin(async move {
            if let Some((reached, held)) = waits {
                let _ = reached.send(());
                let _ = held.await;
            }
            if unanswered {
                return Err(UNANSWERED);
            }
            Ok(most.map_or(CapacityCeiling::Unlimited, CapacityCeiling::At))
        })
    }
}

pub(super) struct Home {
    pub(super) opus: Opus,
    pub(super) clock: Clock,
    /// Who may do what, in a home that lets everyone do as they ask.
    pub(super) rights: Rights,
    pub(super) rooms: Rooms,
    /// The turns whose steps are open.
    turns: testing::Fences,
    pub(super) sender: PersonId,
    pub(super) recipient: PersonId,
    /// Someone else who sits in the thread.
    pub(super) other: PersonId,
    pub(super) thread: SharedThreadId,
}

/// One whose Gate lets everyone do as they ask.
pub(super) fn home() -> Home {
    let gate = AllowGate::default();
    let rights = gate.rights.clone();
    Home {
        rights,
        ..of(|parts| gate.sanctum(parts))
    }
}

/// One whose Gate decides by its own rows, with the same people in the same
/// thread.
pub(super) async fn live_home() -> Home {
    let home = of(|parts| LiveGate.sanctum(parts));
    let (sanctum, seated) = (&home.opus.sanctum, people().seated);
    let callers = seated.map(by_device);
    testing::known(sanctum, &callers.each_ref()).await;
    testing::sits(sanctum, home.thread, &seated).await;
    home
}

fn of(sanctum: impl FnOnce(Parts) -> Sanctum) -> Home {
    let (clock, rooms) = (arca::testkit::clock(), Rooms::default());
    let turns = testing::Fences::default();
    let parts = Parts {
        clock: clock.clone(),
        catalog: crate::ops::declare(sanctum::ops::declare(Catalog::default())),
        fences: Arc::new(Fences(turns.clone())),
        ..Parts::default()
    };
    let sanctum = sanctum(parts.with_domains(&[compendium::DOMAIN, crate::DOMAIN]));
    let sanctum = Arc::new(sanctum);
    let compendium = Arc::new(Shelf::default().compendium(sanctum.clone()));
    let locus = Arc::new(LocusClient::new(None));
    let quota = Arc::new(rooms.clone());
    let opus = Opus::new(sanctum, compendium, locus, Arc::new(NoPacks), quota);
    let [sender, recipient, other] = people().seated;
    Home {
        opus,
        clock,
        rights: Rights::default(),
        rooms,
        turns,
        sender,
        recipient,
        other,
        thread: people().thread,
    }
}

fn file(path: &str) -> FilePath {
    FilePath::parse(path).unwrap_or_else(|| panic!("{path} is no file's"))
}

/// Every file `person` has under `data/`, by its path.
pub(super) type Everything = BTreeMap<String, Vec<u8>>;

impl Home {
    pub(super) fn files(&self) -> Files<'_> {
        self.opus.files()
    }

    /// A step of a turn of `person`'s, which is open.
    pub(super) fn turn(&self, person: PersonId) -> Caller {
        let (turn, fence) = (TurnId::mint(1, [1; 10]), Generation::FIRST);
        self.turns.open(person, Execution::Turn { turn, fence });
        Caller::Turn(TurnClaim::new(turn, fence, person, None))
    }

    pub(super) async fn call<O: prima::Operation>(
        &self,
        who: PersonId,
        args: &O::Args,
    ) -> Admitted<O>
    where
        O::Args: serde::Serialize,
    {
        self.call_as(&by_device(who), args).await
    }

    pub(super) async fn call_as<O: prima::Operation>(
        &self,
        caller: &Caller,
        args: &O::Args,
    ) -> Admitted<O>
    where
        O::Args: serde::Serialize,
    {
        let gate = self.opus.sanctum.gate();
        let admitted = gate.admit::<O>(caller, RawCall::of(args).unwrap());
        admitted.await.unwrap_or_else(|why| panic!("{why}"))
    }

    /// The call that offers these files of the sender's to the recipient.
    pub(super) async fn offering(&self, caller: &Caller, names: &[&str]) -> Admitted<FileOffer> {
        let args = FileOfferArgs {
            thread: self.thread,
            to: self.recipient,
            files: names.iter().map(|name| format!("data/{name}")).collect(),
        };
        self.call_as(caller, &args).await
    }

    /// Offers these files, each written first.
    pub(super) async fn offers(&self, files: &[(&str, &[u8])]) -> OfferId {
        for (name, bytes) in files {
            self.puts(self.sender, &format!("data/{name}"), bytes).await;
        }
        let names: Vec<_> = files.iter().map(|(name, _)| *name).collect();
        let call = self.offering(&by_device(self.sender), &names).await;
        self.files().offer(call).await.unwrap().made().id
    }

    /// `f` in the rows of `who`.
    pub(super) async fn rows<T: Send + 'static>(
        &self,
        who: PersonId,
        f: impl FnOnce(&AthanorTx<'_, '_>) -> Result<T, Refusal> + Send + 'static,
    ) -> Result<T, Refusal> {
        let done = self.opus.sanctum.store().write(Lane::Normal, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor_of(who));
            f(&tx.athanor(&grant))
        });
        done.await
    }

    pub(super) async fn puts(&self, who: PersonId, path: &str, bytes: &[u8]) {
        self.puts_from(who, path, bytes, ScopeSet::new()).await;
    }

    /// Writes a file as a run of theirs does that had read `drew_on`.
    pub(super) async fn puts_from(
        &self,
        who: PersonId,
        path: &str,
        bytes: &[u8],
        drew_on: ScopeSet,
    ) {
        let staged = tree::stage(&self.opus.blobs, athanor_of(who), bytes.to_vec()).await;
        let (path, staged) = (file(path), staged.unwrap());
        let wrote = self.rows(who, move |rows| {
            tree::write(rows, &path, None, staged, &drew_on)
        });
        assert!(matches!(wrote.await, Ok(tree::Wrote::Written(_))));
    }

    pub(super) async fn deletes(&self, who: PersonId, path: &str) {
        let path = file(path);
        let there = self.rows(who, move |rows| tree::delete(rows, &path, None));
        assert_eq!(there.await.unwrap().files, 1);
    }

    pub(super) async fn everything(&self, who: PersonId) -> Everything {
        let (mut folders, mut found) = (vec!["data/".to_owned()], Everything::new());
        while let Some(within) = folders.pop() {
            let folder = FolderPath::parse(&within).unwrap();
            let listed = self.rows(who, move |rows| tree::list(rows, &folder, "", 100));
            for entry in listed.await.unwrap().0 {
                let path = format!("{within}{}", entry.name());
                if path.ends_with('/') {
                    folders.push(path);
                    continue;
                }
                let at = file(&path);
                let held = self.rows(who, move |rows| tree::find(rows, &at)).await;
                let bytes = tree::bytes(&self.opus.blobs, &held.unwrap().unwrap()).await;
                found.insert(path, bytes.unwrap());
            }
        }
        found
    }

    /// How many bytes `who` is charged for once the home has collected what
    /// was copied and never kept.
    pub(super) async fn used(&self, who: PersonId) -> u64 {
        self.opus.sanctum.store().collect().await.unwrap();
        self.charged(who).await
    }

    /// How many bytes `who` is charged for now, which is as much as they lack
    /// of what someone without anything may store. What was copied and never
    /// kept is theirs to pay for until it is collected.
    pub(super) async fn charged(&self, who: PersonId) -> u64 {
        const ALL: u64 = 1 << 16;
        let rooms = Rooms::default();
        rooms.at(who, ALL);
        let blobs = self.opus.sanctum.store().blobs(Arc::new(rooms));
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

    /// Whether anything of a person's or of the thread's is still copied
    /// under `bytes`.
    pub(super) async fn copied(&self, scope: ScopeId, bytes: &[u8]) -> bool {
        let blob = BlobRef {
            scope,
            digest: Digest::of(bytes),
            size: bytes.len() as u64,
        };
        self.opus.blobs.read(&blob).await.is_ok()
    }
}
