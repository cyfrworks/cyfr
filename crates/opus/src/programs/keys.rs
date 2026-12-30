// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a program asks its providers with a key it is never shown.
//!
//! Its driver passes each request on by the brain wire, and it goes from here
//! as one to a server of tools does: whoever answers for the session is found
//! to have the right still, the program to be as its person signed for it and
//! the key theirs to use for this very request, its host is looked up and
//! pinned, all of that is found again in a transaction of the writer, and the
//! teller attaches the key and sends it. The program says a path and no host:
//! where it goes is the address its person signed for with the key. The home
//! has the key no more than the program does.
//!
//! Requests go on beside whatever else is said on the wire, and also while
//! nobody hears the program: a turn may wait for its person for hours while
//! the program's helpers go on asking. So one task reads all that the process
//! of such a session writes. It keeps the program's own words for whoever has
//! the session, and passes the rest on itself. Each request ends with the
//! session, and as soon as its key may be used no more, however far it is.

use std::collections::{BTreeMap, VecDeque};
use std::future::{pending, poll_fn};
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::task::Poll;
use std::time::Duration;

use arca::{Head, Lane};
use prima::dest::Method;
use prima::digest::Digest;
use prima::net;
use prima::task::{BoxFuture, Canceller, Exit, Token};
use prima::teller::{Placement, RequestHead, SendLimits, Template};
use prima::{Class, PersonId, Refusal};
use sanctum::cards::Allowed;
use sanctum::{AUTHORITY_REDUCED, Attach, Attached, Execution};
use tokio::sync::{Notify, OwnedSemaphorePermit, Semaphore, watch};
use tokio::time::{Instant, sleep, timeout, timeout_at};

use super::BROKEN;
use super::held::{Live, lock};
use super::output::{LONGEST_LINE_BYTES, Line, Written};
use super::queue;
use super::rows::CORRUPT;
use super::sessions::{Enter, SESSION_OVER, entering, stands};
use crate::Opus;
use crate::core::Url;
use crate::core::egress::{asks_for_a_part, is_a_part};
use crate::core::session::Over;
use crate::locus::brain::command::Command;
use crate::locus::brain::event::Event;
use crate::locus::brain::relay::{
    Asked, Data, End, Headers, MAX_DATA_BYTES, MAX_REQUEST_BYTES, MAX_REQUESTS, More, Piece,
    Request, Response, Status, Told, Unsent, Verb,
};
use crate::locus::brain::value::Id;
use crate::ops::program::Key;
use crate::places::{Place, SESSION_WAITS, Shares, Use};
use crate::runs::undecided;

/// How much of a request's body is asked for ahead of what came of it.
const AHEAD_BYTES: u64 = 1 << 20;
/// The most bytes of the bodies of requests that the home holds for all of its
/// people at once, and for one of them, the pieces they are counted by, and
/// how long a request waits for its part of them. Whoever says that a body is
/// to come and sends none keeps room from their own requests alone.
const ROOM_BYTES: u64 = 4 * MAX_REQUEST_BYTES;
const SHARE_BYTES: u64 = MAX_REQUEST_BYTES;
const PIECE_BYTES: u64 = 64 << 10;
const ROOM_WAITS: Duration = Duration::from_secs(20);
/// How long a driver is waited for that said a body is to come.
const BODY_WITHIN: Duration = Duration::from_secs(60);
/// The most bytes of an answer, and how long all of it may take: a model may
/// think, and write, for a long time.
const MAX_ANSWER_BYTES: u64 = 256 << 20;
const ANSWERED_WITHIN: Duration = Duration::from_secs(60 * 60);
/// How often a driver is told of the end of a request that it surely was not
/// told of yet, and how long after, as it is what the store is asked again
/// after.
const RETRIES: u32 = 30;
const RETRY_EVERY: Duration = Duration::from_secs(1);
/// How long the lookup of a provider's host may take.
const FOUND_WITHIN: Duration = Duration::from_secs(10);
/// The most bytes of an answer that wait here for the driver to take them.
const MAX_WAITING_BYTES: usize = 256 << 10;
/// The most bytes that what a program says itself is kept in while nobody
/// asks for it, and what keeping a line takes beside its own bytes and its
/// place. While its longest line might go past them no more is read, of its
/// requests either.
const MAX_KEPT_BYTES: usize = 8 << 20;
const LINE_BYTES: usize = 32;

/// The room the bodies of requests have at once: the home's, and each
/// person's share of it.
pub(super) struct Room {
    home: Arc<Semaphore>,
    people: Shares<Semaphore>,
}

/// So many bytes, in pieces.
fn room_of(bytes: u64) -> Semaphore {
    let pieces = usize::try_from(bytes / PIECE_BYTES);
    Semaphore::new(pieces.unwrap_or(Semaphore::MAX_PERMITS))
}

impl Default for Room {
    fn default() -> Self {
        Self {
            home: Arc::new(room_of(ROOM_BYTES)),
            people: Shares::default(),
        }
    }
}

impl Room {
    /// Room for `bytes` of `whose`, or none in time: of their own first, so
    /// that nobody has more than their share waiting for the home's.
    async fn takes(&self, whose: PersonId, bytes: u64) -> Option<[OwnedSemaphorePermit; 2]> {
        let pieces = u32::try_from(bytes.div_ceil(PIECE_BYTES)).ok()?;
        let own = self.people.of(whose, || room_of(SHARE_BYTES));
        let both = async {
            let own = own.acquire_many_owned(pieces).await.ok()?;
            let home = self.home.clone().acquire_many_owned(pieces).await.ok()?;
            Some([own, home])
        };
        timeout(ROOM_WAITS, both).await.ok()?
    }
}

/// What the process of a session with a key wrote that is for whoever has the
/// session.
#[derive(Default)]
pub(super) struct Kept {
    lines: Mutex<Lines>,
    /// Told when there is another,
    more: Notify,
    /// and when one was taken.
    taken: Notify,
}

#[derive(Default)]
struct Lines {
    /// Each in no more than its own bytes take.
    next: VecDeque<Box<[u8]>>,
    /// What they are kept in beside their places.
    beside: usize,
    over: Option<Over>,
    /// Whether somebody reads for whoever has the session.
    is_read: bool,
}

impl Lines {
    fn keeps(&mut self, line: Vec<u8>) {
        self.beside += line.len() + LINE_BYTES;
        queue::keeps(&mut self.next, line.into());
    }

    /// Whether the longest line there is would still fit, with the place it
    /// takes.
    fn has_room(&self) -> bool {
        let places = queue::places(&self.next) * size_of::<Box<[u8]>>();
        places + self.beside + LONGEST_LINE_BYTES + LINE_BYTES <= MAX_KEPT_BYTES
    }

    fn takes(&mut self) -> Option<Vec<u8>> {
        let line = self.next.pop_front()?;
        self.beside -= line.len() + LINE_BYTES;
        // The places go with the last that was in one.
        if self.next.is_empty() {
            self.next = VecDeque::new();
        }
        Some(line.into())
    }
}

impl Kept {
    /// The next line. Whoever stops waiting has lost nothing, and its end is
    /// there for whoever asks again.
    async fn line(&self) -> Line {
        loop {
            let more = self.more.notified();
            {
                let mut lines = lock(&self.lines);
                if let Some(line) = lines.takes() {
                    self.taken.notify_one();
                    return Line::Said(line);
                }
                if let Some(over) = &lines.over {
                    return Line::Over(over.clone());
                }
            }
            more.await;
        }
    }

    fn keeps(&self, line: Line) {
        let mut lines = lock(&self.lines);
        match line {
            Line::Said(line) => lines.keeps(line),
            Line::Over(over) => {
                lines.over.get_or_insert(over);
            }
        }
        self.more.notify_one();
    }

    /// Once there is room for whatever comes next. Nothing is lost by the wait:
    /// the process is not read meanwhile, and waits as well.
    async fn has_room(&self) {
        loop {
            let taken = self.taken.notified();
            if lock(&self.lines).has_room() {
                return;
            }
            taken.await;
        }
    }
}

/// A request that goes on, as whoever reads the wire has it.
struct Going {
    came: Arc<Came>,
    /// Cancelled as its program waits for it no longer.
    leaves: Canceller,
}

/// What came of it by the wire.
#[derive(Default)]
struct Came {
    of: Mutex<Of>,
    more: Notify,
}

#[derive(Default)]
struct Of {
    /// Its body so far, how long it is to be, and how much of what was asked
    /// for has not come.
    body: Vec<u8>,
    whole: usize,
    asked: u64,
    /// How much more of its answer is taken.
    takes: u64,
    /// Whether its driver may be done with it, as it is told of its end or
    /// said that nobody waits for it.
    is_over: bool,
}

impl Came {
    /// Changes it as `what` does, where that may be.
    fn says(&self, what: impl FnOnce(&mut Of) -> bool) -> bool {
        let is_so = what(&mut lock(&self.of));
        self.more.notify_one();
        is_so
    }

    /// Its driver may have another in its place from here on.
    fn ends(&self) {
        lock(&self.of).is_over = true;
    }

    /// What `what` finds in it, once there is something.
    async fn once<T>(&self, mut what: impl FnMut(&mut Of) -> Option<T>) -> T {
        loop {
            let more = self.more.notified();
            if let Some(found) = what(&mut lock(&self.of)) {
                return found;
            }
            more.await;
        }
    }
}

/// Passes on what the program of one session asks.
struct Relay {
    opus: Opus,
    live: Arc<Live>,
}

/// Why nothing was sent of a request, or its answer is not whole.
type Unsaid = Result<(), Unsent>;

impl Live {
    /// The next line its driver writes that is none of a request's, for one
    /// who asks at a time. Whoever stops waiting has lost nothing.
    pub(super) async fn line(self: &Arc<Self>, opus: &Opus) -> Line {
        let Some(kept) = &self.kept else {
            return self.reads(opus).await.line().await;
        };
        if !std::mem::replace(&mut lock(&kept.lines).is_read, true) {
            Relay::starts(opus, self);
        }
        kept.line().await
    }
}

impl Relay {
    /// Has all that the process of `live` writes be read from here on.
    fn starts(opus: &Opus, live: &Arc<Live>) {
        let relay = Arc::new(Self {
            opus: opus.clone(),
            live: live.clone(),
        });
        let work = move |token: Token| -> BoxFuture<'static, Exit> {
            let relay = relay.clone();
            Box::pin(async move {
                tokio::select! {
                    () = token.cancelled() => {}
                    () = relay.reads() => {}
                }
                Exit::Done
            })
        };
        let tasks = opus.sanctum.tasks();
        tasks.run("opus.program_keys", Box::new(work));
    }

    /// Reads until the session is over. Every request it passes on ends with
    /// this.
    async fn reads(self: Arc<Self>) {
        let Some(kept) = &self.live.kept else {
            return;
        };
        let mut written = Written::of(&self.opus, &self.live);
        let mut going = BTreeMap::<Id, Going>::new();
        let mut each = Vec::<BoxFuture<'static, Id>>::new();
        loop {
            // It may be over while there is no room, and nobody makes any then.
            let line = async {
                kept.has_room().await;
                written.line().await
            };
            let line = tokio::select! {
                line = line => line,
                over = self.live.is_done() => Line::Over(over),
                id = any(&mut each) => {
                    going.remove(&id);
                    continue;
                }
            };
            let asked = match &line {
                Line::Over(_) => {
                    kept.keeps(line);
                    return;
                }
                Line::Said(said) => match Event::read(said) {
                    Ok(Event::Relay(asked)) => asked,
                    _ => {
                        kept.keeps(line);
                        continue;
                    }
                },
            };
            if let Asked::Request(request) = asked {
                // Another may come in the place of each that is over there and
                // not yet here.
                let on = going.values().filter(|it| !lock(&it.came.of).is_over);
                let has_room = on.count() < MAX_REQUESTS && going.len() < 2 * MAX_REQUESTS;
                if has_room
                    && !going.contains_key(&request.id)
                    && let Some((goes, next)) = self.goes(request)
                {
                    each.push(next);
                    going.insert(goes.0, goes.1);
                    continue;
                }
            } else if takes(&going, asked) {
                continue;
            }
            // The two do not agree on what was asked.
            let ended = Over::driver("out_of_turn");
            kept.keeps(Line::Over(ended.clone()));
            self.opus.ends(&self.live, ended).await;
            return;
        }
    }

    /// `request` as one that goes on, and what sees to it. None where it is
    /// longer than any may be.
    fn goes(self: &Arc<Self>, request: Request) -> Option<((Id, Going), BoxFuture<'static, Id>)> {
        let whole = usize::try_from(request.bytes).ok()?;
        if request.bytes > MAX_REQUEST_BYTES {
            return None;
        }
        let came = Arc::new(Came {
            of: Mutex::new(Of {
                whole,
                ..Of::default()
            }),
            more: Notify::new(),
        });
        let (leaves, left) = Token::new();
        let (relay, id, of) = (self.clone(), request.id.clone(), came.clone());
        let next = async move {
            let answered = tokio::select! {
                biased;
                () = left.cancelled() => return request.id,
                answered = relay.answers(&request, &of) => answered,
            };
            of.ends();
            let end = End {
                id: request.id.clone(),
                why: answered.err(),
            };
            relay.ends(end).await;
            request.id
        };
        Some(((id, Going { came, leaves }), Box::pin(next)))
    }

    /// Tells the driver something of a request.
    async fn tells(&self, told: Told) -> Result<(), Refusal> {
        let line = Command::Relay(told).line().map_err(|_| BROKEN)?;
        let reached = self.opus.gives_to(&self.live).await?;
        let given = reached.send(vec![line], false).await;
        self.opus.given(&self.live, given).await
    }

    /// Tells the driver that a request is over. One that is not told of it
    /// waits for ever: where it cannot be, or nobody knows whether it was, the
    /// session is over, as with any line that may not have arrived.
    async fn ends(&self, end: End) {
        for _ in 0..RETRIES {
            let told = self.tells(Told::Over(end.clone())).await;
            match told {
                Ok(()) => return,
                // How it ended is for whoever reads on to find.
                Err(_) if self.live.over().is_some() => return,
                Err(why) if why.class == Class::Uncertain => break,
                Err(why) if why.reason == SESSION_OVER.reason => return,
                Err(_) => sleep(RETRY_EVERY).await,
            }
        }
        self.opus.ends(&self.live, Over::UNREACHED).await;
    }

    async fn takes_more(&self, id: &Id, bytes: u64) -> Unsaid {
        let id = id.clone();
        let told = self.tells(Told::More(More { id, bytes })).await;
        told.map_err(|_| Unsent::Broken)
    }

    /// Sends `request`, and passes its answer on as it comes.
    async fn answers(&self, request: &Request, came: &Came) -> Unsaid {
        let path = request.path.as_str();
        let page = path.split_once('?').map_or(path, |(page, _)| page);
        let is_its = |it: &&Key| it.provider.wire() == request.provider;
        let key = self.live.asks.iter().find(is_its).ok_or(Unsent::Unfit)?;
        if !key.provider.is_asked_at(request.method, page) {
            return Err(Unsent::Unfit);
        }
        let room = self
            .opus
            .held
            .room
            .takes(self.live.person, request.bytes)
            .await;
        let room = room.ok_or(Unsent::Busy)?;
        let body = timeout(BODY_WITHIN, self.body(request, came)).await;
        let body = body.map_err(|_| Unsent::Broken)??;

        // From here on it is found out as soon as anything it stands on is
        // taken away.
        let store = self.opus.sanctum.store();
        let mut reduced = store.signal(Head::of(AUTHORITY_REDUCED));
        reduced.mark_unchanged();
        let until = Instant::now() + ANSWERED_WITHIN;
        let going = self.readies(request, key, body);
        let (place, allowed, attach) =
            timeout_at(until, going).await.map_err(|_| Unsent::Busy)??;
        let line = attach.line;
        let url = attach.head.url.clone();
        let goes = async {
            let answered = place.sends(allowed, attach).await;
            drop(room);
            let answered = answered.map_err(|why| not_sent(&why))?;
            self.passes(request, came, answered).await
        };
        // One watch for all of it, so that nothing is missed between.
        tokio::select! {
            went = timeout_at(until, goes) => went.map_err(|_| Unsent::Broken)?,
            () = self.stands_no_more(&mut reduced, request, &url, line) => Err(Unsent::Refused),
        }
    }

    /// The body of `request`, asked for as there is room for it.
    async fn body(&self, request: &Request, came: &Came) -> Result<Vec<u8>, Unsent> {
        let mut left = request.bytes;
        while left > 0 {
            let more = left.min(AHEAD_BYTES);
            left -= more;
            came.says(|of| {
                of.asked += more;
                true
            });
            self.takes_more(&request.id, more).await?;
            // Half of what was asked for is still to come as more is.
            let least = if left > 0 { AHEAD_BYTES / 2 } else { 0 };
            came.once(|of| (of.asked <= least).then_some(())).await;
        }
        Ok(came.once(|of| Some(std::mem::take(&mut of.body))).await)
    }

    /// `request` as it is to be sent, with leave to attach its key to it and a
    /// place for it. It has not left.
    async fn readies(
        &self,
        request: &Request,
        key: &Key,
        body: Vec<u8>,
    ) -> Result<(Place, Allowed, Attach), Unsent> {
        let person = self.live.person;
        let place = self.opus.place(person, Use::Ask, SESSION_WAITS).await;
        let place = place.map_err(|_| Unsent::Busy)?;
        let own = request.headers.pairs().filter(|(name, _)| {
            let is_ours = net::is_credential(name) || net::is_framing_or_override(name);
            !is_ours && !asks_for_a_part(name)
        });
        let headers = own.map(|(name, value)| (name.to_owned(), value.to_owned()));
        let head = RequestHead {
            method: method(request.method),
            url: format!("{}{}", key.url, request.path.as_str()),
            headers: headers.collect(),
        };
        let (name, template) = key.provider.placed();
        let (name, template) = (name.to_owned(), Template::parse(template));
        let template = template.map_err(|_| Unsent::Broken)?;
        let of = serde_json::to_vec(&(&head, Digest::of(&body))).map_err(|_| Unsent::Broken)?;
        let line = Digest::of(&of);
        let refused = |why: Refusal| not_sent(&why);
        let allowed = self.leave(request, &head.url, line).await;
        // An account's token that is about to end is renewed first.
        drop(
            self.opus
                .renewed(allowed.map_err(refused)?)
                .await
                .map_err(refused)?,
        );
        let address = self.pins(&head.url).await?;
        // The renewal and the lookup took their time: what a transaction of
        // the writer finds so now, and commits, is what goes.
        let allowed = self.leave(request, &head.url, line).await;
        let attach = Attach {
            line,
            address,
            placement: Placement::Header { name, template },
            field: None,
            limits: SendLimits {
                request_bytes: body.len() as u64,
                response_bytes: MAX_ANSWER_BYTES,
                timeout_ms: u64::try_from(ANSWERED_WITHIN.as_millis()).unwrap_or(u64::MAX),
            },
            head,
            body,
        };
        Ok((place, allowed.map_err(refused)?, attach))
    }

    /// Enters the rows of whoever answers for the session, whoever holds it by
    /// then.
    fn enters(&self) -> Enter {
        let (sanctum, live) = (self.opus.sanctum.clone(), self.live.clone());
        entering(move |tx| {
            let of = Execution::Run {
                run: live.id,
                attempt: live.generation(),
            };
            sanctum.enter_execution(tx, live.person, of, None)
        })
    }

    /// Leave to attach the key of `request` to it, as the request of the
    /// digest `line` to `url`, if all it stands on is so now: the session goes
    /// on, its program is as it was when it opened, and its person gives that
    /// the key still.
    async fn leave(&self, request: &Request, url: &str, line: Digest) -> Result<Allowed, Refusal> {
        let (enter, id) = (self.enters(), self.live.id);
        let (sanctum, url) = (self.opus.sanctum.clone(), url.to_owned());
        let provider = request.provider;
        let method = method(request.method);
        let store = self.opus.sanctum.store();
        let live = self.live.clone();
        let leave = store.write(Lane::Normal, move |tx| {
            let owner = enter(tx)?;
            let program = stands(&tx.athanor(&owner), id, None, |_, _| true)?;
            let signed = program.as_signed()?.ok_or(CORRUPT)?;
            let its = program.definition.keys.iter().zip(&signed.keys);
            let mut its = its.filter(|(key, _)| key.provider.wire() == provider);
            let (_, key) = its.next().ok_or(CORRUPT)?;
            live.uses(tx.now().0);
            let cards = sanctum.cards();
            cards.program_key(tx, &owner, (&signed, key), (method, &url), line)
        });
        leave.await
    }

    /// The address a request to `url` is pinned to.
    async fn pins(&self, url: &str) -> Result<SocketAddr, Unsent> {
        let to = Url::parse(url).ok_or(Unsent::Unfit)?;
        let at = match to.literal() {
            Some(address) => vec![address],
            None => {
                let found = timeout(FOUND_WITHIN, self.opus.names.lookup(to.name())).await;
                found.unwrap_or_default()
            }
        };
        let address = self.opus.egress.pick(to.name(), at);
        let address = address.ok_or(Unsent::Unreached)?;
        Ok(SocketAddr::new(address, to.port))
    }

    /// Once the key may not be used for `request` any more. It is asked each
    /// time anything is taken away from anybody.
    async fn stands_no_more(
        &self,
        reduced: &mut watch::Receiver<u64>,
        request: &Request,
        url: &str,
        line: Digest,
    ) {
        while reduced.changed().await.is_ok() {
            match self.leave(request, url, line).await {
                Ok(leave) => drop(leave),
                Err(why) if undecided(&why) => {
                    sleep(RETRY_EVERY).await;
                    reduced.mark_changed();
                }
                Err(_) => return,
            }
        }
        pending::<()>().await;
    }

    /// Passes `answered` on, no more of it than the driver takes.
    async fn passes(&self, request: &Request, came: &Came, mut answered: Attached) -> Unsaid {
        let status = Status::new(answered.status).ok_or(Unsent::Broken)?;
        // It would have the program go elsewhere, with a key that is for here;
        // and a key that is echoed in a part could be cut in two.
        if (300..400).contains(&answered.status) || is_a_part(answered.status, &answered.headers) {
            return Err(Unsent::Broken);
        }
        let headers = Headers::fitting(std::mem::take(&mut answered.headers));
        let id = request.id.clone();
        let response = Response {
            id,
            status,
            headers,
        };
        let broken = |_| Unsent::Broken;
        self.tells(Told::Response(response)).await.map_err(broken)?;
        // What comes while a line is on its way goes together as the next, and
        // a first word waits for no other.
        let (held, went) = (Mutex::new((Vec::new(), false)), Notify::new());
        let is_there = Notify::new();
        let reads = async {
            while let Some(piece) = answered.body.next().await {
                lock(&held).0.extend(piece.map_err(|_| Unsent::Broken)?);
                is_there.notify_one();
                while lock(&held).0.len() > MAX_WAITING_BYTES {
                    went.notified().await;
                }
            }
            lock(&held).1 = true;
            is_there.notify_one();
            Ok(())
        };
        let writes = async {
            loop {
                let most = loop {
                    let there = is_there.notified();
                    let (bytes, is_whole) = {
                        let held = lock(&held);
                        (held.0.len(), held.1)
                    };
                    if bytes > 0 {
                        break bytes.min(MAX_DATA_BYTES);
                    }
                    if is_whole {
                        return Ok(());
                    }
                    there.await;
                };
                let takes = came.once(|of| {
                    let takes = of.takes.min(most as u64);
                    of.takes -= takes;
                    usize::try_from(takes).ok().filter(|takes| *takes > 0)
                });
                let takes = takes.await;
                let data = {
                    let mut held = lock(&held);
                    let rest = held.0.split_off(takes);
                    std::mem::replace(&mut held.0, rest)
                };
                went.notify_one();
                let data = Data::new(data).ok_or(Unsent::Broken)?;
                let id = request.id.clone();
                let told = self.tells(Told::Body(Piece { id, data })).await;
                told.map_err(broken)?;
            }
        };
        tokio::try_join!(reads, writes).map(drop)
    }
}

const fn method(of: Verb) -> Method {
    match of {
        Verb::Get => Method::Get,
        Verb::Post => Method::Post,
    }
}

/// What a request that `why` is about came to. Of one the teller was handed and
/// cannot tell of, nobody can say whether it was sent.
fn not_sent(why: &Refusal) -> Unsent {
    match why.class {
        Class::Uncertain | Class::Internal => Unsent::Broken,
        Class::Unavailable | Class::Timeout => Unsent::Unreached,
        Class::RateLimited => Unsent::Busy,
        _ => Unsent::Refused,
    }
}

/// Takes what the driver says of one that goes on. False where it is none, or
/// says what it may not. One that is over here may still be spoken of there.
fn takes(going: &BTreeMap<Id, Going>, asked: Asked) -> bool {
    match asked {
        Asked::Request(_) => false,
        Asked::Dropped(id) => {
            if let Some(it) = going.get(&id) {
                it.came.ends();
                it.leaves.cancel();
            }
            true
        }
        Asked::More(More { id, bytes }) => going.get(&id).is_none_or(|it| {
            it.came.says(|of| {
                of.takes = of.takes.saturating_add(bytes);
                true
            })
        }),
        Asked::Body(Piece { id, data }) => going.get(&id).is_none_or(|it| {
            let data = data.bytes();
            it.came.says(|of| {
                let bytes = data.len() as u64;
                let is_asked = bytes <= of.asked;
                of.asked = of.asked.saturating_sub(bytes);
                of.body.extend(data);
                is_asked && of.body.len() <= of.whole
            })
        }),
    }
}

/// The first of `each` that is done, taken from among them. While there is
/// none it waits.
async fn any(each: &mut Vec<BoxFuture<'static, Id>>) -> Id {
    poll_fn(|cx| {
        for at in 0..each.len() {
            if let Poll::Ready(id) = each[at].as_mut().poll(cx) {
                drop(each.swap_remove(at));
                return Poll::Ready(id);
            }
        }
        Poll::Pending
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;

    impl Lines {
        /// What they are kept in, with the places nothing is in.
        fn held_bytes(&self) -> usize {
            self.next.capacity() * size_of::<Box<[u8]>>() + self.beside
        }
    }

    /// Whether `kept` has room for more just now.
    async fn has_room(kept: &Kept) -> bool {
        tokio::select! {
            biased;
            () = kept.has_room() => true,
            () = std::future::ready(()) => false,
        }
    }

    /// Lines that say nothing are kept in as much as any, and the last that
    /// there is room for may be the longest there is.
    #[tokio::test]
    async fn what_waits_for_its_reader_is_held_to_the_byte() {
        let longest = LONGEST_LINE_BYTES;
        for bytes in [0, 100, 1 << 20, longest] {
            let kept = Kept::default();
            let says = |bytes| kept.keeps(Line::Said(vec![b'x'; bytes]));
            let held = || lock(&kept.lines).held_bytes();
            let mut lines = 0;
            while has_room(&kept).await {
                says(bytes);
                lines += 1;
                assert!(held() <= MAX_KEPT_BYTES, "{lines} of {bytes}");
            }
            // It waits for the first that is taken away, or for as many as
            // make room for the longest.
            let waits = async {
                kept.has_room().await;
                says(longest);
                assert!(held() <= MAX_KEPT_BYTES, "{lines} of {bytes}");
            };
            let reads = async {
                for _ in 0..=lines {
                    assert!(matches!(kept.line().await, Line::Said(_)));
                    tokio::task::yield_now().await;
                }
            };
            tokio::join!(waits, reads);
            // Once somebody read them there is all of it again.
            assert!(has_room(&kept).await);
            assert_eq!(held(), 0);
        }
    }
}
