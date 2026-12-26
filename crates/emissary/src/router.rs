// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What an open tincture's frame asks, over the socket of the kernel that
//! shows it.
//!
//! The socket's session proves only that this kernel may carry the frames it
//! opened. Every message is judged by the frame's own row: a call is made as
//! that frame's, and the Gate lets it run a reagent its release names and do
//! nothing else. Whoever has no session has opened no frame, and carries none.

use std::sync::Arc;

use opus::ops::{RunStart, RunStartAnswer};
use opus::{RUN_ENDED, RUN_EVENTS, RunState};
use prima::json::Value;
use prima::op::Lane;
use prima::{Class, FrameId, GateRejection, Operation as _, Reason, Refusal, RunId, Seq};
use sanctum::{FRAMES, RawCall, Session};
use serde::Serialize;
use serde_json::value::RawValue;

use crate::kernel::{BUSY, Socket};
use crate::serve::surface;
use crate::sync::{self, Framed, FromFrame, Invoke};

const UNREADABLE: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("answer_unreadable"),
    "Something went wrong.",
);

const NO_FRAME: Refusal = surface(
    Class::NotFound,
    "frame_not_found",
    "There is no such frame.",
);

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
        if let FromFrame::Invoke(asked) = msg {
            says(socket, frame, asked.id, &Err(NO_FRAME.into()));
        }
        return;
    };
    let held = socket.clone();
    match msg {
        FromFrame::Close => {
            let work = async move { close(&held, &session, frame).await };
            tasks.effect("sync.frame", Box::pin(work));
        }
        FromFrame::Invoke(asked) => {
            let Ok(one) = socket.invokes.clone().try_acquire_owned() else {
                return says(socket, frame, asked.id, &Err(BUSY.into()));
            };
            let work = async move {
                if let Some(came) = invoke(&held, &session, frame, &asked).await {
                    says(&held, frame, asked.id, &came);
                }
                drop(one);
            };
            tasks.effect("sync.frame", Box::pin(work));
        }
    }
}

fn says(socket: &Socket, frame: FrameId, id: u64, came: &Result<Value, GateRejection>) {
    let said = sync::frame_result(frame, id, came);
    socket.out.say(Lane::Interactive, said);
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
    let _ = ended.await;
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
