// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home for the tests of files: everyone sits in one shared thread and may
//! do whatever they ask, and a test says how much each may store.

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::sync::{Arc, Mutex};

use arca::testkit::Clock;
use arca::{AthanorRead, AthanorTx, BlobRef, Lane, Quota, StorageCeiling};
use compendium::Compendium;
use compendium::testkit::{FakeBuilds, Shelf, fill};
use prima::digest::Digest;
use prima::limits::CapacityCeiling;
use prima::task::BoxFuture;
use prima::{
    AthanorId, CardId, Catalog, Class, GateRejection, Generation, OfferId, PersonId, Reason,
    Refusal, ScopeId, ScopeSet, Seq, SharedThreadId, ThreadId, TurnId,
};
use sanctum::ops::system::{self, Verdict};
use sanctum::ops::{SystemCards, SystemHandlers, SystemSettle, SystemSettleArgs};
use sanctum::testing::{self, AllowGate, LiveGate, Parts, Rights, athanor_of, by_device, people};
use sanctum::{
    Admitted, Caller, Execution, ExecutionFences, Outcome, Place, RawCall, RawSubject, Sanctum,
    TurnClaim,
};
use serde_json::json;
use serde_json::value::to_raw_value;
use tokio::sync::oneshot;

use super::{Files, tree};
use crate::core::files::{FilePath, FolderPath};
use crate::ops::{
    FeedDelete, FeedHandlers, FeedList, FeedPause, FeedResume, FeedSet, FileDelete, FileHandlers,
    FileMove, FileOffer, FileOfferArgs, FileWrite, ScheduleDelete, ScheduleHandlers, ScheduleList,
    SchedulePause, ScheduleResume, ScheduleSet, ToolserverCall, ToolserverHandlers, WebhookDelete,
    WebhookHandlers,
};
use crate::triggers::tests::shipped;
use crate::{EgressPolicy, LocusClient, Opus};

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

    fn read_scopes(
        &self,
        rows: &AthanorRead<'_, '_>,
        execution: Execution,
    ) -> Result<Option<ScopeSet>, Refusal> {
        match execution {
            Execution::Run { run, attempt } => crate::ports::Fences.read_scopes(rows, run, attempt),
            Execution::Turn { .. } => self.0.read_scopes(rows, execution),
        }
    }

    fn place(
        &self,
        rows: &AthanorRead<'_, '_>,
        execution: Execution,
    ) -> Result<Option<Place>, Refusal> {
        self.0.place(rows, execution)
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
    fn ceiling(&self, payer: AthanorId) -> BoxFuture<'_, Result<StorageCeiling, Refusal>> {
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
            Ok(most
                .map_or(CapacityCeiling::Unlimited, CapacityCeiling::At)
                .into())
        })
    }
}

pub(crate) struct Home {
    pub(crate) opus: Opus,
    pub(crate) clock: Clock,
    /// Who may do what, in a home that lets everyone do as they ask.
    pub(super) rights: Rights,
    pub(super) rooms: Rooms,
    /// The turns whose steps are open.
    turns: testing::Fences,
    pub(crate) sender: PersonId,
    pub(crate) recipient: PersonId,
    /// Someone else who sits in the thread.
    pub(super) other: PersonId,
    pub(crate) thread: SharedThreadId,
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
pub(crate) async fn live_home() -> Home {
    let home = of(|parts| LiveGate.sanctum(parts));
    let (sanctum, seated) = (&home.opus.sanctum, people().seated);
    let callers = seated.map(by_device);
    testing::known(sanctum, &callers.each_ref()).await;
    testing::sits(sanctum, home.thread, &seated).await;
    home
}

/// The same, whose sender holds the shipped entries.
pub(crate) async fn shipped_home() -> Home {
    let mut home = live_home().await;
    let (sanctum, builds) = (home.opus.sanctum.clone(), Arc::new(FakeBuilds::default()));
    let quota = Arc::new(testing::NoQuota);
    let compendium = Arc::new(Compendium::new(
        sanctum,
        builds,
        Arc::new(testing::Outside::default()),
        quota,
        Vec::new(),
    ));
    let filled = fill(&compendium, athanor_of(home.sender), shipped());
    filled.await.unwrap();
    home.opus = Opus {
        compendium,
        ..home.opus
    };
    home
}

fn of(sanctum: impl FnOnce(Parts) -> Sanctum) -> Home {
    let (clock, rooms) = (arca::testkit::clock(), Rooms::default());
    let turns = testing::Fences::default();
    let parts = Parts {
        clock: clock.clone(),
        catalog: crate::ops::declare(sanctum::ops::declare(Catalog::default())),
        fences: Arc::new(Fences(turns.clone())),
        tools: Arc::new(crate::ports::ToolTable),
        ..Parts::default()
    };
    let sanctum = sanctum(parts.with_domains(&[compendium::DOMAIN, crate::DOMAIN]));
    let sanctum = Arc::new(sanctum);
    let compendium = Arc::new(Shelf::default().compendium(sanctum.clone()));
    let locus = Arc::new(LocusClient::new(sanctum.store().home(), None));
    let quota = Arc::new(rooms.clone());
    let outward = Arc::new(testing::Outside::default());
    let opus = Opus::new(
        sanctum,
        compendium,
        locus,
        EgressPolicy::default(),
        outward,
        quota,
        Arc::new(crate::testkit::NobodyWaits),
    );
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
pub(crate) type Everything = BTreeMap<String, Vec<u8>>;

impl Home {
    pub(super) fn files(&self) -> Files<'_> {
        self.opus.files()
    }

    /// A step of a turn of `person`'s, which is open.
    pub(crate) fn turn(&self, person: PersonId) -> Caller {
        self.turn_beside(person, None)
    }

    /// The same of one they asked beside the shared thread `beside`.
    pub(crate) fn turn_beside(&self, person: PersonId, beside: Option<SharedThreadId>) -> Caller {
        let (turn, fence) = (TurnId::mint(1, [1; 10]), Generation::FIRST);
        let step = Execution::Turn { turn, fence };
        self.turns.open(person, step);
        let place = Place::new(ThreadId::mint(1, [1; 10]), beside);
        self.turns.acts_at(person, step, place);
        Caller::Turn(TurnClaim::new(turn, fence, person, None))
    }

    /// That step has read `scopes` too.
    pub(crate) fn turn_reads(&self, person: PersonId, scopes: &ScopeSet) {
        let (turn, fence) = (TurnId::mint(1, [1; 10]), Generation::FIRST);
        self.turns
            .reads(person, Execution::Turn { turn, fence }, scopes);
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

    /// What `who` is answered by an operation that changes something, which is
    /// `named` as the catalog names it.
    pub(crate) async fn does(
        &self,
        who: &Caller,
        named: &str,
        args: serde_json::Value,
    ) -> Result<serde_json::Value, GateRejection> {
        let answered = self.outcome(who, named, args).await;
        answered.map(|answer| serde_json::from_str(answer.get()).unwrap())
    }

    /// The same as the Gate gives it, with what it was told from.
    pub(crate) async fn outcome(
        &self,
        who: &Caller,
        named: &str,
        args: serde_json::Value,
    ) -> Outcome {
        // However often a test does.
        testing::unhurried(&self.opus.sanctum);
        let (gate, opus) = (self.opus.sanctum.gate(), self.opus.clone());
        let raw = RawCall::new(to_raw_value(&args).unwrap().into());
        macro_rules! by {
            ($op:ty, $handler:path) => {{
                let first = move |call| -> BoxFuture<'static, _> {
                    Box::pin(async move { $handler(&opus, call).await })
                };
                gate.answer::<$op>(who, raw, first, sanctum::unrepeatable)
                    .await
            }};
        }
        match named {
            "feed.delete" => by!(FeedDelete, FeedHandlers::delete),
            "feed.list" => by!(FeedList, FeedHandlers::list),
            "feed.pause" => by!(FeedPause, FeedHandlers::pause),
            "feed.resume" => by!(FeedResume, FeedHandlers::resume),
            "feed.set" => by!(FeedSet, FeedHandlers::set),
            "file.delete" => by!(FileDelete, FileHandlers::delete),
            "file.move" => by!(FileMove, FileHandlers::r#move),
            "file.offer" => by!(FileOffer, FileHandlers::offer),
            "file.write" => by!(FileWrite, FileHandlers::write),
            "schedule.delete" => by!(ScheduleDelete, ScheduleHandlers::delete),
            "schedule.list" => by!(ScheduleList, ScheduleHandlers::list),
            "schedule.pause" => by!(SchedulePause, ScheduleHandlers::pause),
            "schedule.resume" => by!(ScheduleResume, ScheduleHandlers::resume),
            "schedule.set" => by!(ScheduleSet, ScheduleHandlers::set),
            "toolserver.call" => by!(ToolserverCall, ToolserverHandlers::call),
            "webhook.delete" => by!(WebhookDelete, WebhookHandlers::delete),
            _ => panic!("nobody here is asked to {named}"),
        }
    }

    /// The card that `who` has their person asked on, and nothing else is
    /// answered.
    pub(crate) async fn is_asked(
        &self,
        who: &Caller,
        named: &str,
        args: serde_json::Value,
    ) -> CardId {
        let answer = self.does(who, named, args).await.unwrap();
        let card = answer["asked"]["card"].as_str();
        let card = card.unwrap_or_else(|| panic!("{named} asked nobody: {answer}"));
        CardId::parse(card).unwrap()
    }

    /// Why `who` is refused.
    pub(crate) async fn is_refused(
        &self,
        who: &Caller,
        named: &str,
        args: serde_json::Value,
    ) -> String {
        let refused = self.does(who, named, args).await;
        let refused = refused.expect_err("it is refused");
        refused.refusal().reason.as_str().to_owned()
    }

    /// The sender answers a card that waits for them.
    pub(crate) async fn says(&self, card: CardId, verdict: Verdict) -> Result<(), Refusal> {
        let settles = SystemSettleArgs {
            card,
            revision: 0,
            verdict,
            signed: None,
        };
        let call = self.call::<SystemSettle>(self.sender, &settles).await;
        self.opus.sanctum.cards().settle(call).await.map(drop)
    }

    /// Every card the sender was ever asked on, in the order they were, as
    /// each is now.
    pub(crate) async fn cards(&self) -> Vec<system::Card> {
        let sanctum = &self.opus.sanctum;
        let every = RawSubject(to_raw_value(&json!({})).unwrap().into());
        let me = by_device(self.sender);
        let grant = sanctum.gate().open::<SystemCards>(&me, every).await;
        let cards = SystemHandlers::cards(&**sanctum, grant.unwrap(), Some(Seq(0)));
        let mut cards = cards.await.unwrap();
        let (mut known, mut found) = (BTreeSet::new(), Vec::new());
        loop {
            // The rows are in memory, so that whatever is there is there at
            // once, and only what is still to come is waited for.
            let next = tokio::task::unconstrained(cards.next());
            let next = tokio::select! {
                biased;
                next = next => next,
                () = std::future::ready(()) => return found,
            };
            let card = next.expect("the stream goes on").data;
            if known.insert(card.card) {
                found.push(card);
            }
        }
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
    pub(crate) async fn rows<T: Send + 'static>(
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

    /// `bytes` as `who` was charged for them, for a transaction to put in a
    /// place.
    pub(super) async fn stages(&self, who: PersonId, bytes: &[u8]) -> tree::Staged {
        let (blobs, size) = (&self.opus.blobs, bytes.len() as u64);
        let charge = tree::charge(blobs, athanor_of(who), size).await.unwrap();
        tree::stage(blobs, charge, bytes.to_vec()).await.unwrap()
    }

    pub(crate) async fn puts(&self, who: PersonId, path: &str, bytes: &[u8]) {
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
        crate::testkit::writes_from(&self.opus, who, path, bytes, drew_on).await;
    }

    pub(super) async fn deletes(&self, who: PersonId, path: &str) {
        let path = file(path);
        let there = self.rows(who, move |rows| tree::delete(rows, &path, None));
        assert_eq!(there.await.unwrap().files, 1);
    }

    pub(crate) async fn everything(&self, who: PersonId) -> Everything {
        let (mut folders, mut found) = (vec!["data/".to_owned()], Everything::new());
        while let Some(within) = folders.pop() {
            let folder = FolderPath::parse(&within).unwrap();
            let listed = self.rows(who, move |rows| tree::list(rows, &folder, "", 100));
            for entry in listed.await.unwrap() {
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
    /// of what someone without anything may store.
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
