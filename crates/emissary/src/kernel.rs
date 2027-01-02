// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One kernel's socket, from its hello to its end: the calls it makes and the
//! streams it reads. Whoever carries a chat by the token it calls with has one
//! like it.
//!
//! Everything a call or a stream does is a task of its own, which finds the
//! socket's outbox closed once the socket is gone. A call is made all the
//! same: whoever made it asks again under its key.

use std::collections::BTreeMap;
use std::future::poll_fn;
use std::io::Cursor;
use std::pin::pin;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::task::Poll;
use std::time::Duration;

use arca::{Store, WallTime};
use hyper::body::Bytes;
use prima::op::Lane;
use prima::task::{Canceller, Token};
use prima::{Class, Operation as _, Reason, Refusal, Seq, SessionId, Stage, StreamName};
use sanctum::ops::{SessionEnd, SessionEndArgs};
use sanctum::{Caller, Ends, Event, RawCall, RawSubject, Subscription, Tracked};
use tokio::io::{AsyncRead, AsyncReadExt as _, AsyncWrite, BufReader};
use tokio::sync::{Semaphore, watch};
use tokio::time::{sleep, timeout, timeout_at};

use crate::Home;
use crate::asking::{Asking, Holder};
use crate::outbox::{Outbox, Saying};
use crate::places::{Held, Stranger};
use crate::right::{self, REVOKED_WITHIN};
use crate::socket::{self, Broken, Closing, Incoming, Reader};
use crate::sync::{self, Call, ENDED, GAP, Hello, REVOKED, Ready, Ret, Said, Sub};

/// How long a socket may be open before its kernel says hello.
pub(crate) const HELLO_WITHIN: Duration = Duration::from_secs(10);
/// How long nothing is said before the kernel is asked whether it is there,
/// and how often it may leave that unanswered.
pub(crate) const PING_EVERY: Duration = Duration::from_secs(5);
pub(crate) const MAX_UNANSWERED: u32 = 3;

/// The most of each at once (`emissary.md` §4.11): the streams and the calls
/// of a socket, the sockets of a session, a chat or a device, and the calls
/// of a session or a chat over HTTP, which are as many as a socket's.
pub(crate) const MAX_STREAMS: usize = 64;
pub(crate) const MAX_SOCKETS: usize = 8;
pub(crate) const MAX_CALLS: usize = 64;
/// The most items a stream may be asked for ahead.
pub(crate) const MAX_CREDIT: u32 = 1_024;

pub(crate) const BUSY: Refusal = Refusal::new(
    Class::RateLimited,
    Reason::new("too_many_at_once"),
    "Too many requests at once. Try again in a moment.",
)
.at(Stage::Surface);
pub(crate) const NOT_OFFERED: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("not_offered_here"),
    "This CYFR can't do that.",
)
.at(Stage::Known);

/// The room a stream's reader has given it.
struct Credits(watch::Sender<u32>);

impl Credits {
    fn of(credit: u32) -> Self {
        Self(watch::Sender::new(credit.min(MAX_CREDIT)))
    }

    fn add(&self, more: u32) {
        let added = |held: &u32| held.saturating_add(more).min(MAX_CREDIT);
        self.0.send_modify(|held| *held = added(held));
    }

    /// Takes one, once there is one.
    async fn take(&self) {
        let mut held = self.0.subscribe();
        // The sender is this very value's, so it is never gone.
        if held.wait_for(|held| *held > 0).await.is_ok() {
            self.0.send_modify(|held| *held = held.saturating_sub(1));
        }
    }
}

/// A stream that is read over the socket.
struct Open {
    over: Canceller,
    credits: Arc<Credits>,
}

pub(crate) struct Socket {
    pub(crate) home: Arc<Home>,
    pub(crate) out: Outbox,
    /// Cancelled once the socket is gone.
    pub(crate) gone: Token,
    streams: Mutex<BTreeMap<u64, Open>>,
    calls: Arc<Semaphore>,
    /// Held by a call of the socket's that ends its own session, until it
    /// is answered.
    leaves: Arc<Semaphore>,
    /// Held by a call that may take authority away and found the others at
    /// work: the next of its kind waits for it, and is not refused.
    takes_away: Arc<Semaphore>,
    /// How many pings there has been no word since.
    unanswered: AtomicU32,
}

/// Ready once the home's clock is at `at`, and never for none.
pub(crate) async fn reached(store: &Store, at: Option<WallTime>) {
    // The clock may be set while this waits.
    const LOOK_AGAIN: Duration = Duration::from_secs(60);
    let Some(at) = at else {
        return std::future::pending().await;
    };
    loop {
        let left = at.0.saturating_sub(store.now().0);
        if left == 0 {
            return;
        }
        sleep(Duration::from_millis(left).min(LOOK_AGAIN)).await;
    }
}

/// Carries a socket until either end closes it. `early` is what came over it
/// before it was one, `stranger` the place it has until it is known whose it
/// is, and `tracked` what ends it once the installation it came through the
/// link by may hold it no more.
pub(crate) async fn carry<S>(
    home: Arc<Home>,
    stream: S,
    early: Bytes,
    (asking, stranger): (Asking, Stranger),
    mut tracked: Option<Tracked>,
) where
    S: AsyncRead + AsyncWrite + Send + Unpin + 'static,
{
    // A stranger's until it is known whose it is, and one of their own from
    // then on. It is given back once the connection is gone, and not before:
    // it is dropped after both halves of that.
    let mut place: Held = Box::new(stranger);
    let (read, mut write) = tokio::io::split(stream);
    let mut reader = Reader::new(BufReader::new(Cursor::new(early).chain(read)));
    let (over, gone) = Token::new();
    let closing = home.closing();
    let socket = Arc::new(Socket {
        home,
        out: Outbox::default(),
        gone,
        streams: Mutex::default(),
        calls: Arc::new(Semaphore::new(MAX_CALLS)),
        leaves: Arc::new(Semaphore::new(1)),
        takes_away: Arc::new(Semaphore::new(1)),
        unanswered: AtomicU32::new(0),
    });
    // Whichever ends first, the last thing said is written, and nothing after
    // it.
    let hears = async {
        let why = socket.hears(&mut reader, asking, &mut place).await;
        socket.out.close(None, why);
    };
    // A kernel that finds its socket closed comes back and reads its streams
    // on from where it was. Told that they are over, it would not.
    let closes = async {
        closing.cancelled().await;
        socket.out.close(None, Closing::GoingAway);
    };
    // An installation the home lists no more holds nothing: its kernel is
    // told that there is no session for it here.
    let dropped = async {
        match tracked.as_mut() {
            Some(tracked) => tracked.ended().await,
            None => std::future::pending().await,
        }
        socket.out.revoke(sync::revoke(sync::SESSION_ENDED));
    };
    let mut says = pin!(socket.says(&mut write));
    tokio::select! {
        () = &mut says => {}
        () = hears => says.await,
        () = closes => says.await,
        () = dropped => says.await,
    }
    // Nothing more is written: whoever waits for something of theirs to be
    // waits no longer.
    socket.out.close(None, Closing::Done);
    over.cancel();
}

impl Socket {
    fn streams(&self) -> MutexGuard<'_, BTreeMap<u64, Open>> {
        self.streams.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Writes what there is to say until the last of it. It ends at once
    /// where the other side takes nothing, or says nothing for too long. What
    /// it was slow to take is not left there for it once it may not have it:
    /// a frame cannot be broken off, so the socket goes with it.
    async fn says<W: AsyncWrite + Unpin>(&self, to: &mut W) {
        loop {
            let next = timeout(PING_EVERY, self.out.next()).await;
            let last = matches!(next, Ok((Saying::Close(_), _)));
            let (saying, by) = next.map_or((None, None), |(saying, by)| (Some(saying), by));
            let written = async {
                match saying {
                    Some(Saying::Text(text)) => socket::say(to, &text).await,
                    Some(Saying::Pong(ping)) => socket::pong(to, &ping).await,
                    Some(Saying::Close(why)) => socket::close(to, why).await,
                    None if self.unanswered.fetch_add(1, Ordering::Relaxed) < MAX_UNANSWERED => {
                        socket::say(to, sync::PING).await
                    }
                    None => Err(std::io::ErrorKind::TimedOut.into()),
                }
            };
            let by = by.as_ref().map(|by| (self.home.sanctum.store(), by));
            let took = right::takes(written, by, self.out.last()).await;
            if took.is_err() || last {
                return;
            }
        }
    }

    /// Reads the socket to its end, and answers why there is no more of it.
    /// Once it is known whose it is, its `place` is one of theirs.
    async fn hears<R>(
        self: &Arc<Self>,
        reader: &mut Reader<R>,
        asking: Asking,
        place: &mut Held,
    ) -> Closing
    where
        R: AsyncRead + Unpin,
    {
        let hello = async {
            loop {
                match reader.next().await {
                    Ok(Incoming::Text(text)) => return Ok(Said::read(&text)),
                    Ok(Incoming::Ping(ping)) => self.out.pong(ping),
                    Ok(Incoming::Pong) => {}
                    Ok(Incoming::Close) => return Err(Closing::Done),
                    Err(why) => return Err(ended(why)),
                }
            }
        };
        match timeout(HELLO_WITHIN, hello).await {
            Ok(Ok(Some(Said::Hello(Hello { v, .. })))) if v == sync::VERSION => {}
            Ok(Err(why)) => return why,
            Ok(Ok(_)) | Err(_) => return Closing::Protocol,
        }
        let (holder, caller, let_go) = match self.found(&asking).await {
            Ok(Some(found)) => found,
            // Said over the socket and not by refusing it, so that a kernel
            // can tell this from a proxy that carries no socket.
            Ok(None) => {
                self.out
                    .close(Some(sync::revoke(sync::NO_SESSION)), Closing::Done);
                return Closing::Done;
            }
            // The home could not say, or it was tried too often from there.
            // The kernel asks again.
            Err(_) => return Closing::Overrun,
        };
        let Some(own) = self.home.holders.socket(&holder) else {
            return Closing::Overrun;
        };
        *place = own;
        let app = self.home.site.shell.as_ref().map(|shell| shell.app_hash());
        let activation = self.home.sanctum.store().activation();
        let app = app.unwrap_or_default();
        let ready = Ready::of(activation, &self.home.release, caller.session(), app);
        self.out.say(Lane::System, ready.write());
        let ends = match caller.session() {
            Some(session) => session.ends(self.home.sanctum.store()).or(&let_go),
            None => Ends::by(let_go),
        };
        self.out.is_had_by(ends.clone());
        let ends = self.clone().ends(ends);
        self.home.tasks.effect("sync.session", Box::pin(ends));

        loop {
            let said = match reader.next().await {
                Ok(said) => said,
                Err(why) => return ended(why),
            };
            self.unanswered.store(0, Ordering::Relaxed);
            // What could not be written is tried again by its next word.
            if let Some(session) = caller.session() {
                let _ = self.home.sanctum.people().is_open(session).await;
            }
            let heard = match said {
                Incoming::Text(text) => self.heard(&caller, &text).await,
                Incoming::Ping(ping) => {
                    self.out.pong(ping);
                    Ok(())
                }
                Incoming::Pong => Ok(()),
                Incoming::Close => Err(Closing::Done),
            };
            if let Err(why) = heard {
                return why;
            }
        }
    }

    /// Whoever asks, with what is cancelled once they may no more: the home
    /// lets their person in no more, or the chat they call by was paused or
    /// has ended. None for nobody.
    async fn found(&self, asking: &Asking) -> Result<Option<(Holder, Caller, Token)>, Refusal> {
        let sanctum = &self.home.sanctum;
        let first = asking.caller(sanctum).await?;
        let Some(person) = first.person() else {
            return Ok(None);
        };
        // Taken before the rows are read once more: a right that ends is
        // either refused there or heard of here.
        let let_go = sanctum.watch_execution(person, first.standing());
        let caller = asking.caller(sanctum).await?;
        Ok(Holder::of(&caller).map(|holder| (holder, caller, let_go)))
    }

    /// Tells whoever has the socket once `right`, which they have it by, is
    /// over, and closes it.
    async fn ends(self: Arc<Self>, right: Ends) {
        let store = self.home.sanctum.store();
        tokio::select! {
            () = self.gone.cancelled() => return,
            () = right::over(store, &right) => {}
        }
        let expired = right.expires_at().is_some_and(|at| store.now() >= at);
        let reason = match expired {
            true => sync::SESSION_EXPIRED,
            false => sync::SESSION_ENDED,
        };
        // Nothing that waited is written from here on. Whoever ended their
        // session by a call of this socket is answered first all the same, as
        // they are over HTTP. What they are told after it is within the same
        // moment.
        let until = self.out.last().leaves(REVOKED_WITHIN);
        let answered = timeout_at(until, self.leaves.acquire()).await;
        self.out.revoke(sync::revoke(reason));
        drop(answered);
    }

    /// One frame of the kernel's.
    async fn heard(self: &Arc<Self>, caller: &Caller, text: &str) -> Result<(), Closing> {
        match Said::read(text) {
            // It says hello once.
            None | Some(Said::Hello(_)) => return Err(Closing::Protocol),
            Some(Said::Call(call)) => self.calls(caller, call).await,
            Some(Said::Sub(sub)) => return self.reads(caller, sub),
            Some(Said::Unsub(unsub)) => self.reads_no_more(unsub.id),
            // One whose stream is over crossed its end on the way.
            Some(Said::Credit(credit)) => {
                if let Some(open) = self.streams().get(&credit.id) {
                    open.credits.add(credit.n);
                }
            }
            Some(Said::Pong) => {}
        }
        Ok(())
    }

    /// Makes a call, which is answered once the Gate has. The next frame is
    /// read meanwhile. One that may take authority away is not refused where
    /// the socket waits for too many already: it waits for the one before it.
    async fn calls(self: &Arc<Self>, caller: &Caller, call: Call) {
        let id = call.id;
        let answers = |outcome| self.out.say(Lane::System, Ret::of(id, outcome).write());
        let Some((name, raw)) = call.into_raw() else {
            return answers(Err(NOT_OFFERED.into()));
        };
        if !self.home.is_called_by_a_socket(&name) {
            return answers(Err(NOT_OFFERED.into()));
        }
        let one = match self.calls.clone().try_acquire_owned() {
            Ok(one) => Some(one),
            Err(_) => {
                let gate = self.home.sanctum.gate();
                if !gate.only_takes_away(caller, &name, &raw).await {
                    return answers(Err(BUSY.into()));
                }
                self.takes_away.clone().acquire_owned().await.ok()
            }
        };
        let own = caller.session().map(|session| session.id());
        let ends_own = name == SessionEnd::NAME && own.is_some() && ends(&raw) == own;
        let (socket, caller) = (self.clone(), caller.clone());
        let work = async move {
            let gate = socket.home.sanctum.gate();
            let leaving = match ends_own {
                true => socket.leaves.clone().acquire_owned().await.ok(),
                false => None,
            };
            let outcome = gate.dispatch(&caller, name, raw).await;
            let ret = Ret::of(id, outcome).write();
            // The one answer that goes out once the session is over, and what
            // is told after it waits until it has.
            if leaving.is_some() {
                socket.out.answers_last(ret);
                socket.out.settled().await;
            } else {
                socket.out.say(Lane::System, ret);
            }
            drop((one, leaving));
        };
        self.home.tasks.effect("sync.call", Box::pin(work));
    }

    fn reads(self: &Arc<Self>, caller: &Caller, sub: Sub) -> Result<(), Closing> {
        let refused = |reason| {
            self.out.say(Lane::Interactive, sync::end(sub.id, reason));
            Ok(())
        };
        let Some(name) = StreamName::parse(&sub.stream) else {
            return refused(sync::REFUSED);
        };
        let (over, ended) = Token::new();
        let credits = Arc::new(Credits::of(sub.credit));
        {
            let mut streams = self.streams();
            // Its numbers are its own to give, once each.
            if streams.contains_key(&sub.id) {
                return Err(Closing::Protocol);
            }
            if streams.len() >= MAX_STREAMS {
                return refused(sync::TOO_MANY);
            }
            let open = Open {
                over,
                credits: credits.clone(),
            };
            streams.insert(sub.id, open);
        }
        let over = ended.or(&self.gone);
        let carries = self
            .clone()
            .carries(caller.clone(), name, sub, credits, over);
        self.home.tasks.effect("sync.stream", Box::pin(carries));
        Ok(())
    }

    fn reads_no_more(&self, id: u64) {
        let mut streams = self.streams();
        if let Some(open) = streams.remove(&id) {
            open.over.cancel();
            self.out.drop_items(id);
        }
    }

    /// Reads one stream until it is over, or its kernel wants no more of it.
    async fn carries(
        self: Arc<Self>,
        caller: Caller,
        name: StreamName,
        sub: Sub,
        credits: Arc<Credits>,
        over: Token,
    ) {
        let (id, after) = (sub.id, sub.cursor.map(|place| place.0));
        let subject = RawSubject(sub.args.into());
        let gate = self.home.sanctum.gate();
        let opened = gate.subscribe(&caller, name.clone(), subject.clone(), after);
        let opened = tokio::select! {
            () = over.cancelled() => return,
            opened = opened => opened,
        };
        let (lane, reason) = match opened {
            // Past what is sent again: its reader starts from what is so now.
            Err(why) if why.class == Class::Stale => (Lane::Interactive, GAP),
            Err(_) => (Lane::Interactive, sync::REFUSED),
            Ok(mut opened) => {
                let (reason, last) = self.items(id, &mut opened, &credits, &over, after).await;
                let lane = opened.decl.lane;
                drop(opened);
                // A stream that has no more for a reader who fell behind
                // what is sent again is asked for once more, from where the
                // reader is: its owner says whether that is still kept.
                let behind = async {
                    let again = gate.subscribe(&caller, name, subject, last).await;
                    again.is_err_and(|why| why.class == Class::Stale)
                };
                let fell_behind = reason == ENDED && last.is_some() && behind.await;
                (lane, if fell_behind { GAP } else { reason })
            }
        };
        let mut streams = self.streams();
        if over.is_cancelled() {
            return;
        }
        streams.remove(&id);
        if reason == REVOKED {
            // None of it would be written any more.
            self.out.drop_items(id);
        }
        self.out.say(lane, sync::end(id, reason));
    }

    /// Says each item of `opened` as it comes, against the credit its reader
    /// gave and once there is room for it, and answers why there are no more
    /// and the place of the last its reader has, which had `after` before. One
    /// of the first lane needs neither.
    async fn items(
        &self,
        id: u64,
        opened: &mut Subscription,
        credits: &Credits,
        over: &Token,
        after: Option<Seq>,
    ) -> (&'static str, Option<Seq>) {
        let (lane, ends) = (opened.decl.lane, opened.ends.clone());
        let mut ended = pin!(right::over(self.home.sanctum.store(), &ends));
        let mut last = after;
        loop {
            // Its reader's word first, and only then an item.
            if lane != Lane::System {
                tokio::select! {
                    biased;
                    () = over.cancelled() => return (REVOKED, last),
                    () = &mut ended => return (REVOKED, last),
                    () = credits.take() => {}
                }
            }
            let (item, kept) = {
                let mut next = pin!(opened.items.next());
                loop {
                    let mut room = pin!(self.out.room());
                    room.as_mut().enable();
                    // It is asked for an item only while there is room for the
                    // largest, which is given back where none is there yet.
                    let comes = poll_fn(|cx| {
                        let kept = match lane {
                            Lane::System => None,
                            Lane::Interactive | Lane::Bulk => match self.out.keeps_room() {
                                None => return Poll::Ready(None),
                                kept => kept,
                            },
                        };
                        next.as_mut().poll(cx).map(|item| Some((item, kept)))
                    });
                    tokio::select! {
                        biased;
                        () = over.cancelled() => return (REVOKED, last),
                        () = &mut ended => return (REVOKED, last),
                        comes = comes => if let Some(comes) = comes {
                            break comes;
                        },
                    }
                    tokio::select! {
                        biased;
                        () = over.cancelled() => return (REVOKED, last),
                        () = &mut ended => return (REVOKED, last),
                        () = room => {}
                    }
                }
            };
            let Some(Event { seq, data }) = item else {
                return (if ends.have_come() { REVOKED } else { ENDED }, last);
            };
            {
                // Held while it is said, so that it is not said of a stream
                // its reader has just let go.
                let _streams = self.streams();
                if over.is_cancelled() {
                    return (REVOKED, last);
                }
                let text = sync::ev(id, seq, &data);
                self.out.item(lane, id, &ends, (text, kept));
            }
            last = Some(seq);
        }
    }
}

/// The session a call of `session.end` is to end, where it names one.
fn ends(call: &RawCall) -> Option<SessionId> {
    let args = serde_json::from_str::<SessionEndArgs>(call.args.get());
    args.ok().map(|args| args.session)
}

fn ended(why: Broken) -> Closing {
    match why {
        Broken::Cut => Closing::Done,
        Broken::Refused(why) => why,
    }
}
