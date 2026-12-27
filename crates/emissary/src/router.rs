// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What an open tincture's frame asks, over the socket of the kernel that
//! shows it.
//!
//! The socket's session proves only that this kernel may carry the frames it
//! opened. Every message is judged by the frame's own row: a call is made as
//! that frame's, and the Gate lets it run a reagent its release names and do
//! nothing else. What an app asks its person for is raised as one card of
//! Sanctum's, and the app hears what they decided and never what was done.
//! What a frame tells the others open beside it is passed on and kept
//! nowhere, and only so much of it so often. Whoever has no session has opened no frame, and carries none.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, PoisonError};

use opus::ops::{RunStart, RunStartAnswer};
use opus::{RUN_ENDED, RUN_EVENTS, RunState};
use prima::digest::Digest;
use prima::json::Value;
use prima::op::Lane;
use prima::{
    Class, EntryRef, FrameId, GateRejection, OpName, Operation as _, PersonId, Reason, Refusal,
    RunId, Seq, SessionId, ShareId,
};
use sanctum::{FRAMES, FrameBinding, FrameContext, RawCall, Requested, Session};
use serde::Serialize;
use serde_json::value::RawValue;
use tokio::sync::{OwnedSemaphorePermit, Semaphore};

use crate::Home;
use crate::asking::Holder;
use crate::kernel::{BUSY, MAX_INVOKES, NOT_OFFERED, Socket};
use crate::serve::surface;
use crate::sync::{self, Framed, FromFrame, Invoke, Request, Tell};

pub(crate) const UNREADABLE: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("answer_unreadable"),
    "Something went wrong.",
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
pub(crate) fn heard(socket: &Arc<Socket>, session: Option<&Session>, framed: &Framed) {
    let (frame, tasks) = (framed.frame_id, &socket.home.tasks);
    let Some(msg) = FromFrame::read(&framed.msg) else {
        return;
    };
    let Some(session) = session.cloned() else {
        if let Some(id) = msg.id() {
            says(socket, frame, id, &Err(NO_FRAME.into()));
        }
        return;
    };
    let held = socket.clone();
    let asked = msg.id();
    let work: prima::task::BoxFuture<'static, ()> = match msg {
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
                tell(&held, &session, frame, &told).await;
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
async fn tell(socket: &Socket, session: &Session, frame: FrameId, told: &Tell) {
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
    shown(home, frame, session.id());
    home.shown().retain(|frame, _| !gone.contains(frame));
    for (other, of) in hear {
        let said = sync::frame_told(other, &told.value);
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
