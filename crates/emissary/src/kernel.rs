// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One kernel's socket, from its hello to its end: the calls it makes, the
//! streams it reads and what its open frames say.
//!
//! Everything a call or a stream does is a task of its own, which finds the
//! socket's outbox closed once the socket is gone. A call is made all the
//! same: whoever made it asks again under its key.

use std::collections::BTreeMap;
use std::io::Cursor;
use std::pin::pin;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use arca::{Store, WallTime};
use hyper::body::Bytes;
use prima::op::Lane;
use prima::task::{Canceller, Token};
use prima::{Class, Ingress, Reason, Refusal, SessionId, Stage, StreamName};
use sanctum::{Caller, Event, PersonCaller, RawSubject, Session, SessionToken, Subscription};
use tokio::io::{AsyncRead, AsyncReadExt as _, AsyncWrite, BufReader};
use tokio::sync::{Semaphore, watch};
use tokio::time::{sleep, timeout};

use crate::outbox::{Outbox, Saying};
use crate::socket::{self, Broken, Closing, Incoming, Reader};
use crate::sync::{self, Call, Hello, Ready, Ret, Said, Sub};
use crate::{Home, router};

/// How long a socket may be open before its kernel says hello.
const HELLO_WITHIN: Duration = Duration::from_secs(10);
/// How long nothing is said before the kernel is asked whether it is there,
/// and how often it may leave that unanswered.
const PING_EVERY: Duration = Duration::from_secs(5);
const MAX_UNANSWERED: u32 = 3;
/// How long the other side may take to take one thing that is said.
const WRITE_WITHIN: Duration = Duration::from_secs(20);

/// The most of each at once (`emissary.md` §4.11).
const MAX_STREAMS: usize = 64;
pub(crate) const MAX_SOCKETS: usize = 8;
const MAX_CALLS: usize = 64;
const MAX_INVOKES: usize = 16;
/// The most items a stream may be asked for ahead.
const MAX_CREDIT: u32 = 1_024;

pub(crate) const BUSY: Refusal = Refusal::new(
    Class::RateLimited,
    Reason::new("too_many_at_once"),
    "This is asked for more often than it can be done. Try again in a moment.",
)
.at(Stage::Surface);
pub(crate) const NOT_OFFERED: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("not_offered_here"),
    "There is no such operation here.",
)
.at(Stage::Known);

/// What a request for a socket presented, looked at once its kernel has said
/// hello.
pub(crate) struct Asking {
    pub(crate) ingress: Ingress,
    /// The page it was asked from, and the session that page has. None for
    /// what is no page of the home's.
    pub(crate) session: Option<(String, SessionToken)>,
}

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
    pub(crate) invokes: Arc<Semaphore>,
    /// Rises when the kernel closes a frame.
    pub(crate) frames_closed: watch::Sender<u64>,
    /// How many pings there has been no word since.
    unanswered: AtomicU32,
}

/// One of the sockets of a session, for as long as this is kept.
struct Seat {
    home: Arc<Home>,
    session: SessionId,
}

impl Seat {
    fn take(home: &Arc<Home>, session: SessionId) -> Option<Self> {
        let mut sockets = home.sockets();
        let held = sockets.entry(session).or_default();
        (*held < MAX_SOCKETS).then(|| {
            *held += 1;
            Self {
                home: home.clone(),
                session,
            }
        })
    }
}

impl Drop for Seat {
    fn drop(&mut self) {
        let mut sockets = self.home.sockets();
        if let Some(held) = sockets.get_mut(&self.session) {
            *held -= 1;
            if *held == 0 {
                sockets.remove(&self.session);
            }
        }
    }
}

/// Ready once the home's clock is at `at`, and never for none.
async fn reached(store: &Store, at: Option<WallTime>) {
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
/// before it was one.
pub(crate) async fn carry<S>(home: Arc<Home>, stream: S, early: Bytes, asking: Asking)
where
    S: AsyncRead + AsyncWrite + Send + Unpin + 'static,
{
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
        invokes: Arc::new(Semaphore::new(MAX_INVOKES)),
        frames_closed: watch::Sender::new(0),
        unanswered: AtomicU32::new(0),
    });
    // Whichever ends first, the last thing said is written, and nothing after
    // it.
    let hears = async {
        let why = socket.hears(&mut reader, asking).await;
        socket.out.close(None, why);
    };
    // A kernel that finds its socket closed comes back and reads its streams
    // on from where it was. Told that they are over, it would not.
    let closes = async {
        closing.cancelled().await;
        socket.out.close(None, Closing::GoingAway);
    };
    let mut says = pin!(socket.says(&mut write));
    tokio::select! {
        () = &mut says => {}
        () = hears => says.await,
        () = closes => says.await,
    }
    over.cancel();
}

impl Socket {
    fn streams(&self) -> MutexGuard<'_, BTreeMap<u64, Open>> {
        self.streams.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Writes what there is to say until the last of it. It ends at once
    /// where the other side takes nothing, or says nothing for too long.
    async fn says<W: AsyncWrite + Unpin>(&self, to: &mut W) {
        loop {
            let next = timeout(PING_EVERY, self.out.next()).await;
            let last = matches!(next, Ok(Saying::Close(_)));
            let written = async {
                match next {
                    Ok(Saying::Text(text)) => socket::say(to, &text).await,
                    Ok(Saying::Pong(ping)) => socket::pong(to, &ping).await,
                    Ok(Saying::Close(why)) => socket::close(to, why).await,
                    Err(_) if self.unanswered.fetch_add(1, Ordering::Relaxed) < MAX_UNANSWERED => {
                        socket::say(to, sync::PING).await
                    }
                    Err(_) => Err(std::io::ErrorKind::TimedOut.into()),
                }
            };
            if !matches!(timeout(WRITE_WITHIN, written).await, Ok(Ok(()))) || last {
                return;
            }
        }
    }

    /// Reads the socket to its end, and answers why there is no more of it.
    async fn hears<R>(self: &Arc<Self>, reader: &mut Reader<R>, asking: Asking) -> Closing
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
        let found = match self.found(&asking).await {
            Ok(found) => found,
            // The home could not say. The kernel asks again.
            Err(_) => return Closing::Overrun,
        };
        let known = found.and_then(|(caller, let_go)| {
            let session = caller.session().cloned()?;
            Some((caller, session, let_go))
        });
        let (caller, session, let_go) = match known {
            Some(known) => known,
            // Said over the socket and not by refusing it, so that a kernel
            // can tell this from a proxy that carries no socket.
            None => {
                self.out
                    .close(Some(sync::revoke("no_session")), Closing::Done);
                return Closing::Done;
            }
        };
        let Some(_seat) = Seat::take(&self.home, session.id()) else {
            return Closing::Overrun;
        };
        let app = self.home.site.shell.as_ref().map(|shell| shell.app_hash());
        let activation = self.home.sanctum.store().activation();
        let ready = Ready::of(activation, &session, app.unwrap_or_default().to_owned());
        self.out.say(Lane::System, ready.write());
        let ends = self.clone().ends(session.clone(), let_go);
        self.home.tasks.effect("sync.session", Box::pin(ends));

        let caller = Caller::from(caller);
        loop {
            let said = match reader.next().await {
                Ok(said) => said,
                Err(why) => return ended(why),
            };
            self.unanswered.store(0, Ordering::Relaxed);
            let heard = match said {
                Incoming::Text(text) => self.heard(&caller, &session, &text),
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

    /// Whoever's session was presented, with what is cancelled once the home
    /// lets them in no more. None when it is no session.
    async fn found(&self, asking: &Asking) -> Result<Option<(PersonCaller, Token)>, Refusal> {
        let Some((origin, token)) = &asking.session else {
            return Ok(None);
        };
        let sanctum = &self.home.sanctum;
        let found = async || match sanctum
            .people()
            .session(token, origin, asking.ingress)
            .await
        {
            Ok(caller) => Ok(Some(caller)),
            Err(why) if why.class == Class::Unauthenticated => Ok(None),
            Err(why) => Err(why),
        };
        let Some(first) = found().await? else {
            return Ok(None);
        };
        // Taken before the rows are read once more: a right that ends is
        // either refused there or heard of here.
        let let_go = sanctum.watch_execution(first.person(), None);
        Ok(found().await?.map(|caller| (caller, let_go)))
    }

    /// Tells the kernel once its session is over, and closes the socket.
    async fn ends(self: Arc<Self>, session: Session, let_go: Token) {
        let store = self.home.sanctum.store();
        let expires = reached(store, Some(session.expires_at()));
        let reason = tokio::select! {
            () = self.gone.cancelled() => return,
            () = session.revoked().cancelled() => "ended",
            () = let_go.cancelled() => "ended",
            () = expires => "expired",
        };
        self.out.close(Some(sync::revoke(reason)), Closing::Done);
    }

    /// One frame of the kernel's.
    fn heard(
        self: &Arc<Self>,
        caller: &Caller,
        session: &Session,
        text: &str,
    ) -> Result<(), Closing> {
        match Said::read(text) {
            // It says hello once.
            None | Some(Said::Hello(_)) => return Err(Closing::Protocol),
            Some(Said::Call(call)) => self.calls(caller, call),
            Some(Said::Sub(sub)) => return self.reads(caller, sub),
            Some(Said::Unsub(unsub)) => self.reads_no_more(unsub.id),
            // One whose stream is over crossed its end on the way.
            Some(Said::Credit(credit)) => {
                if let Some(open) = self.streams().get(&credit.id) {
                    open.credits.add(credit.n);
                }
            }
            Some(Said::Frame(framed)) => router::heard(self, session, &framed),
            Some(Said::Pong) => {}
        }
        Ok(())
    }

    fn calls(self: &Arc<Self>, caller: &Caller, call: Call) {
        let id = call.id;
        let answers = |outcome| self.out.say(Lane::System, Ret::of(id, outcome).write());
        let Some((name, raw)) = call.into_raw(None) else {
            return answers(Err(NOT_OFFERED.into()));
        };
        let Ok(one) = self.calls.clone().try_acquire_owned() else {
            return answers(Err(BUSY.into()));
        };
        let (socket, caller) = (self.clone(), caller.clone());
        let work = async move {
            let gate = socket.home.sanctum.gate();
            let outcome = gate.dispatch(&caller, name, raw).await;
            socket.out.say(Lane::System, Ret::of(id, outcome).write());
            drop(one);
        };
        self.home.tasks.effect("sync.call", Box::pin(work));
    }

    fn reads(self: &Arc<Self>, caller: &Caller, sub: Sub) -> Result<(), Closing> {
        let refused = |reason| {
            self.out.say(Lane::Interactive, sync::end(sub.id, reason));
            Ok(())
        };
        let Some(name) = StreamName::parse(&sub.stream) else {
            return refused("refused");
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
                return refused("too_many");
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
        let gate = self.home.sanctum.gate();
        let opened = gate.subscribe(&caller, name, RawSubject(sub.args.into()), after);
        let opened = tokio::select! {
            () = over.cancelled() => return,
            opened = opened => opened,
        };
        let (lane, reason) = match opened {
            // Past what is sent again: its reader starts from what is so now.
            Err(why) if why.class == Class::Stale => (Lane::Interactive, "gap"),
            Err(_) => (Lane::Interactive, "refused"),
            Ok(mut opened) => {
                let reason = self.items(id, &mut opened, &credits, &over).await;
                (opened.decl.lane, reason)
            }
        };
        let mut streams = self.streams();
        if over.is_cancelled() {
            return;
        }
        streams.remove(&id);
        if reason == REVOKED {
            // Nothing read by a right goes out once the right has ended.
            self.out.drop_items(id);
        }
        self.out.say(lane, sync::end(id, reason));
    }

    /// Says each item of `opened` as it comes, against the credit its reader
    /// gave, and answers why there are no more. One of the first lane needs
    /// no credit.
    async fn items(
        &self,
        id: u64,
        opened: &mut Subscription,
        credits: &Credits,
        over: &Token,
    ) -> &'static str {
        let (lane, ends) = (opened.decl.lane, opened.ends.clone());
        let store = self.home.sanctum.store();
        let mut expired = pin!(reached(store, ends.at));
        loop {
            // Room first, and only then an item: none waits here unsaid.
            if lane != Lane::System {
                tokio::select! {
                    biased;
                    () = over.cancelled() => return REVOKED,
                    () = ends.revoked.cancelled() => return REVOKED,
                    () = &mut expired => return REVOKED,
                    () = credits.take() => {}
                }
            }
            let item = tokio::select! {
                biased;
                () = over.cancelled() => return REVOKED,
                () = ends.revoked.cancelled() => return REVOKED,
                () = &mut expired => return REVOKED,
                item = opened.items.next() => item,
            };
            let Some(Event { seq, data }) = item else {
                let expired = ends.at.is_some_and(|at| store.now() >= at);
                let ended = ends.revoked.is_cancelled() || expired;
                return if ended { REVOKED } else { "ended" };
            };
            // Held while it is said, so that it is not said of a stream its
            // reader has just let go.
            let streams = self.streams();
            if !over.is_cancelled() {
                self.out.item(lane, id, sync::ev(id, seq, &data));
            }
            drop(streams);
        }
    }
}

/// The right a stream was read by has ended, or its session has.
const REVOKED: &str = "revoked";

fn ended(why: Broken) -> Closing {
    match why {
        Broken::Cut => Closing::Done,
        Broken::Refused(why) => why,
    }
}
