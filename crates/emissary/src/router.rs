// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What an open tincture's frame asks, over the socket of the kernel that
//! shows it.
//!
//! The socket's session proves only that this kernel may carry the frames it
//! opened. Every message is judged by the frame's own row: a call is made as
//! that frame's, and the Gate lets it run a reagent its release names and do
//! nothing else. What its page keeps, and how its person likes a canvas, is
//! read and written as that person's, of what the row says the frame is of
//! and never of what the message does. What an app asks its person for is
//! raised as one card of Sanctum's, and the app hears what they decided and
//! never what was done. What a frame tells the others open beside it is
//! passed on and kept nowhere, and only so much of it so often. What a canvas
//! reads and does of the thread it draws is asked of the Gate as its person,
//! of the thread its row names, and what is its person's alone is read by no
//! page that others look at. Whoever has no session has opened no frame, and
//! carries none.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use arca::WallTime;
use compendium::ops::{FramePrefs, FramePrefsAnswer, FramePut, FramePutAnswer, FramePutArgs};
use compendium::{Ask, Binding, FRAME_STATE, FramePolicy, Kept};
use opus::ops::{RunStart, RunStartAnswer};
use opus::{RUN_ENDED, RUN_EVENTS, RunState};
use prima::confirm::Reference;
use prima::digest::Digest;
use prima::json::{self, Document, Members, Value, object};
use prima::op::{Lane, Projected, ScopeClass, StreamKind};
use prima::task::{Canceller, Token};
use prima::{
    Class, EntryRef, FrameId, GateRejection, OpName, Operation, PersonId, Reason, Refusal,
    Revision, RunId, Seq, SessionId, ShareId, StreamDecl, StreamName, ThreadRef,
};
use sanctum::{
    Caller, FRAMES, FrameBinding, FrameContext, RawCall, RawSubject, Requested, Session,
};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::value::RawValue;
use tokio::sync::{OwnedSemaphorePermit, Semaphore};

use crate::Home;
use crate::asking::Holder;
use crate::kernel::{BUSY, MAX_INVOKES, NOT_OFFERED, Socket};
use crate::serve::surface;
use crate::sync::{self, Framed, FromFrame, Invoke, Likes, Put, Reads, Request, Streamed, Tell};

pub(crate) const UNREADABLE: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("answer_unreadable"),
    "Something went wrong.",
);

const UNDECLARED: Refusal = surface(
    Class::Forbidden,
    "undeclared",
    "This tincture does not say that it reads this.",
);
const NOT_ITS_ACT: Refusal = surface(
    Class::Forbidden,
    "act_undeclared",
    "This canvas does not say that it does this with a card.",
);
const NO_STREAM: Refusal = surface(
    Class::NotFound,
    "stream_not_offered",
    "There is no such stream here.",
);
const NOT_SHOWN_HERE: Refusal = surface(
    Class::Forbidden,
    "personal_stream",
    "What is yours alone is read by a page of your own.",
);
const NO_THREAD: Refusal = surface(
    Class::Forbidden,
    "frame_without_thread",
    "This page draws no thread.",
);
const STREAM_ENDED: Refusal = surface(
    Class::Unavailable,
    "stream_ended",
    "This ended. Read it again.",
);
const NO_FRAME: Refusal = surface(
    Class::NotFound,
    "frame_not_found",
    "There is no such frame.",
);

/// The most frames an opening takes into account for what frames tell one
/// another. A frame past it hears nothing of the others.
const MAX_SHOWN: usize = 4_096;

/// The arguments of `run.start`, as its catalog entry spells them.
#[derive(Serialize)]
struct Start<'a> {
    entry: &'a str,
    function: &'a str,
    input: &'a RawValue,
}

/// One message of a frame's. One that is none was dropped by the kernel, and
/// is dropped here.
pub(crate) fn heard(socket: &Arc<Socket>, caller: &Caller, framed: &Framed) {
    let (frame, tasks) = (framed.frame_id, &socket.home.tasks);
    let Some(msg) = FromFrame::read(&framed.msg) else {
        return;
    };
    let (Some(session), Some(person)) = (caller.session().cloned(), caller.person()) else {
        if let Some(id) = msg.id() {
            says(socket, frame, id, &Err(NO_FRAME.into()));
        }
        return;
    };
    let caller = caller.clone();
    // A frame outlasts the socket it was opened over: from here on it is of
    // the one it speaks over.
    let is_its = socket.home.shown().get(&frame) == Some(&session.id());
    if is_its && !matches!(msg, FromFrame::Close) {
        socket.carried.insert(frame);
    }
    let held = socket.clone();
    let asked = msg.id();
    let work: prima::task::BoxFuture<'static, ()> = match msg {
        FromFrame::Leaves(left) => return socket.reading.ends(frame, left.id),
        FromFrame::Reads(asked) => {
            // One that is open waits for nothing: it takes no place of what
            // its frame asks.
            let Some(over) = socket.reading.begins(frame, asked.id) else {
                return says(socket, frame, asked.id, &Err(BUSY.into()));
            };
            let work = async move {
                let id = asked.id;
                let whose = (&caller, &session);
                let ended = match asked.stream.as_str() {
                    STATE => reads(&held, &session, (frame, asked), &over).await,
                    _ => projected(&held, whose, (frame, asked), &over).await,
                };
                if let Some(why) = ended {
                    held.reading.ends(frame, id);
                    says(&held, frame, id, &Err(why.into()));
                }
            };
            return tasks.effect("sync.frame", Box::pin(work));
        }
        FromFrame::Put(asked) => Box::pin(async move {
            let came = put(&held, (&caller, &session), frame, &asked).await;
            says(&held, frame, asked.id, &came);
        }),
        FromFrame::Likes(asked) => Box::pin(async move {
            let came = likes(&held, (&caller, &session), frame, &asked).await;
            says(&held, frame, asked.id, &came);
        }),
        FromFrame::Cards(asked) => Box::pin(async move {
            let came = cards(&held, (&caller, &session), frame, &asked).await;
            says(&held, frame, asked.id, &came);
        }),
        FromFrame::OpensLink(asked) => Box::pin(async move {
            let came = opens_link(&held, (&caller, &session), frame, &asked).await;
            says(&held, frame, asked.id, &came);
        }),
        FromFrame::Close => Box::pin(async move { close(&held, &session, frame).await }),
        FromFrame::Invoke(asked) => Box::pin(async move {
            if let Some(came) = invoke(&held, &session, frame, &asked).await {
                says(&held, frame, asked.id, &came);
            }
        }),
        FromFrame::Request(asked) => Box::pin(async move {
            if let Some(decided) = request(&held, &session, frame, asked).await {
                held.out.say(Lane::Interactive, decided);
            }
        }),
        FromFrame::Tell(told) => {
            // What is too much, too often or one too many at once is told
            // to nobody: a tell waits for no answer, and is promised none.
            let now = socket.home.sanctum.store().now().0;
            let Some(one) = socket.telling.takes(frame, &told, now) else {
                return;
            };
            let work = async move {
                tell(&held, (person, &session), frame, &told).await;
                drop(one);
            };
            return tasks.effect("sync.frame", Box::pin(work));
        }
    };
    // Closing a frame is never kept waiting behind what frames ask.
    let Some(id) = asked else {
        return tasks.effect("sync.frame", work);
    };
    let Some(one) = socket.places.takes(frame) else {
        return says(socket, frame, id, &Err(BUSY.into()));
    };
    let work = async move {
        work.await;
        drop(one);
    };
    tasks.effect("sync.frame", Box::pin(work));
}

fn says(socket: &Socket, frame: FrameId, id: u64, came: &Result<Value, GateRejection>) {
    let said = sync::frame_result(frame, id, came);
    socket.out.say(Lane::Interactive, said);
}

/// The most one frame waits for at once, of all its socket's frames do
/// (`MAX_INVOKES`): what a frame asked its person for waits for as long as
/// they take, and keeps no other frame from what it invokes.
pub(crate) const MAX_ASKED_A_FRAME: usize = 8;

/// The places of what the frames of one socket wait for.
pub(crate) struct Places {
    all: Arc<Semaphore>,
    /// How many each frame has.
    each: Arc<Mutex<BTreeMap<FrameId, usize>>>,
}

impl Default for Places {
    fn default() -> Self {
        Self {
            all: Arc::new(Semaphore::new(MAX_INVOKES)),
            each: Arc::default(),
        }
    }
}

/// One place, a frame's until this is dropped.
struct Place {
    frame: FrameId,
    each: Arc<Mutex<BTreeMap<FrameId, usize>>>,
    _one: OwnedSemaphorePermit,
}

impl Places {
    /// A place for one more thing `frame` waits for, or none where it has
    /// its share, or its socket all there are.
    fn takes(&self, frame: FrameId) -> Option<Place> {
        let mut each = self.each.lock().unwrap_or_else(PoisonError::into_inner);
        let has = each.get(&frame).copied().unwrap_or(0);
        if has >= MAX_ASKED_A_FRAME {
            return None;
        }
        let one = self.all.clone().try_acquire_owned().ok()?;
        each.insert(frame, has + 1);
        Some(Place {
            frame,
            each: self.each.clone(),
            _one: one,
        })
    }
}

impl Drop for Place {
    fn drop(&mut self) {
        let mut each = self.each.lock().unwrap_or_else(PoisonError::into_inner);
        match each.get_mut(&self.frame) {
            Some(has) if *has > 1 => *has -= 1,
            _ => drop(each.remove(&self.frame)),
        }
    }
}

/// The most a frame tells at once, in bytes as it is written.
pub(crate) const MAX_TELL_BYTES: usize = 3_072;
/// How often a frame tells in one second of the home's clock.
pub(crate) const MAX_TELLS_A_SECOND: u32 = 20;
/// The most tells of one socket that are passed on at once.
const MAX_TELLS_AT_ONCE: usize = 4;
/// The most frames of one socket that tell in one second.
const MAX_TELLING: usize = 64;

/// How much the frames of one socket tell: each only so much at once and so
/// often, and all of them so many at a time, so that what one frame says to
/// the ones beside it keeps nobody else waiting.
pub(crate) struct Telling {
    at_once: Arc<Semaphore>,
    /// The second that is counted, and how often each frame told in it.
    told: Mutex<(u64, BTreeMap<FrameId, u32>)>,
}

impl Default for Telling {
    fn default() -> Self {
        Self {
            at_once: Arc::new(Semaphore::new(MAX_TELLS_AT_ONCE)),
            told: Mutex::default(),
        }
    }
}

impl Telling {
    /// A place for `told` of `frame` at `now`, which is kept until it was
    /// passed on, or none for one that is not.
    fn takes(&self, frame: FrameId, told: &Tell, now: u64) -> Option<OwnedSemaphorePermit> {
        if told.value.get().len() > MAX_TELL_BYTES {
            return None;
        }
        let second = now / 1_000;
        let mut held = self.told.lock().unwrap_or_else(PoisonError::into_inner);
        if held.0 != second {
            *held = (second, BTreeMap::new());
        }
        let frames = held.1.len();
        let made = match held.1.get_mut(&frame) {
            Some(made) => made,
            None if frames < MAX_TELLING => held.1.entry(frame).or_default(),
            None => return None,
        };
        if *made >= MAX_TELLS_A_SECOND {
            return None;
        }
        *made += 1;
        self.at_once.clone().try_acquire_owned().ok()
    }
}

/// Asks the person of a frame to have one operation done as them, and
/// answers what the frame is told once they have decided: that it was
/// approved and done, that it was not approved, or why it was refused. None
/// once the socket is gone.
async fn request(
    socket: &Socket,
    session: &Session,
    frame: FrameId,
    asked: Request,
) -> Option<String> {
    let refused = |why: Refusal| sync::frame_result(frame, asked.id, &Err(why.into()));
    let Some(name) = OpName::parse(&asked.operation) else {
        return Some(refused(NOT_OFFERED));
    };
    let frames = socket.home.sanctum.frames();
    let raised = frames.request(session, frame, name, asked.args.into());
    let card = match raised.await {
        Ok(card) => card,
        Err(why) => return Some(refused(why)),
    };
    shown(&socket.home, frame, session.id());
    let request = Reference::of(&card.to_string());
    let said = sync::frame_requested(frame, asked.id, request);
    socket.out.say(Lane::Interactive, said);
    let outcome = tokio::select! {
        () = socket.gone.cancelled() => return None,
        outcome = frames.outcome(session, frame, card) => outcome,
    };
    Some(match outcome {
        Ok(Requested::Approved) => sync::frame_decided(frame, asked.id, true),
        Ok(Requested::Cancelled) => sync::frame_decided(frame, asked.id, false),
        Ok(Requested::Refused(why)) | Err(why) => refused(why),
    })
}

/// The most streams one frame reads at once, and all of one socket's do.
const MAX_READ_A_FRAME: usize = 8;
const MAX_READ: usize = 64;

/// The streams the frames of one socket read, each by its frame's number.
#[derive(Default)]
pub(crate) struct Reading(Mutex<BTreeMap<(FrameId, u64), Canceller>>);

impl Reading {
    fn held(&self) -> MutexGuard<'_, BTreeMap<(FrameId, u64), Canceller>> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// What is cancelled once `frame` reads no more under `id`, or none for
    /// a number it reads under already and where it reads as many as it may.
    fn begins(&self, frame: FrameId, id: u64) -> Option<Token> {
        let mut held = self.held();
        let of_frame = held.range((frame, 0)..=(frame, u64::MAX)).count();
        let has_room = held.len() < MAX_READ && of_frame < MAX_READ_A_FRAME;
        if !has_room || held.contains_key(&(frame, id)) {
            return None;
        }
        let (over, ended) = Token::new();
        held.insert((frame, id), over);
        Some(ended)
    }

    fn ends(&self, frame: FrameId, id: u64) {
        if let Some(over) = self.held().remove(&(frame, id)) {
            over.cancel();
        }
    }

    /// Whatever `frame` reads is over.
    fn ends_all(&self, frame: FrameId) {
        self.held().retain(|(of, _), over| {
            if *of == frame {
                over.cancel();
            }
            *of != frame
        });
    }
}

/// The one stream every frame has: what its binding keeps.
const STATE: &str = "frame.state";

/// What a frame's own row says of it, as far as what it reads and does of a
/// thread is concerned.
struct Stands {
    policy: FramePolicy,
    binding: FrameBinding,
    /// Whether its person visits by what somebody shares with them.
    visits: bool,
}

/// The frame `frame` of `session` as it stands now, if it goes on.
async fn stands(socket: &Socket, session: &Session, frame: FrameId) -> Result<Stands, Refusal> {
    let (home, session) = (socket.home.clone(), session.clone());
    let read = socket.home.sanctum.store().read(move |tx| {
        let (open, _) = home.sanctum.frames().keeps(tx, &session, frame)?;
        let policy = home.compendium.frames().policy(tx, frame);
        Ok::<_, Refusal>(Stands {
            policy: policy.map_err(|why| match why.class {
                Class::NotFound => NO_FRAME,
                _ => why,
            })?,
            binding: open.binding(),
            visits: open.share().is_some(),
        })
    });
    read.await
}

impl Stands {
    /// The thread its person draws, which no message of the frame names.
    fn thread(&self) -> Result<ThreadRef, Refusal> {
        match self.binding {
            FrameBinding::Thread(thread) if !self.visits => Ok(ThreadRef::Own(thread)),
            FrameBinding::Shared(thread) if !self.visits => Ok(ThreadRef::Shared(thread)),
            _ => Err(NO_THREAD),
        }
    }

    /// What the frame reads `stream` of, if it may read it at all: what is of
    /// a thread it reads of the one it draws, and what is its person's own
    /// only where nobody else looks at the page.
    fn reads(&self, stream: &'static StreamDecl) -> Result<RawSubject, Refusal> {
        if !self.policy.allows(&Ask::Stream(stream.name.as_str())) {
            return Err(UNDECLARED);
        }
        if stream.kind != StreamKind::Projection {
            return Err(NO_STREAM);
        }
        let subject = match stream.scope {
            ScopeClass::Thread => object([("thread", self.thread()?.to_string().as_str().into())]),
            ScopeClass::Athanor => {
                let is_shared = matches!(self.binding, FrameBinding::Shared(_));
                if is_shared || self.visits {
                    return Err(NOT_SHOWN_HERE);
                }
                object([])
            }
            _ => return Err(NO_STREAM),
        };
        let subject = RawValue::from_string(json::write(&subject)).map_err(|_| UNREADABLE)?;
        Ok(RawSubject(subject.into()))
    }
}

/// Tells a frame what a projection shows, from its beginning and until it
/// wants no more of it, for as long as the frame may read it. It answers why
/// there is no more, where its frame is to be told.
async fn projected(
    socket: &Socket,
    (caller, session): (&Caller, &Session),
    (frame, asked): (FrameId, Reads),
    over: &Token,
) -> Option<Refusal> {
    let gate = socket.home.sanctum.gate();
    let mut closed = socket.home.sanctum.store().signal(FRAMES);
    // What happens from here on is heard below.
    closed.borrow_and_update();
    let mut open = match stands(socket, session, frame).await {
        Ok(open) => open,
        Err(why) => return Some(why),
    };
    // What its release does not name is refused as that, whether or not there
    // is such a stream.
    if !open.policy.allows(&Ask::Stream(&asked.stream)) {
        return Some(UNDECLARED);
    }
    let name = StreamName::parse(&asked.stream);
    let named = name.as_ref().and_then(|name| gate.catalog().stream(name));
    let Some(decl) = named.filter(|_| asked.subject.is_none()) else {
        return Some(NO_STREAM);
    };
    let subject = match open.reads(decl) {
        Ok(subject) => subject,
        Err(why) => return Some(why),
    };
    let mut items = match gate
        .subscribe(caller, decl.name.clone(), subject, None)
        .await
    {
        Ok(subscription) => subscription.items,
        Err(why) => return Some(why),
    };
    let says = |streamed: Streamed<'_>| {
        let said = sync::frame_streamed(frame, asked.id, streamed);
        socket.out.say(Lane::Interactive, said);
    };
    says(Streamed::Subscribed);
    loop {
        let item = tokio::select! {
            () = over.cancelled() => return None,
            () = socket.gone.cancelled() => return None,
            _ = closed.changed() => {
                closed.borrow_and_update();
                open = match stands(socket, session, frame).await {
                    Ok(open) => open,
                    Err(why) => return Some(why),
                };
                if let Err(why) = open.reads(decl) {
                    return Some(why);
                }
                continue;
            }
            item = items.next() => item,
        };
        let Some(item) = item else {
            // What ended it may be what the frame itself stood on.
            let open = stands(socket, session, frame).await;
            let over = open.and_then(|open| open.reads(decl)).err();
            return Some(over.unwrap_or(STREAM_ENDED));
        };
        let Ok(told) = serde_json::from_str::<Projected<Document>>(item.data.get()) else {
            return Some(UNREADABLE);
        };
        tokio::select! {
            () = over.cancelled() => return None,
            () = socket.out.room(Lane::Interactive) => {}
        }
        match told {
            Projected::Resync {} => says(Streamed::Resync),
            Projected::Snapshot { at, revision } => says(Streamed::Snapshot {
                at: &opus::utc(at),
                revision,
            }),
            Projected::Item { refresh, data } => {
                let mut data = data.value().as_object().cloned().unwrap_or_default();
                if refresh {
                    data.insert("refresh".to_owned(), Value::Bool(true));
                }
                says(Streamed::Item {
                    stream: &asked.stream,
                    data: Value::Object(data),
                });
            }
        }
    }
}

/// Makes the call `name` as the person whose kernel carries the frame, and
/// answers what it was answered.
async fn called(
    socket: &Socket,
    caller: &Caller,
    name: OpName,
    call: &impl Serialize,
) -> Result<Value, GateRejection> {
    let gate = socket.home.sanctum.gate();
    let answer = gate.dispatch(caller, name, RawCall::of(call)?).await?;
    Ok(json::read(answer.get().as_bytes()).map_err(|_| UNREADABLE)?)
}

/// Does what a canvas asks with cards of the thread it draws, as its person:
/// all of it, if its release may do each part.
async fn cards(
    socket: &Socket,
    (caller, session): (&Caller, &Session),
    frame: FrameId,
    asked: &sync::Cards,
) -> Result<Value, GateRejection> {
    #[derive(Serialize)]
    struct Args<'a> {
        thread: ThreadRef,
        frame: FrameId,
        acts: &'a [sync::Act],
    }
    let open = stands(socket, session, frame).await?;
    let acts = asked.acts.iter().flat_map(needs);
    if !acts
        .into_iter()
        .all(|act| open.policy.allows(&Ask::Card(act)))
    {
        return Err(NOT_ITS_ACT.into());
    }
    let call = Args {
        thread: open.thread()?,
        // It may be over by the time they are done, and then they are not.
        frame,
        acts: &asked.acts,
    };
    let came = called(socket, caller, OpName::declared("card.act"), &call).await?;
    // A page hears of its cards by the stream it reads them by.
    Ok(match came.get("acted") {
        Some(_) => outcome("accepted", []),
        None => came,
    })
}

/// What a release has to declare for `act`. One that sets words and what the
/// page keeps needs both.
fn needs(act: &sync::Act) -> impl Iterator<Item = &'static str> {
    let of = match act {
        sync::Act::Answer(_) => [Some("answer.words"), None],
        sync::Act::Dismiss(_) => [Some("dismiss"), None],
        sync::Act::Change(change) => {
            let set = &change.set;
            let says = set.title.is_some() || set.text.is_some() || set.params.is_none();
            [
                says.then_some("change.words"),
                set.params.is_some().then_some("change.params"),
            ]
        }
    };
    of.into_iter().flatten()
}

/// Whether a card of the thread a page draws holds the link it would send
/// its person to.
async fn opens_link(
    socket: &Socket,
    (caller, session): (&Caller, &Session),
    frame: FrameId,
    asked: &sync::OpensLink,
) -> Result<Value, GateRejection> {
    #[derive(Serialize)]
    struct Args<'a> {
        thread: ThreadRef,
        card: &'a str,
        revision: u64,
        url: &'a str,
    }
    let open = stands(socket, session, frame).await?;
    if !open.policy.allows(&Ask::OpenLink) {
        return Err(UNDECLARED.into());
    }
    let call = Args {
        thread: open.thread()?,
        card: &asked.card,
        revision: asked.revision,
        url: &asked.url,
    };
    called(socket, caller, OpName::declared("card.open_link"), &call).await
}

/// What one look at what a frame's binding keeps found.
struct Look {
    kept: Vec<Kept>,
    upto: Revision,
    at: WallTime,
}

/// Tells a frame what its binding keeps, first all of it and then each
/// change, until it wants no more of it. Each look is one of the frame's
/// own: its session, its person's seat or the share it visits by, and the
/// tincture itself are all still there, or it is over. It answers why there
/// is no more, where its frame is to be told.
async fn reads(
    socket: &Socket,
    session: &Session,
    (frame, asked): (FrameId, Reads),
    over: &Token,
) -> Option<Refusal> {
    let store = socket.home.sanctum.store();
    let mut changed = store.signal(FRAME_STATE);
    let mut closed = store.signal(FRAMES);
    let says = |streamed: Streamed<'_>| {
        let said = sync::frame_streamed(frame, asked.id, streamed);
        socket.out.say(Lane::Interactive, said);
    };
    let (mut after, mut began) = (None, false);
    loop {
        // What happens from here on is heard below.
        changed.borrow_and_update();
        closed.borrow_and_update();
        let (home, session, name) = (socket.home.clone(), session.clone(), asked.stream.clone());
        let is_whole = after.is_none();
        let of_nothing = asked.subject.is_none();
        let looked = store.read(move |tx| {
            let (open, rows) = home.sanctum.frames().keeps(tx, &session, frame)?;
            let frames = home.compendium.frames();
            let policy = frames.policy(tx, frame).map_err(|why| match why.class {
                Class::NotFound => NO_FRAME,
                _ => why,
            })?;
            if !policy.allows(&Ask::Stream(&name)) {
                return Err(UNDECLARED);
            }
            if name != STATE || !of_nothing {
                return Err(NO_STREAM);
            }
            let binding = Binding::of(&open);
            Ok(Look {
                kept: frames.state(&rows, &binding, after.unwrap_or_default())?,
                upto: frames.revision(&rows, &binding)?,
                at: tx.now(),
            })
        });
        let look = match looked.await {
            // What went meanwhile is not known any more: it is read anew.
            Err(why) if why.class == Class::Stale && !is_whole => {
                after = None;
                says(Streamed::Resync);
                continue;
            }
            Err(why) => return Some(why),
            Ok(look) => look,
        };
        if over.is_cancelled() {
            return None;
        }
        if is_whole && !std::mem::replace(&mut began, true) {
            says(Streamed::Subscribed);
        }
        for kept in look.kept {
            tokio::select! {
                () = over.cancelled() => return None,
                () = socket.out.room(Lane::Interactive) => {}
            }
            says(Streamed::Item {
                stream: STATE,
                data: item(&kept, is_whole),
            });
        }
        if is_whole {
            let at = opus::utc(look.at.0);
            says(Streamed::Snapshot {
                at: &at,
                revision: look.upto.0,
            });
        }
        after = Some(look.upto);
        tokio::select! {
            () = over.cancelled() => return None,
            () = socket.gone.cancelled() => return None,
            _ = changed.changed() => {}
            _ = closed.changed() => {}
        }
    }
}

/// One key as a page hears of it. `refresh` is of one that was there when
/// the page began to read.
fn item(kept: &Kept, refresh: bool) -> Value {
    let kind = if kept.value.is_some() {
        "set"
    } else {
        "removed"
    };
    let mut item = Members::from([
        ("kind".to_owned(), kind.into()),
        ("key".to_owned(), kept.key.as_str().into()),
        (
            "value".to_owned(),
            kept.value.clone().unwrap_or(Value::Null),
        ),
        ("revision".to_owned(), kept.revision.0.into()),
        ("at".to_owned(), (*opus::utc(kept.at.0)).into()),
    ]);
    if refresh {
        item.insert("refresh".to_owned(), Value::Bool(true));
    }
    Value::Object(item)
}

/// The thread a frame of `session` draws, if it draws one, as a call on it
/// names it.
async fn draws(
    socket: &Socket,
    session: &Session,
    frame: FrameId,
) -> Result<Option<ThreadRef>, Refusal> {
    let (home, session) = (socket.home.clone(), session.clone());
    let read = socket.home.sanctum.store().read(move |tx| {
        let (open, _) = home.sanctum.frames().keeps(tx, &session, frame)?;
        Ok::<_, Refusal>(match open.binding() {
            FrameBinding::Tincture => None,
            FrameBinding::Thread(thread) => Some(ThreadRef::Own(thread)),
            FrameBinding::Shared(thread) => Some(ThreadRef::Shared(thread)),
        })
    });
    read.await
}

/// Makes `call` as the person whose kernel carries the frame.
/// What it reaches was written by whoever serves the frame, and nothing of
/// it by the page but what it keeps.
async fn done<O: Operation>(
    socket: &Socket,
    caller: &Caller,
    call: &impl Serialize,
) -> Result<O::Answer, GateRejection>
where
    O::Answer: DeserializeOwned,
{
    let gate = socket.home.sanctum.gate();
    let answer = gate.dispatch(caller, O::NAME, RawCall::of(call)?).await?;
    Ok(serde_json::from_str(answer.get()).map_err(|_| UNREADABLE)?)
}

/// One outcome, which is all its page is told.
fn outcome<const N: usize>(name: &str, of: [(&str, Option<Value>); N]) -> Value {
    let said = of
        .into_iter()
        .filter_map(|(name, value)| Some((name.to_owned(), value?)));
    object([(name, Value::Object(said.collect()))])
}

/// Keeps one key of what the frame's binding keeps, as its person.
async fn put(
    socket: &Socket,
    (caller, session): (&Caller, &Session),
    frame: FrameId,
    asked: &Put,
) -> Result<Value, GateRejection> {
    let call = FramePutArgs {
        at: asked.base,
        frame,
        key: asked.key.clone(),
        send: asked.send.then_some(true),
        thread: draws(socket, session, frame).await?,
        value: Some(asked.value.get().to_owned()).filter(|value| value != "null"),
    };
    Ok(match done::<FramePut>(socket, caller, &call).await? {
        FramePutAnswer::Written { revision } => {
            outcome("saved", [("revision", Some(revision.into()))])
        }
        FramePutAnswer::Changed { revision, value } => {
            let there = value.map(|text| json::read(text.as_bytes()).map_err(|_| UNREADABLE));
            outcome(
                "refused",
                [
                    ("reason", Some("stale".into())),
                    ("revision", Some(revision.into())),
                    ("value", there.transpose()?),
                ],
            )
        }
    })
}

/// Keeps how the frame's person likes the canvas it shows.
async fn likes(
    socket: &Socket,
    (caller, session): (&Caller, &Session),
    frame: FrameId,
    asked: &Likes,
) -> Result<Value, GateRejection> {
    #[derive(Serialize)]
    struct Args<'a> {
        at: u64,
        document: &'a RawValue,
        frame: FrameId,
    }
    // The frame is this session's own, whatever the message names.
    draws(socket, session, frame).await?;
    let call = Args {
        at: asked.base,
        document: &asked.document,
        frame,
    };
    let (name, now) = match done::<FramePrefs>(socket, caller, &call).await? {
        FramePrefsAnswer::Written(now) => ("saved", now),
        FramePrefsAnswer::Changed(now) => ("stale", now),
    };
    let document = Some(now.document.value().clone());
    let revision = Some(now.revision.into());
    Ok(outcome(
        name,
        [("document", document), ("revision", revision)],
    ))
}

/// The frames whose kernel is at the other end of one socket: those opened
/// over it, and those that speak over it.
#[derive(Default)]
pub(crate) struct Carried(Mutex<BTreeSet<FrameId>>);

impl Carried {
    fn held(&self) -> MutexGuard<'_, BTreeSet<FrameId>> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn insert(&self, frame: FrameId) {
        let mut held = self.held();
        if held.len() < MAX_SHOWN {
            held.insert(frame);
        }
    }
}

/// Tells a kernel of each of its frames that ends by itself: its seat was
/// taken away, its share ended, or what it shows was replaced or removed.
/// One its kernel closed is known there, and so is a session that ended.
pub(crate) async fn watches(socket: Arc<Socket>, session: Session) {
    let store = socket.home.sanctum.store();
    let mut closed = store.signal(FRAMES);
    loop {
        // What happens from here on is heard below.
        closed.borrow_and_update();
        let mine: Vec<FrameId> = socket.carried.held().iter().copied().collect();
        if !mine.is_empty() {
            let (home, session) = (socket.home.clone(), session.clone());
            let gone = store.read(move |tx| home.sanctum.frames().over(tx, &session, &mine));
            for frame in gone.await.unwrap_or_default() {
                // Whoever closed it meanwhile was told by nobody but itself.
                // What it still reads or waits for ends by itself, and says
                // so.
                if socket.carried.held().remove(&frame) {
                    socket.home.shown().remove(&frame);
                    socket.out.say(Lane::Interactive, sync::frame_closed(frame));
                }
            }
        }
        tokio::select! {
            () = socket.gone.cancelled() => return,
            _ = closed.changed() => {}
        }
    }
}

/// Takes into account that the frame `frame` is shown in `session`.
pub(crate) fn shown(home: &Home, frame: FrameId, session: SessionId) {
    let mut shown = home.shown();
    if shown.len() < MAX_SHOWN || shown.contains_key(&frame) {
        shown.insert(frame, session);
    }
}

/// Whose data a tincture's own is.
#[derive(PartialEq, Eq)]
enum Owner {
    /// The owner of the share every visit by it is of.
    Share(ShareId),
    Person(PersonId),
}

/// What two frames are open on, for one to hear what the other tells: the
/// same version of the same tincture, on the same data.
#[derive(PartialEq, Eq)]
struct Beside {
    entry: EntryRef,
    /// The release it was opened on: a page that was replaced is another.
    manifest: Digest,
    binding: FrameBinding,
    /// None for a thread, which is one person's, and for a shared thread,
    /// which is whose sits in it.
    of: Option<Owner>,
}

impl Beside {
    fn of(frame: &FrameContext<'_>) -> Self {
        let own = || {
            frame
                .share()
                .map_or(Owner::Person(frame.person()), Owner::Share)
        };
        let of = match frame.binding() {
            FrameBinding::Tincture => Some(own()),
            FrameBinding::Thread(_) | FrameBinding::Shared(_) => None,
        };
        Self {
            entry: frame.entry().clone(),
            manifest: frame.manifest(),
            binding: frame.binding(),
            of,
        }
    }
}

/// Passes on what a frame tells to every other frame this opening knows to
/// be shown that is open on the same thing, wherever its kernel is. Each is
/// read from its own row first: one that has ended, or whose person sits
/// there no more, hears nothing. Nothing of it is kept, and a kernel that
/// has fallen behind is not told.
async fn tell(
    socket: &Socket,
    (person, session): (PersonId, &Session),
    frame: FrameId,
    told: &Tell,
) {
    let home = &socket.home;
    let others: Vec<FrameId> = home.shown().keys().copied().collect();
    let (held, of) = (home.clone(), session.clone());
    let read = home.sanctum.store().read(move |tx| {
        let frames = held.sanctum.frames();
        // The frame that tells is this session's own, and open.
        frames.read(tx, &of, frame)?;
        let own = Beside::of(&frames.enter(tx, frame)?);
        let mut hear = Vec::new();
        let mut gone = Vec::new();
        for other in others.into_iter().filter(|other| *other != frame) {
            match frames.enter(tx, other) {
                Ok(open) if Beside::of(&open) == own => hear.push((other, open.session())),
                Ok(_) => {}
                Err(why) if why.class == Class::NotFound => gone.push(other),
                Err(why) => return Err(why),
            }
        }
        Ok::<_, Refusal>((hear, gone))
    });
    let Ok((hear, gone)) = read.await else {
        return;
    };
    let now = home.sanctum.store().now();
    let (at, revision) = (opus::utc(now.0), home.tells(now));
    shown(home, frame, session.id());
    home.shown().retain(|frame, _| !gone.contains(frame));
    for (other, of) in hear {
        let said = sync::frame_told(other, &told.value, person, &at, revision);
        let kernels = home.sockets().get(&Holder::Session(of)).cloned();
        for kernel in kernels.into_iter().flatten().filter_map(|it| it.upgrade()) {
            kernel.out.say_if_room(Lane::Interactive, said.clone());
        }
    }
}

/// Ends a frame its kernel closed. One that is no more, or was opened in
/// another session, is left as it is. Whoever still waits for something it
/// asked, over whichever socket, finds it closed (`FRAMES`).
async fn close(socket: &Socket, session: &Session, frame: FrameId) {
    let (sanctum, session) = (socket.home.sanctum.clone(), session.clone());
    // Its kernel let it go: it is told nothing more of it.
    socket.carried.held().remove(&frame);
    socket.reading.ends_all(frame);
    let store = socket.home.sanctum.store();
    let ended = store.write(arca::Lane::Normal, move |tx| {
        sanctum.frames().revoke(tx, &session, frame)
    });
    if ended.await.is_ok() {
        socket.home.shown().remove(&frame);
    }
}

/// Runs what a frame asks for, and answers what it came to. None once the
/// socket is gone: the kernel said so of every call of its frames.
async fn invoke(
    socket: &Socket,
    session: &Session,
    frame: FrameId,
    asked: &Invoke,
) -> Option<Result<Value, GateRejection>> {
    match start(socket, session, frame, asked).await {
        Ok(run) => follow(socket, session, (frame, asked.id), run)
            .await
            .map_err(GateRejection::from)
            .transpose(),
        Err(why) => Some(Err(why)),
    }
}

/// Starts the run, as the frame.
async fn start(
    socket: &Socket,
    session: &Session,
    frame: FrameId,
    asked: &Invoke,
) -> Result<RunId, GateRejection> {
    let sanctum = &socket.home.sanctum;
    let caller = sanctum.frames().caller(session, frame).await?;
    let start = Start {
        entry: &asked.reagent,
        function: &asked.function,
        input: &asked.args,
    };
    let call = RawCall {
        frame: Some(frame),
        ..RawCall::of(&start)?
    };
    let answer = sanctum
        .gate()
        .dispatch(&caller, RunStart::NAME, call)
        .await?;
    let started = serde_json::from_str(answer.get());
    let RunStartAnswer::Started { run } = started.map_err(|_| UNREADABLE)?;
    Ok(run)
}

/// Passes on what `run` says until it ends, however long it waits at a card.
/// Each look is one of the frame's own: once the frame has ended there is
/// nothing more to see. None once the socket is gone.
async fn follow(
    socket: &Socket,
    session: &Session,
    (frame, id): (FrameId, u64),
    run: RunId,
) -> Result<Option<Value>, Refusal> {
    let store = socket.home.sanctum.store();
    let heads = [RUN_EVENTS, RUN_ENDED, FRAMES];
    let [mut said, mut ended, mut closed] = heads.map(|head| store.signal(head));
    let mut after = Seq::default();
    loop {
        // What happens from here on is heard below.
        said.borrow_and_update();
        ended.borrow_and_update();
        closed.borrow_and_update();
        let (home, session) = (socket.home.clone(), session.clone());
        let (events, view) = store
            .read(move |tx| {
                let rows = home.sanctum.frames().read(tx, &session, frame)?;
                let runs = home.opus.runs();
                Ok::<_, Refusal>((runs.events(&rows, run, after)?, runs.get(&rows, run)?))
            })
            .await?;
        for event in events {
            after = event.seq;
            // A page hears of its run in objects, and of nothing else.
            if event.event.as_object().is_some() {
                socket.out.room(Lane::Interactive).await;
                let event = sync::frame_event(frame, id, &event.event);
                socket.out.say(Lane::Interactive, event);
            }
        }
        if let RunState::Ended(end) = view.ok_or(UNREADABLE)?.state {
            return end.returned().map(Some);
        }
        tokio::select! {
            () = socket.gone.cancelled() => return Ok(None),
            _ = said.changed() => {}
            _ = ended.changed() => {}
            _ = closed.changed() => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use compendium::testkit::policy;
    use opus::ops::{RunsChanges, ScheduleRunsChanges, SchedulesChanges};
    use prima::{SharedThreadId, Stream as _, ThreadId};

    use super::*;

    /// A canvas whose release says that it reads and does all of this.
    fn canvas(data: &str, acts: &str) -> FramePolicy {
        let manifest = format!(
            r#"{{"name":"a","publisher":"local","version":"1.0.0","tincture":{{
                "entry":"index.html","canvas":{{"data":{data},"acts":{acts}}}}}}}"#
        );
        policy("t:local.a:1.0.0", &manifest)
    }

    /// A stream of a thread's, as `cards.changes` is declared.
    const CARDS: &StreamDecl = &StreamDecl {
        name: StreamName::declared("cards.changes"),
        scope: ScopeClass::Thread,
        ..*RunsChanges::DECL
    };

    /// What is a person's alone is read by their own page and by no other,
    /// and what is a thread's by a page that draws it, whatever a release
    /// declares: nobody else looks on, and nobody's guest is shown it.
    #[test]
    fn what_a_page_reads_is_held_to_who_looks_at_it() {
        const ALL: &str =
            r#"["runs.changes","schedules.changes","schedule_runs.changes","cards.changes"]"#;
        let own = ThreadId::mint(1, [1; 10]);
        let shared = SharedThreadId::mint(1, [2; 10]);
        let bindings = [
            (FrameBinding::Tincture, None),
            (FrameBinding::Thread(own), Some(own.to_string())),
            (FrameBinding::Shared(shared), Some(shared.to_string())),
        ];
        for (binding, thread) in bindings {
            for visits in [false, true] {
                let page = Stands {
                    policy: canvas(ALL, "[]"),
                    binding,
                    visits,
                };
                let is_own = !visits && !matches!(binding, FrameBinding::Shared(_));
                for stream in [
                    RunsChanges::DECL,
                    SchedulesChanges::DECL,
                    ScheduleRunsChanges::DECL,
                ] {
                    let read = page.reads(stream).map(|subject| subject.0.get().to_owned());
                    let expected = is_own.then(|| "{}".to_owned()).ok_or(NOT_SHOWN_HERE);
                    assert_eq!(read, expected, "{} of {binding:?}, {visits}", stream.name);
                }
                let read = page.reads(CARDS).map(|subject| subject.0.get().to_owned());
                let named = thread.as_ref().filter(|_| !visits);
                let expected = named.map(|thread| format!(r#"{{"thread":"{thread}"}}"#));
                assert_eq!(read, expected.ok_or(NO_THREAD), "{binding:?}, {visits}");
            }
        }
        // What its release does not say it reads it does not read either.
        let page = Stands {
            policy: canvas(r#"["runs.changes"]"#, "[]"),
            binding: FrameBinding::Thread(own),
            visits: false,
        };
        assert!(page.reads(RunsChanges::DECL).is_ok());
        assert_eq!(page.reads(CARDS).map(drop), Err(UNDECLARED));
    }

    /// Each part of an act is one a release declares, and a change of both
    /// kinds is of both.
    #[test]
    fn an_act_needs_all_that_it_does_declared() {
        let act = |text: &str| serde_json::from_str::<sync::Act>(text).unwrap();
        for (text, needed) in [
            (
                r#"{"card":"c","act":"answer","question":"q","picked":[0]}"#,
                &["answer.words"][..],
            ),
            (r#"{"card":"c","act":"dismiss"}"#, &["dismiss"]),
            (
                r#"{"card":"c","act":"change","set":{"title":"A"},"base":1}"#,
                &["change.words"],
            ),
            (
                r#"{"card":"c","act":"change","set":{"params":null},"base":1}"#,
                &["change.params"],
            ),
            (
                r#"{"card":"c","act":"change","set":{"text":"A","params":{}},"base":1}"#,
                &["change.words", "change.params"],
            ),
            // One that sets nothing is let by for none of them.
            (
                r#"{"card":"c","act":"change","set":{},"base":1}"#,
                &["change.words"],
            ),
        ] {
            assert_eq!(needs(&act(text)).collect::<Vec<_>>(), needed, "{text}");
        }
    }
}
