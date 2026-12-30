// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Which Locus an athanor's work goes to.
//!
//! A home has one of its own, or none. Whoever hosts it may give it places
//! beside that on nodes of the hosting group that run virtual machines
//! (`ports::LocusPlaces`): there an athanor's programs run, each person's in
//! their own. Its runs and its builds keep nothing between them, and stay with
//! the home's own Locus where there is one.
//!
//! What a program keeps is on a disk, and a disk is on one node. So the node an
//! athanor was placed on first is written down before anything of it runs
//! there, and from then on it is placed on that node or nowhere, however long
//! that is not to be had: anywhere else its programs would begin with nothing.
//! The same holds for one whose disk the home's own Locus has.
//!
//! A place is held for as long as anything of the athanor's goes on there or
//! somebody is about to begin something, and a while longer. Then it is let go
//! of, and the last of a node's takes what the home is known by there with it.

pub(crate) mod rows;

use std::collections::{BTreeMap, BTreeSet};
use std::ops::Deref;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use arca::Lane;
use prima::digest::encode_hex;
use prima::task::{BoxFuture, Canceller, Exit, Token, Work};
use prima::{AthanorId, Class, HomeId, Reason, Refusal};
use sanctum::Sanctum;
use tokio::sync::{Notify, RwLock, oneshot};
use tokio::time::{Instant, sleep, timeout};

use self::rows::{Kept, Own};
use crate::Opus;
use crate::locus::{LocusClient, LocusEndpoint, UNAVAILABLE, random};
use crate::ports::{LocusPlaces, NoPlace, Placed, Room};
use crate::tables::OpusTables;

/// What is asked for a person's virtual machine: what it takes as it begins. It
/// grows and shrinks after that by what its node has.
const ROOM: Room = Room {
    memory_bytes: 1 << 30,
    processors: 2,
};
/// What is asked for whoever only looks a node over.
const NO_ROOM: Room = Room {
    memory_bytes: 1,
    processors: 1,
};
/// How long a place is held once nothing is there: the next that is begun finds
/// what the last one left, its machine among it.
const LEFT_AFTER: Duration = Duration::from_secs(60);
/// How often it is looked at whether anything is.
const LOOKS_EVERY: Duration = Duration::from_secs(10);
/// How long a home that closes is about giving its places up.
const LEAVES_WITHIN: Duration = Duration::from_secs(2);

const FULL: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("no_place"),
    "There is no room to run it just now. Try again later.",
);

/// Whom a place is for.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
enum Whom {
    Athanor(AthanorId),
    /// Whoever looks this node over for what is nobody's any more.
    Left(String),
}

impl Whom {
    const fn room(&self) -> Room {
        match self {
            Self::Athanor(_) => ROOM,
            Self::Left(_) => NO_ROOM,
        }
    }
}

/// A place that is held.
struct Held {
    node: String,
    handle: String,
    /// Everybody who is about to do something there has one of these.
    uses: Arc<()>,
    /// When something was last there.
    used_at: Instant,
    /// Whether the home may be known there no more, and is to ask for it again.
    is_doubted: bool,
}

/// A place that may be had at `node`, and that nobody here holds.
struct Owed {
    handle: String,
    node: String,
    memory_bytes: u64,
    /// Whether it was said to be.
    is_had: bool,
}

/// Why no place is had, and what is owed for having asked.
struct Unplaced {
    why: Refusal,
    owed: Option<Owed>,
}

impl From<Refusal> for Unplaced {
    fn from(why: Refusal) -> Self {
        Self { why, owed: None }
    }
}

/// A node where the home has a place.
struct Node {
    locus: Arc<LocusClient>,
    /// Cancelled once the home has none there, or has its place by another
    /// secret.
    over: Canceller,
    ended: Token,
}

#[derive(Default)]
struct Known {
    held: BTreeMap<Whom, Held>,
    nodes: BTreeMap<String, Node>,
    /// The athanors whose disk is written down to be with the home's own Locus.
    here: BTreeSet<AthanorId>,
    /// Whoever asks for a place for the same waits for the first who does.
    asking: BTreeMap<Whom, Arc<tokio::sync::Mutex<()>>>,
    /// The athanors that were erased by this opening. Nothing is written down of
    /// them any more.
    erased: BTreeSet<AthanorId>,
    /// Whether the home closes: it takes no more places.
    is_over: bool,
}

impl Known {
    /// Every place at a Locus that was heard not to know the home is in doubt.
    fn hears_doubts(&mut self) {
        for (node, there) in &self.nodes {
            if there.locus.doubt().is_taken() {
                let held = self.held.values_mut().filter(|held| held.node == *node);
                held.for_each(|held| held.is_doubted = true);
            }
        }
    }
}

struct Placing {
    places: Arc<dyn LocusPlaces>,
    sanctum: Arc<Sanctum>,
    /// Any number ask for places at once, and nobody does while the last of a
    /// node's is given up.
    turn: RwLock<()>,
    /// Told whenever there is another node.
    more: Notify,
}

struct Inner {
    home: HomeId,
    /// The home's own, which may be none.
    own: Arc<LocusClient>,
    placing: Option<Placing>,
    known: Mutex<Known>,
}

/// Every Locus of a home. Clones are the same.
#[derive(Clone)]
pub struct Loci(Arc<Inner>);

/// A home that is given no places has its own Locus alone.
impl From<Arc<LocusClient>> for Loci {
    fn from(own: Arc<LocusClient>) -> Self {
        Self::of(own, None)
    }
}

/// A Locus something is about to be asked of. The place there is held for as long
/// as this is.
pub(crate) struct At {
    locus: Arc<LocusClient>,
    _uses: Option<Arc<()>>,
}

impl Deref for At {
    type Target = Arc<LocusClient>;

    fn deref(&self) -> &Self::Target {
        &self.locus
    }
}

/// Waits for all of `works`, each beside the others.
pub(crate) async fn all(mut works: Vec<BoxFuture<'_, ()>>) {
    std::future::poll_fn(|cx| {
        works.retain_mut(|work| work.as_mut().poll(cx).is_pending());
        if works.is_empty() {
            std::task::Poll::Ready(())
        } else {
            std::task::Poll::Pending
        }
    })
    .await;
}

impl Loci {
    /// The home's own Locus and whoever gives it places on nodes besides.
    pub fn new(
        sanctum: Arc<Sanctum>,
        own: Arc<LocusClient>,
        places: Option<Arc<dyn LocusPlaces>>,
    ) -> Self {
        let placing = places.map(|places| Placing {
            places,
            sanctum,
            turn: RwLock::default(),
            more: Notify::new(),
        });
        Self::of(own, placing)
    }

    fn of(own: Arc<LocusClient>, placing: Option<Placing>) -> Self {
        Self(Arc::new(Inner {
            home: own.home(),
            own,
            placing,
            known: Mutex::default(),
        }))
    }

    fn known(&self) -> MutexGuard<'_, Known> {
        // Nothing panics while it holds this.
        self.0.known.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn own_client(&self) -> &Arc<LocusClient> {
        &self.0.own
    }

    /// The home's own Locus, where it has one.
    pub(crate) fn own_at(&self) -> Option<At> {
        self.0.own.endpoint().is_ok().then(|| self.own())
    }

    fn own(&self) -> At {
        At {
            locus: self.0.own.clone(),
            _uses: None,
        }
    }

    pub(crate) fn is_placing(&self) -> bool {
        self.0.placing.is_some()
    }

    /// Whether anything can run anywhere, or the refusal of a home for which
    /// nothing can.
    pub(crate) fn run_somewhere(&self) -> Result<(), Refusal> {
        if self.is_placing() {
            return Ok(());
        }
        self.0.own.endpoint().map(drop)
    }

    /// Every Locus the home is at now, its own first.
    pub(crate) fn all(&self) -> Vec<Arc<LocusClient>> {
        let mut all = vec![self.0.own.clone()];
        for node in self.known().nodes.values() {
            // A node may be the home's own.
            if !Arc::ptr_eq(&node.locus, &self.0.own) {
                all.push(node.locus.clone());
            }
        }
        all
    }

    /// The place `whom` has, unless it is `doubted` and only a sure one will do.
    fn held(&self, whom: &Whom, is_sure: bool) -> Option<At> {
        let mut known = self.known();
        known.hears_doubts();
        let held = known.held.get_mut(whom)?;
        if is_sure && held.is_doubted {
            return None;
        }
        held.used_at = Instant::now();
        let (node, uses) = (held.node.clone(), held.uses.clone());
        Some(At {
            locus: known.nodes.get(&node)?.locus.clone(),
            _uses: Some(uses),
        })
    }

    /// Where the programs of `athanor` are that run, or the refusal of one none
    /// of whose can.
    pub(crate) fn programs_now(&self, athanor: AthanorId) -> Result<At, Refusal> {
        if let Some(at) = self.held(&Whom::Athanor(athanor), false) {
            return Ok(at);
        }
        if !self.is_placing() || self.known().here.contains(&athanor) {
            return Ok(self.own());
        }
        Err(UNAVAILABLE)
    }

    /// Where the runs of `athanor` are, if they are anywhere now.
    pub(crate) fn runs_now(&self, athanor: AthanorId) -> Option<At> {
        if self.0.own.endpoint().is_ok() {
            return Some(self.own());
        }
        self.held(&Whom::Athanor(athanor), false)
    }

    /// Whether the programs of `athanor` are at a place, on a node that runs each
    /// person's in a virtual machine.
    pub(crate) fn is_placed(&self, athanor: AthanorId) -> bool {
        self.known().held.contains_key(&Whom::Athanor(athanor))
    }

    /// Whether `athanor` was erased by this opening.
    pub(crate) fn is_erased(&self, athanor: AthanorId) -> bool {
        self.known().erased.contains(&athanor)
    }

    /// Whether what `locus` says of a run of `athanor` is about one it has.
    pub(crate) fn has_runs(&self, locus: &Arc<LocusClient>, athanor: AthanorId) -> bool {
        self.runs_now(athanor)
            .is_some_and(|at| Arc::ptr_eq(&at, locus))
    }

    /// Whether what the service at `locus` says of a program of `athanor` is about
    /// one it has.
    pub(crate) fn has_programs(&self, locus: &LocusClient, athanor: AthanorId) -> bool {
        self.programs_now(athanor)
            .is_ok_and(|at| std::ptr::eq(&**at, locus))
    }

    /// Where a program of `athanor` is to run: a place is had for it, where the
    /// home is given any. Whatever it keeps is there, or was nowhere yet.
    pub(crate) async fn programs_at(
        &self,
        sanctum: &Arc<Sanctum>,
        athanor: AthanorId,
    ) -> Result<At, Refusal> {
        if self.known().here.contains(&athanor) {
            return Ok(self.own());
        }
        if self.is_placing() {
            return self.place(Whom::Athanor(athanor)).await;
        }
        self.with_own(sanctum, athanor).await
    }

    /// Where a run or a build of `athanor` is to go.
    pub(crate) async fn runs_at(&self, athanor: AthanorId) -> Result<At, Refusal> {
        if self.0.own.endpoint().is_ok() || !self.is_placing() {
            return Ok(self.own());
        }
        self.place(Whom::Athanor(athanor)).await
    }

    /// Where the builds of `athanor` go, for whoever only asks what that builds
    /// with: no room is had for it. None where it was placed nowhere yet.
    pub(crate) async fn builds_now(&self, athanor: AthanorId) -> Result<Option<At>, Refusal> {
        let now = self.runs_now(athanor);
        let Some(placing) = self.0.placing.as_ref().filter(|_| now.is_none()) else {
            return Ok(now);
        };
        let store = placing.sanctum.store();
        let kept = store.read(move |tx| rows::kept(&tx.home::<OpusTables>(), athanor));
        match kept.await? {
            Kept::There(node) => self.node(&node).await.map(Some),
            Kept::Here => Err(UNAVAILABLE),
            Kept::Nowhere => Ok(None),
        }
    }

    /// The node `node`, for whoever looks it over.
    pub(crate) async fn node(&self, node: &str) -> Result<At, Refusal> {
        self.place(Whom::Left(node.to_owned())).await
    }

    /// The home's own Locus, for whatever `athanor` keeps there. Refused where
    /// that is on a node.
    async fn with_own(&self, sanctum: &Arc<Sanctum>, athanor: AthanorId) -> Result<At, Refusal> {
        // A home that has none has nothing kept there.
        self.0.own.endpoint()?;
        let store = sanctum.store();
        let read = store.read(move |tx| {
            let home = tx.home::<OpusTables>();
            rows::disk(&home, athanor)
        });
        let own = match read.await? {
            Some(disk) if disk.node.is_some() => Own::Never,
            Some(_) => Own::Has,
            None => {
                let written = store.write(Lane::Control, move |tx| {
                    rows::is_here(&tx.home::<OpusTables>(), athanor)
                });
                written.await?
            }
        };
        match own {
            Own::Never => return Err(UNAVAILABLE),
            Own::May => {}
            Own::Has => drop(self.known().here.insert(athanor)),
        }
        Ok(self.own())
    }

    /// The place of `whom`, which is had where there is none. It is asked for by
    /// itself, so that whoever stops waiting for it leaves none behind that
    /// nobody knows of.
    async fn place(&self, whom: Whom) -> Result<At, Refusal> {
        if let Some(at) = self.held(&whom, true) {
            return Ok(at);
        }
        let placing = self.0.placing.as_ref().ok_or(UNAVAILABLE)?;
        let (tells, told) = oneshot::channel();
        let loci = self.clone();
        let asks = async move {
            let (had, owed) = match loci.asks(&whom).await {
                Ok(at) => (Ok(at), None),
                Err(Unplaced { why, owed }) => (Err(why), owed),
            };
            // Whoever asked may wait no more. It is let go of in its time.
            drop(tells.send(had));
            if let Some(owed) = owed {
                loci.gives_back(owed).await;
            }
        };
        let tasks = placing.sanctum.tasks();
        tasks.effect("opus.place", Box::pin(asks));
        told.await.unwrap_or(Err(UNAVAILABLE))
    }

    async fn asks(&self, whom: &Whom) -> Result<At, Unplaced> {
        let placing = self.0.placing.as_ref().ok_or(UNAVAILABLE)?;
        let asking = self.known().asking.entry(whom.clone()).or_default().clone();
        let _first = asking.lock().await;
        let _any = placing.turn.read().await;
        if let Some(at) = self.held(whom, true) {
            return Ok(at);
        }
        let node = match whom {
            Whom::Left(node) => Some(node.clone()),
            Whom::Athanor(athanor) => {
                let athanor = *athanor;
                let store = placing.sanctum.store();
                let kept = store.read(move |tx| rows::kept(&tx.home::<OpusTables>(), athanor));
                match kept.await.map_err(Refusal::from)? {
                    Kept::There(node) => Some(node),
                    Kept::Nowhere => None,
                    Kept::Here => {
                        self.0.own.endpoint()?;
                        self.known().here.insert(athanor);
                        return Ok(self.own());
                    }
                }
            }
        };
        let handle = {
            let known = self.known();
            if known.is_over {
                return Err(UNAVAILABLE.into());
            }
            known.held.get(whom).map(|held| held.handle.clone())
        };
        let handle = match handle {
            Some(handle) => handle,
            None => format!("h_{}", encode_hex(&random::<16>()?)),
        };
        let room = whom.room();
        let placed = placing.places.place(&handle, room, node.as_deref()).await;
        let owed = |node, is_had| Owed {
            handle: handle.clone(),
            node,
            memory_bytes: room.memory_bytes,
            is_had,
        };
        let Placed { node: at, endpoint } = match placed {
            Ok(placed) => placed,
            Err(NoPlace::Full) => return Err(FULL.into()),
            // It may have been had there for all that, and nobody heard.
            Err(NoPlace::Unavailable) => {
                return Err(Unplaced {
                    why: UNAVAILABLE,
                    owed: node.map(|node| owed(node, false)),
                });
            }
        };
        if let Whom::Athanor(athanor) = whom
            && node.is_none()
            && let Err(why) = self.is_on(placing, *athanor, &at).await
        {
            let owed = Some(owed(at, true));
            return Err(Unplaced { why, owed });
        }
        self.has(whom, at, handle, endpoint);
        placing.more.notify_one();
        Ok(self.held(whom, true).ok_or(UNAVAILABLE)?)
    }

    /// Gives back what nobody here has: the place, and what the home is known by
    /// at its node where it has no other there.
    async fn gives_back(&self, owed: Owed) {
        let Some(placing) = &self.0.placing else {
            return;
        };
        // Whatever else was on its way there has arrived by now, or never does.
        let _alone = placing.turn.write().await;
        let last = {
            let known = self.known();
            let mut held = known.held.values();
            held.all(|held| held.node != owed.node)
        };
        if last || owed.is_had {
            let released =
                placing
                    .places
                    .release(&owed.handle, &owed.node, owed.memory_bytes, last);
            released.await;
        }
    }

    /// Writes down that the disk of `athanor` is on `node`, or refuses it where
    /// it has one elsewhere by now, or is erased.
    async fn is_on(
        &self,
        placing: &Placing,
        athanor: AthanorId,
        node: &str,
    ) -> Result<(), Refusal> {
        let (loci, node) = (self.clone(), node.to_owned());
        let written = placing.sanctum.store().write(Lane::Normal, move |tx| {
            // An erasure says so as it commits, before this is let write.
            if loci.known().erased.contains(&athanor) {
                return Ok(false);
            }
            Ok::<_, Refusal>(rows::is_on(&tx.home::<OpusTables>(), athanor, &node)?)
        });
        written.await?.then_some(()).ok_or(UNAVAILABLE)
    }

    /// `whom` has the place `handle` on `node`, whose Locus is at `endpoint`.
    fn has(&self, whom: &Whom, node: String, handle: String, endpoint: LocusEndpoint) {
        let mut known = self.known();
        let known = &mut *known;
        // Before the client that has them may go.
        known.hears_doubts();
        // The same place is had by the same secret for as long as the home has
        // any there. By another it is another's part of the Locus, which has
        // nothing of what this home began.
        let is_same = |there: &Node| there.locus.is_at(&endpoint);
        if !known.nodes.get(&node).is_some_and(is_same) {
            // By the home's own secret it is the home's own Locus, wherever it is
            // said to be: one home has one part of each.
            let locus = if self.0.own.is_known_by(&endpoint.root) {
                self.0.own.clone()
            } else {
                // Runs go there only where the home has no Locus of its own.
                let has_runs = self.0.own.endpoint().is_err();
                let placed = LocusClient::placed(self.0.home, node.clone(), endpoint, has_runs);
                Arc::new(placed)
            };
            let (over, ended) = Token::new();
            let there = Node { locus, over, ended };
            if let Some(before) = known.nodes.insert(node.clone(), there) {
                before.over.cancel();
            }
        }
        let held = known.held.entry(whom.clone()).or_insert_with(|| Held {
            node: node.clone(),
            handle,
            uses: Arc::default(),
            used_at: Instant::now(),
            is_doubted: false,
        });
        held.is_doubted = false;
        // An athanor of the home's own Locus no more.
        if let Whom::Athanor(athanor) = whom {
            known.here.remove(athanor);
        }
    }

    /// `athanor` was erased. Nothing is written down of it from here on.
    pub(crate) fn erases(&self, athanor: AthanorId) {
        let mut known = self.known();
        known.erased.insert(athanor);
        known.here.remove(&athanor);
    }

    /// Lets go of each place that nothing was at for long enough, and asks again
    /// for each that is in doubt and in use: what goes on there asks for none.
    /// `is_busy` says of an athanor whether anything of it is there.
    async fn gives_up(&self, is_busy: impl Fn(&AthanorId) -> bool) {
        let Some(placing) = &self.0.placing else {
            return;
        };
        let (unused, doubted) = {
            let (mut known, mut doubted) = (self.known(), Vec::new());
            known.hears_doubts();
            for (whom, held) in &mut known.held {
                let is_at_work = matches!(whom, Whom::Athanor(athanor) if is_busy(athanor));
                if is_at_work || Arc::strong_count(&held.uses) > 1 {
                    held.used_at = Instant::now();
                    if held.is_doubted {
                        doubted.push(whom.clone());
                    }
                }
            }
            let held = known.held.iter();
            let unused = held.filter(|(_, held)| held.used_at.elapsed() >= LEFT_AFTER);
            let unused: Vec<Whom> = unused.map(|(whom, _)| whom.clone()).collect();
            (unused, doubted)
        };
        for whom in unused {
            let _alone = placing.turn.write().await;
            // Somebody may have come to it since.
            let gone = self.lets_go(&whom, |held| {
                Arc::strong_count(&held.uses) == 1 && held.used_at.elapsed() >= LEFT_AFTER
            });
            if let Some((held, last)) = gone {
                let bytes = whom.room().memory_bytes;
                // What is not heard is let go of as the home closes.
                let released = placing
                    .places
                    .release(&held.handle, &held.node, bytes, last);
                released.await;
            }
        }
        let asks = doubted.into_iter().map(|whom| {
            // One that is not had stays in doubt.
            Box::pin(async move { drop(self.place(whom).await) }) as BoxFuture<'_, ()>
        });
        all(asks.collect()).await;
    }

    /// Takes the place of `whom` out of those that are held, if `is_it`, and
    /// answers it and whether it was the last on its node.
    fn lets_go(&self, whom: &Whom, is_it: impl Fn(&Held) -> bool) -> Option<(Held, bool)> {
        let mut known = self.known();
        known.held.get(whom).filter(|held| is_it(held))?;
        let held = known.held.remove(whom)?;
        known.asking.remove(whom);
        let last = known.held.values().all(|other| other.node != held.node);
        if last && let Some(node) = known.nodes.remove(&held.node) {
            node.over.cancel();
        }
        Some((held, last))
    }

    /// Gives every place up, as the home closes. Whoever hosts it does so by
    /// itself where it hears nothing of this.
    async fn leaves(&self) {
        let Some(placing) = &self.0.placing else {
            return;
        };
        let all: Vec<Whom> = {
            let mut known = self.known();
            known.is_over = true;
            known.held.keys().cloned().collect()
        };
        let gone = all.iter().filter_map(|whom| {
            let (held, last) = self.lets_go(whom, |_| true)?;
            Some((held, last, whom.room().memory_bytes))
        });
        let gone: Vec<_> = gone.collect();
        let releases = async {
            for (held, last, bytes) in &gone {
                let released = placing
                    .places
                    .release(&held.handle, &held.node, *bytes, *last);
                released.await;
            }
        };
        drop(timeout(LEAVES_WITHIN, releases).await);
    }

    /// Each node whose Locus the home's runs go to, which was not told of yet,
    /// once there is one.
    async fn more(&self, told: &mut Vec<Arc<LocusClient>>) -> Vec<(Arc<LocusClient>, Token)> {
        loop {
            let Some(placing) = &self.0.placing else {
                return std::future::pending().await;
            };
            let new: Vec<_> = {
                let known = self.known();
                let is_there = |it: &Arc<LocusClient>| {
                    let mut nodes = known.nodes.values();
                    nodes.any(|node| Arc::ptr_eq(&node.locus, it))
                };
                told.retain(is_there);
                // The home is on its own Locus by itself, wherever that is, and
                // stays there once it has no place there.
                let is_own = |node: &Node| Arc::ptr_eq(&node.locus, &self.0.own);
                let nodes = known.nodes.values();
                let nodes = nodes.filter(|node| node.locus.has_runs() && !is_own(node));
                let is_new = |node: &&Node| !told.iter().any(|it| Arc::ptr_eq(it, &node.locus));
                let new = nodes.filter(is_new);
                new.map(|node| (node.locus.clone(), node.ended.clone()))
                    .collect()
            };
            if new.is_empty() {
                placing.more.notified().await;
            } else {
                told.extend(new.iter().map(|(locus, _)| locus.clone()));
                return new;
            }
        }
    }
}

impl Opus {
    /// Where a program of `athanor` is to run.
    pub(crate) async fn programs_at(&self, athanor: AthanorId) -> Result<At, Refusal> {
        self.loci.programs_at(&self.sanctum, athanor).await
    }

    /// Looks after the places the home has on nodes, until `token` is
    /// cancelled: it lets go of each that nothing is at, and of all of them as
    /// it ends.
    pub(crate) fn looks_after_places(&self) -> Work {
        let opus = self.clone();
        Box::new(move |token| {
            let opus = opus.clone();
            Box::pin(async move {
                let looks = async {
                    loop {
                        sleep(LOOKS_EVERY).await;
                        opus.gives_places_up().await;
                    }
                };
                tokio::select! {
                    () = token.cancelled() => {}
                    () = looks => {}
                }
                opus.loci.leaves().await;
                Exit::Done
            })
        })
    }

    async fn gives_places_up(&self) {
        let runs = self.locus.endpoint().is_err();
        let store = self.sanctum.store();
        let at_work = store.read(move |tx| rows::at_work(&tx.home::<OpusTables>(), runs));
        // What cannot be read may say that something is there.
        let Ok(mut at_work) = at_work.await else {
            return;
        };
        at_work.extend(self.held.athanors());
        let at_work: BTreeSet<AthanorId> = at_work.into_iter().collect();
        self.loci.gives_up(|it| at_work.contains(it)).await;
    }

    /// Keeps a home with no Locus of its own on that of each node where it has
    /// a place, for as long as it has one there.
    pub(crate) fn keeps_on_nodes(self: &Arc<Self>) -> Work {
        let opus = self.clone();
        Box::new(move |token| {
            let opus = opus.clone();
            Box::pin(async move {
                let keeps = async {
                    let (tasks, mut told) = (opus.sanctum.tasks(), Vec::new());
                    loop {
                        for (locus, ended) in opus.loci.more(&mut told).await {
                            let work = opus.keeps_on_locus(locus, ended, tasks.clone());
                            tasks.run("opus.locus", work);
                        }
                    }
                };
                tokio::select! {
                    () = token.cancelled() => {}
                    () = keeps => {}
                }
                Exit::Done
            })
        })
    }
}
