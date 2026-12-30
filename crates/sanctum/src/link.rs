// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who may reach the home through the link: the installations it lists, the
//! ones it refused and may yet be let in, and what the link service is told
//! over its control channel (`prima::link`).
//!
//! A peer is an installation of the CYFR application, known by the tunnel
//! key it made for this home. How far it reaches is read from the home's
//! rows each time it is asked, and never remembered: a peer that is let in
//! no more is refused by the very next request.
//!
//! What is kept here is this opening's own memory, and gone with it: the
//! control channels that are open with the link each brought and the peers
//! each last reported, the sockets peers hold, the keys that are joining
//! and the requests of those that were refused. A commit that can take a
//! peer's reach away says so once it is through (`changed`), and whoever
//! holds a socket or a control channel reads again how its peers stand.

use std::collections::BTreeMap;
use std::future::poll_fn;
use std::pin::pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::task::Poll;
use std::time::Duration;

use arca::WriteTx;
use prima::digest::Digest;
use prima::link::{JoinCode, Path, PeerKey};
use prima::task::{Canceller, Token};
use prima::{Class, PersonId, Reason, Refusal, Stage};
use tokio::sync::{mpsc, watch};
use tokio::time::timeout;

use crate::Core;
use crate::rows::{DeviceState, Kept, LinkPeerRow};
use crate::tables::Rows;

/// The most keys that are joining at once, and how long one stays so from
/// when it was let in: the link service's next report ends it after that.
const MAX_JOINING: usize = 16;
const STAY_MS: u64 = 2 * 60 * 1_000;
/// How long a key that was let in as joining keeps its place though the
/// link service has not reported it yet: two of its reports.
const REPORT_MS: u64 = 60_000;
/// The most requests of refused keys that are kept, and for how long after
/// each last asked.
const MAX_PENDING: usize = 32;
const PENDING_MS: u64 = 2 * 60 * 1_000;
/// The most sockets joining peers hold at once, and any one of them.
const MAX_JOINING_SOCKETS: usize = 8;
const MAX_JOINING_SOCKETS_EACH: usize = 2;
/// The most a joining peer asks in a minute.
const MAX_JOINING_ASKS: u32 = 30;
const MINUTE_MS: u64 = 60_000;

/// Said to a peer the home does not list, whatever it asked for and
/// whether or not there is such a thing here.
pub const LINK_REFUSED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("link_refused"),
    "This CYFR does not let this installation in.",
)
.at(Stage::Surface);
const JOINING_FULL: Refusal = Refusal::new(
    Class::RateLimited,
    Reason::new("joining_full"),
    "Too many people are joining this CYFR at once. Try again in a moment.",
)
.at(Stage::Surface);
const ASKING_TOO_OFTEN: Refusal = Refusal::new(
    Class::RateLimited,
    Reason::new("asking_too_often"),
    "This is asked for more often than it can be done. Try again in a moment.",
)
.at(Stage::Surface);

/// How far a peer reaches.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Reach {
    /// It is listed as this person's installation: all of the home.
    Standing(PersonId),
    /// Nobody is set up here yet and the home has a setup token nobody has
    /// opened, so any peer may come to set it up, and reaches nothing else.
    Provisional,
    /// The home is open to someone new, or the peer is one a declared
    /// restore suspended and whose person is let in still: it may ask where
    /// accounts live and say a device's hello, and nothing else.
    Joining,
    Refused,
}

/// What a typed code names among the requests that wait.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Resolved {
    One(PeerKey),
    /// No request, or no code at all.
    None,
    /// Two requests share it: neither is meant, and both are forgotten.
    Ambiguous,
}

/// A request of a key that was not let in: when it last asked, in an order
/// that tells two of the same instant apart, and the code it shows.
struct Asked {
    at: u64,
    order: u64,
    code: String,
}

/// One open control channel.
struct Open {
    id: u64,
    link: String,
    /// The peers it last reported. None before its first report.
    report: Option<BTreeMap<PeerKey, Path>>,
    drops: mpsc::UnboundedSender<PeerKey>,
}

/// One socket a peer holds.
struct Held {
    id: u64,
    over: Canceller,
    /// It was opened on the little a joining peer reaches.
    joining: bool,
}

#[derive(Default)]
struct State {
    /// Numbers what is opened here, in the order it was.
    next: u64,
    /// The newest last.
    channels: Vec<Open>,
    sockets: BTreeMap<PeerKey, Vec<Held>>,
    /// The keys that are joining, each with when its stay began.
    joining: BTreeMap<PeerKey, u64>,
    /// How many sockets were made their person's since this opening began.
    let_in: u64,
    pending: BTreeMap<PeerKey, Asked>,
    /// How often each joining peer asked in the minute that began then.
    asks: BTreeMap<PeerKey, (u64, u32)>,
}

impl State {
    fn number(&mut self) -> u64 {
        self.next += 1;
        self.next
    }

    /// Tells the link service to drop `peer` on every open channel, and
    /// ends every socket it holds. It is told once: what was dropped is
    /// held and reported no more, until it comes again.
    fn lets_go(&mut self, peer: PeerKey) {
        for channel in &mut self.channels {
            // A channel that closed takes nothing.
            let _ = channel.drops.send(peer);
            if let Some(report) = &mut channel.report {
                report.remove(&peer);
            }
        }
        for held in self.sockets.remove(&peer).into_iter().flatten() {
            held.over.cancel();
        }
        self.joining.remove(&peer);
    }

    /// Ends each socket of `peer` that was not opened as a joining peer's.
    fn narrows(&mut self, peer: PeerKey) {
        let Some(held) = self.sockets.get_mut(&peer) else {
            return;
        };
        held.retain(|held| {
            if !held.joining {
                held.over.cancel();
            }
            held.joining
        });
        if held.is_empty() {
            self.sockets.remove(&peer);
        }
    }

    /// Whether `peer` is let in as joining at `now`: one that is joining
    /// keeps the stay it began, and another is let in while there is room.
    fn joins(&mut self, peer: PeerKey, now: u64) -> bool {
        self.joining
            .retain(|_, since| now.saturating_sub(*since) < STAY_MS);
        if self.joining.contains_key(&peer) {
            return true;
        }
        let room = self.joining.len() < MAX_JOINING;
        if room {
            self.joining.insert(peer, now);
        }
        room
    }

    /// Keeps the request of `peer`, which was not let in, in the place of
    /// the one that asked longest ago when there are too many.
    fn pends(&mut self, peer: PeerKey, now: u64) {
        self.pending
            .retain(|_, asked| now.saturating_sub(asked.at) <= PENDING_MS);
        let asked = Asked {
            at: now,
            order: self.number(),
            code: JoinCode::of(&peer).code,
        };
        self.pending.insert(peer, asked);
        if self.pending.len() > MAX_PENDING {
            let oldest = self.pending.iter().min_by_key(|(_, asked)| asked.order);
            if let Some(oldest) = oldest.map(|(peer, _)| *peer) {
                self.pending.remove(&oldest);
            }
        }
    }

    /// The reported peers that are joining past their stay. Those that are
    /// joining now are the ones the report names, each keeping the stay it
    /// began, beside the ones let in so lately that it may not name them
    /// yet.
    fn stayed(&mut self, reported: &[PeerKey], now: u64) -> Vec<PeerKey> {
        let held = std::mem::take(&mut self.joining);
        let since = |peer: &PeerKey| held.get(peer).copied().unwrap_or(now);
        let lately = held
            .iter()
            .filter(|(_, since)| now.saturating_sub(**since) < REPORT_MS);
        let mut joining: BTreeMap<_, _> = lately.map(|(peer, since)| (*peer, *since)).collect();
        joining.extend(reported.iter().map(|peer| (*peer, since(peer))));
        let over = |since: &u64| now.saturating_sub(*since) >= STAY_MS;
        let ended = joining.iter().filter(|(_, since)| over(since));
        let ended: Vec<_> = ended.map(|(peer, _)| *peer).collect();
        joining.retain(|_, since| !over(since));
        self.joining = joining;
        ended
    }
}

/// This opening's memory of the link.
pub(crate) struct Roster {
    state: Mutex<State>,
    /// Rises with every commit that may have taken a peer's reach away.
    changed: watch::Sender<u64>,
}

impl Default for Roster {
    fn default() -> Self {
        Self {
            state: Mutex::default(),
            changed: watch::Sender::new(0),
        }
    }
}

impl Roster {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Says, once `tx` has committed, that a peer may reach less than it
    /// did: a person or a device is let in no more, or the home was set up.
    pub(crate) fn changed(self: &Arc<Self>, tx: &WriteTx<'_>) {
        let roster = self.clone();
        tx.after_commit(move || roster.changed.send_modify(|times| *times += 1));
    }
}

/// Said to whoever comes with a word of their own through what waits for
/// somebody else to come back.
pub(crate) const ANOTHERS: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("installation_anothers"),
    "This installation waits for somebody else to come back. Use another one: what you brought is still good.",
);

/// How far `peer` reaches at `now`, as `rows` have it.
fn reach_in(rows: &Rows<'_, '_>, peer: &PeerKey, now: u64) -> Kept<Reach> {
    if let Some(row) = rows.link_peer(peer)? {
        let person = rows.person(row.person)?;
        let admitted = person.is_some_and(|person| person.admitted);
        let let_in = |device: Digest| -> Kept<bool> {
            let device = rows.device(&device)?;
            Ok(device
                .is_some_and(|it| it.state == DeviceState::Admitted && it.person == row.person))
        };
        let device_stands = row.device.map(let_in).transpose()?.unwrap_or(true);
        if admitted && !row.suspended && device_stands {
            return Ok(Reach::Standing(row.person));
        }
        // That key alone is a way back for its person, whatever else is open.
        if admitted && row.suspended {
            return Ok(Reach::Joining);
        }
    }
    if rows.people()? == 0 {
        // Whoever comes to set the home up brings its token, and there is
        // one to bring.
        let open = rows.setup()?.is_some_and(|row| row.spent_at.is_none());
        Ok(if open {
            Reach::Provisional
        } else {
            Reach::Refused
        })
    } else if rows.invitations_open(now)? > 0 {
        Ok(Reach::Joining)
    } else {
        Ok(Reach::Refused)
    }
}

/// Lists the installation `peer` as `person`'s, in the transaction that let
/// them or their `device` in through it. A peer that stands already stays
/// whose it is, and one they came through by a browser alone is the first
/// device's of theirs that is let in through it: it stands for as long as
/// that is, and is its way back. One that a restore suspended is the way back
/// of the one person and the one device it was of, and nobody else who comes
/// through it is let in: whatever they brought is good at another.
pub(crate) fn came_through(
    core: &Core,
    tx: &WriteTx<'_>,
    peer: &PeerKey,
    person: PersonId,
    device: Option<Digest>,
) -> Result<(), Refusal> {
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    if let Some(row) = rows.link_peer(peer)?.filter(|row| row.suspended) {
        match (row.device, device) {
            _ if row.person != person => return Err(ANOTHERS),
            (Some(its), Some(device)) if its != device => return Err(ANOTHERS),
            // By a browser they are let in, and it waits for their device.
            (Some(_), None) => return Ok(()),
            _ => {}
        }
    }
    let stands = match reach_in(&rows, peer, now)? {
        Reach::Standing(_) => rows.link_peer(peer)?,
        _ => None,
    };
    let row = match stands {
        Some(row) if row.person == person && row.device.is_none() && device.is_some() => {
            LinkPeerRow { device, ..row }
        }
        Some(_) => return Ok(()),
        None => LinkPeerRow {
            key: *peer,
            person,
            device,
            suspended: false,
            read_before: None,
            at: now,
        },
    };
    rows.put_link_peer(&row)?;
    // Whoever else was provisional or joining is read again.
    core.link.changed(tx);
    Ok(())
}

/// The link's roster, for whoever answers its listener.
pub struct Link {
    core: Arc<Core>,
}

impl Link {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.core.link.state()
    }

    /// How far `peer` reaches now.
    pub async fn reach(&self, peer: &PeerKey) -> Result<Reach, Refusal> {
        Ok(self.reaches(vec![*peer]).await?[0].1)
    }

    /// How far each of `peers` reaches now, in one look.
    async fn reaches(&self, peers: Vec<PeerKey>) -> Result<Vec<(PeerKey, Reach)>, Refusal> {
        let core = self.core.clone();
        let read = self.core.store.read(move |tx| {
            let (rows, now) = (core.rows(tx), core.store.now().0);
            let reach = |peer: PeerKey| Ok((peer, reach_in(&rows, &peer, now)?));
            peers.into_iter().map(reach).collect::<Kept<Vec<_>>>()
        });
        Ok(read.await?)
    }

    /// Counts one request of the joining peer `peer`, or refuses it past
    /// what one may ask in a minute.
    pub fn asks(&self, peer: &PeerKey) -> Result<(), Refusal> {
        let window = self.core.store.now().0 / MINUTE_MS;
        let mut state = self.state();
        state.asks.retain(|_, (began, _)| *began == window);
        let (_, asked) = state.asks.entry(*peer).or_insert((window, 0));
        if *asked >= MAX_JOINING_ASKS {
            return Err(ASKING_TOO_OFTEN);
        }
        *asked += 1;
        Ok(())
    }

    /// Answers the link service's `admit` of a key that is not connected:
    /// yes for a peer that stands or is provisional, yes for a joining one
    /// while there is room among the keys that are joining, no for any
    /// other. A key that was refused or is joining is kept as a request, so
    /// that its person can still let it in. None when the home's rows could
    /// not be read: that is no refusal, and the key asks again.
    pub async fn admit(&self, peer: PeerKey) -> Option<bool> {
        let reach = self.reach(&peer).await.ok()?;
        let now = self.core.store.now().0;
        let mut state = self.state();
        Some(match reach {
            Reach::Standing(_) | Reach::Provisional => true,
            Reach::Joining => {
                state.pends(peer, now);
                state.joins(peer, now)
            }
            Reach::Refused => {
                state.pends(peer, now);
                false
            }
        })
    }

    /// The request a person's typed code names, among those that wait.
    pub fn resolve(&self, typed: &str) -> Resolved {
        let Some(code) = JoinCode::typed(typed) else {
            return Resolved::None;
        };
        let now = self.core.store.now().0;
        let mut state = self.state();
        state
            .pending
            .retain(|_, asked| now.saturating_sub(asked.at) <= PENDING_MS);
        let named = state.pending.iter().filter(|(_, asked)| asked.code == code);
        let named: Vec<_> = named.map(|(peer, _)| *peer).collect();
        match named[..] {
            [] => Resolved::None,
            [peer] => Resolved::One(peer),
            _ => {
                state.pending.retain(|peer, _| !named.contains(peer));
                Resolved::Ambiguous
            }
        }
    }

    /// Opens a control channel that brought `link`. It is open for as long
    /// as what this answers is kept.
    pub fn channel_open(&self, link: String) -> Channel {
        let (drops, dropped) = mpsc::unbounded_channel();
        let mut state = self.state();
        let id = state.number();
        state.channels.push(Open {
            id,
            link,
            report: None,
            drops,
        });
        let changed = self.core.link.changed.subscribe();
        // What changed before it opened is nothing it reported a peer by.
        let read = Some(*changed.borrow());
        Channel {
            link: Self::new(self.core.clone()),
            id,
            dropped,
            changed,
            read,
        }
    }

    /// The link the newest open control channel brought, or none while
    /// none is open: the link service is not connected.
    pub fn link(&self) -> Option<String> {
        self.state().channels.last().map(|open| open.link.clone())
    }

    /// The path the connection of `peer` takes, as the newest open control
    /// channel last reported it. None for a peer that is not connected: one
    /// the report does not name or names as away, before that channel's
    /// first report, and while none is open.
    pub fn path(&self, peer: &PeerKey) -> Option<Path> {
        let state = self.state();
        let report = state.channels.last()?.report.as_ref()?;
        report.get(peer).copied().filter(|path| *path != Path::Away)
    }

    /// Takes a socket `peer` opens into account, so that it ends once the
    /// peer may hold it no more. One that is `joining` takes a seat among
    /// the sockets of joining peers, of which there are only so many. How
    /// the peer stands is read once more afterwards: one that is refused by
    /// then is told so by what this answers.
    pub fn track(&self, peer: PeerKey, joining: bool) -> Result<Tracked, Refusal> {
        let (over, ended) = Token::new();
        let mut state = self.state();
        if joining {
            let seated = |held: &&Held| held.joining;
            let all = state.sockets.values().flatten().filter(seated).count();
            let own = state.sockets.get(&peer).into_iter().flatten();
            if own.filter(seated).count() >= MAX_JOINING_SOCKETS_EACH {
                return Err(ASKING_TOO_OFTEN);
            }
            if all >= MAX_JOINING_SOCKETS {
                return Err(JOINING_FULL);
            }
        }
        let id = state.number();
        let held = Held { id, over, joining };
        state.sockets.entry(peer).or_default().push(held);
        Ok(Tracked {
            link: Self::new(self.core.clone()),
            peer,
            id,
            ended,
            changed: self.core.link.changed.subscribe(),
            // How the peer stands now is read at once.
            read: None,
        })
    }

    /// Reads again how each of `peers` stands, and ends what it may hold no
    /// more: all of a peer that is refused, which the link service is told
    /// to drop, and of one that is joining every socket that was not opened
    /// as a joining peer's. A peer that stands is counted as joining no
    /// more.
    ///
    /// None when the rows did not answer at all. What was read while a
    /// device was being let in is read once more: the commit that let it in
    /// may not have been in it, and its socket is no joining peer's by now.
    async fn read_again(&self, peers: Vec<PeerKey>) -> Option<Vec<(PeerKey, Reach)>> {
        loop {
            let let_in = self.state().let_in;
            let reaches = self.reaches(peers.clone()).await.ok()?;
            let mut state = self.state();
            if state.let_in != let_in {
                continue;
            }
            for (peer, reach) in &reaches {
                match reach {
                    Reach::Refused => state.lets_go(*peer),
                    Reach::Joining => state.narrows(*peer),
                    Reach::Standing(_) => {
                        state.joining.remove(peer);
                    }
                    Reach::Provisional => {}
                }
            }
            return Some(reaches);
        }
    }
}

/// Which of two came first.
enum First<A, B> {
    This(A),
    That(B),
}

/// What `this` or `that` answers, whichever does first, and `this` when
/// both have.
async fn first<A, B>(this: impl Future<Output = A>, that: impl Future<Output = B>) -> First<A, B> {
    let (mut this, mut that) = (pin!(this), pin!(that));
    poll_fn(|cx| match this.as_mut().poll(cx) {
        Poll::Ready(came) => Poll::Ready(First::This(came)),
        Poll::Pending => that.as_mut().poll(cx).map(First::That),
    })
    .await
}

/// How long rows that did not answer are left before they are asked again.
const ASK_AGAIN: Duration = Duration::from_secs(1);

/// The next change of what a peer may reach, or the time to read rows again
/// that were `unread` for not answering.
async fn changes(
    changed: &mut watch::Receiver<u64>,
    unread: bool,
) -> Result<(), watch::error::RecvError> {
    if unread {
        timeout(ASK_AGAIN, changed.changed())
            .await
            .unwrap_or(Ok(()))
    } else {
        changed.changed().await
    }
}

/// One open control channel, for whoever carries it.
pub struct Channel {
    link: Link,
    id: u64,
    dropped: mpsc::UnboundedReceiver<PeerKey>,
    changed: watch::Receiver<u64>,
    /// The last change its peers were read again after. One that waits is
    /// read by whoever asks next, though the one that heard of it stopped
    /// before it had.
    read: Option<u64>,
}

impl Channel {
    /// Answers the link service's `admit` (`Link::admit`).
    pub async fn admit(&self, peer: PeerKey) -> Option<bool> {
        self.link.admit(peer).await
    }

    /// Takes the link service's report of every peer it holds, in the place
    /// of this channel's last one. Each that is refused is dropped, and so
    /// is each that was joining for longer than a key stays so.
    pub async fn reconcile(&self, peers: Vec<(PeerKey, Path)>) {
        let report: BTreeMap<_, _> = peers.into_iter().collect();
        let named: Vec<_> = report.keys().copied().collect();
        {
            let mut state = self.link.state();
            let own = state.channels.iter_mut().find(|open| open.id == self.id);
            if let Some(own) = own {
                own.report = Some(report);
            }
        }
        // Rows that did not answer leave everyone as they were: the next
        // report reads them again.
        let reaches = self.link.read_again(named).await.unwrap_or_default();
        let joining = reaches.iter().filter(|(_, reach)| *reach == Reach::Joining);
        let joining: Vec<_> = joining.map(|(peer, _)| *peer).collect();
        let now = self.link.core.store.now().0;
        let mut state = self.link.state();
        for peer in state.stayed(&joining, now) {
            state.lets_go(peer);
        }
    }

    /// The next peer the link service is to be told to drop. Whenever a
    /// peer may reach less than it did, every peer that holds a socket or
    /// that this channel last reported is read again first.
    pub async fn dropped(&mut self) -> PeerKey {
        loop {
            let change = *self.changed.borrow_and_update();
            let mut unread = false;
            if self.read != Some(change) {
                let peers = {
                    let state = self.link.state();
                    let own = state.channels.iter().find(|open| open.id == self.id);
                    let reported = own.and_then(|open| open.report.as_ref());
                    let reported = reported.into_iter().flat_map(BTreeMap::keys);
                    let held = state.sockets.keys();
                    let mut peers: Vec<_> = held.chain(reported).copied().collect();
                    peers.sort_unstable();
                    peers.dedup();
                    peers
                };
                // Whoever stops waiting before this has it read again, and
                // so have rows that did not answer.
                match self.link.read_again(peers).await {
                    Some(_) => self.read = Some(change),
                    None => unread = true,
                }
            }
            let changes = changes(&mut self.changed, unread);
            match first(self.dropped.recv(), changes).await {
                First::This(Some(peer)) => return peer,
                // Neither is gone for as long as this is kept.
                First::This(None) | First::That(Err(_)) => return std::future::pending().await,
                First::That(Ok(())) => {}
            }
        }
    }
}

impl Drop for Channel {
    fn drop(&mut self) {
        let id = self.id;
        self.link.state().channels.retain(|open| open.id != id);
    }
}

/// One socket a peer holds, for whoever carries it.
pub struct Tracked {
    link: Link,
    peer: PeerKey,
    id: u64,
    ended: Token,
    changed: watch::Receiver<u64>,
    /// The last change the peer was read again after, as a channel keeps
    /// it. None before the first.
    read: Option<u64>,
}

impl Tracked {
    /// Ready once the peer may hold this socket no more: it is refused, or
    /// it is joining and this was not opened as a joining peer's.
    pub async fn ended(&mut self) {
        loop {
            let change = *self.changed.borrow_and_update();
            let mut unread = false;
            if self.read != Some(change) {
                // Whoever stops waiting before this has it read again, and
                // so have rows that did not answer.
                match self.link.read_again(vec![self.peer]).await {
                    Some(_) => self.read = Some(change),
                    None => unread = true,
                }
            }
            let changes = changes(&mut self.changed, unread);
            match first(self.ended.cancelled(), changes).await {
                First::This(()) => return,
                First::That(Err(_)) => return std::future::pending().await,
                First::That(Ok(())) => {}
            }
        }
    }

    /// The device that said hello over this socket was let in: the socket
    /// is a joining peer's no more, and its key gives back its place among
    /// the keys that are joining.
    pub fn let_in(&self) {
        let mut state = self.link.state();
        let held = state.sockets.get_mut(&self.peer).into_iter().flatten();
        for held in held.filter(|held| held.id == self.id) {
            held.joining = false;
        }
        state.joining.remove(&self.peer);
        state.let_in += 1;
    }
}

impl Drop for Tracked {
    fn drop(&mut self) {
        let mut state = self.link.state();
        if let Some(held) = state.sockets.get_mut(&self.peer) {
            held.retain(|held| held.id != self.id);
            if held.is_empty() {
                state.sockets.remove(&self.peer);
            }
        }
    }
}
