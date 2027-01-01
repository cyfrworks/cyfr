// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A program at its terminal: a person opens it, types there, has it shown
//! as large as their screen, and closes it. Any other session of a program is
//! ended here too, whoever it was opened for: the program is its person's.
//!
//! It is theirs and no page's: whoever of theirs comes back to it reads on.
//! What is typed is given to the program once. Where the service did not
//! answer nobody knows whether it was, and it is given to it by nobody again.
//! Opening one is what its person did, and is written down and counted among
//! their calls. What they type there goes on with that and is neither: each
//! terminal takes so much of it in a minute (`TYPED`).

use std::sync::Arc;

use arca::{Lane, ReadTx};
use prima::task::BoxFuture;
use prima::{Class, Reason, Refusal, RunId, Seq, b64};
use sanctum::{Admitted, Amount, Event, Grant, Items, Repeat, Source};

use super::held::Live;
use super::output::{Told, ended_by};
use super::rows::{self, Program, Session};
use super::sessions::{Does, Enter, Wants, entering, over, settle};
use super::{NO_SESSION, Programs};
use crate::Opus;
use crate::core::session::{Over, State};
use crate::locus::backends::MAX_CHUNK_BYTES;
use crate::locus::backends::answer::Written as Given;
use crate::locus::backends::client::Asked as Answer;
use crate::locus::backends::message::Size;
use crate::locus::brain::SIGN_IN_WORD;
use crate::ops::program::{self, Input, Way, Written, WrittenEnded};
use crate::ops::{ProgramInput, ProgramOutput, ProgramSession};

/// The most that one terminal takes in a minute of what is typed there, and of
/// its sizes: twenty calls a second, each with whatever was typed since the
/// last, and a text of a million letters that is pasted.
pub(super) const TYPED: Amount = Amount {
    calls: 1_200,
    bytes: 64 * MAX_CHUNK_BYTES as u64,
};

const NOT_TYPED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("program_input_invalid"),
    "Nothing can be typed there so: it is base64 of 1 to 65,536 bytes.",
);
const WORDS: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("program_arguments_invalid"),
    "A word after a program's command holds no character that is not shown, and none goes with its sign-in.",
);

/// What came of one act at a terminal.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Acted {
    /// This session, of its program as it is at this revision, where that is
    /// known.
    Opened(RunId, Option<u64>),
    Closed(RunId),
}

/// Whether a word reads as it is run: it holds nothing that controls a
/// terminal.
fn is_shown(word: &str) -> bool {
    !word.chars().any(char::is_control)
}

/// The session a call names, as the terminal of the program it names.
fn terminal_of(name: String) -> impl Fn(&Program, &Session) -> bool + Send + 'static {
    move |program, session| program.name == name && session.way == Way::Terminal
}

impl Programs<'_> {
    /// Opens a program's terminal, or ends a session of the program.
    pub async fn act(&self, op: Admitted<ProgramSession>) -> Result<Acted, Refusal> {
        let op = Arc::new(op);
        let enter = {
            let op = op.clone();
            entering(move |tx| op.enter(tx))
        };
        let program = op.args().program.clone();
        match &op.args().act {
            program::Act::Open(open) => {
                let mut argv = open.arguments.clone().unwrap_or_default();
                if !argv.iter().all(|word| is_shown(word)) {
                    return Err(WORDS);
                }
                if open.sign_in.is_some() {
                    if !argv.is_empty() {
                        return Err(WORDS);
                    }
                    argv.push(SIGN_IN_WORD.to_owned());
                }
                let wants = Wants {
                    program,
                    way: Way::Terminal,
                    key: None,
                    argv,
                    size: Some(Size {
                        rows: open.rows,
                        cols: open.columns,
                    }),
                    call_key: op.key().map(|key| key.key().to_owned()),
                    person: op.person(),
                    standing: op.standing(),
                    does: open.sign_in.map_or(Does::Terminal, Does::SignIn),
                };
                let live = self.opus.opens(wants, enter).await?;
                let live = live.goes_on();
                Ok(Acted::Opened(live.id, Some(live.revision)))
            }
            program::Act::Close(close) => {
                let id = RunId::parse(&close.session).map_err(|_| NO_SESSION)?;
                self.closes(id, program, enter).await?;
                Ok(Acted::Closed(id))
            }
        }
    }

    /// Gives a program's terminal what its person typed there, or its size.
    pub async fn input(&self, op: Admitted<ProgramInput>) -> Result<(), Refusal> {
        let (typed, size) = match &op.args().input {
            Input::Base64(typed) => (b64::decode(typed).ok_or(NOT_TYPED)?, None),
            Input::Size(size) => {
                let (rows, cols) = (size.rows, size.columns);
                (Vec::new(), Some(Size { rows, cols }))
            }
        };
        if size.is_none() && !(1..=MAX_CHUNK_BYTES).contains(&typed.len()) {
            return Err(NOT_TYPED);
        }
        let id = RunId::parse(&op.args().session).map_err(|_| NO_SESSION)?;
        // It is counted before any row is asked for, and for a session that is
        // theirs alone: any other is refused by what the rows say of it.
        let (store, theirs) = (self.opus.sanctum.store(), op.person());
        if let Some(live) = self.opus.held.live(id).filter(|it| it.person == theirs) {
            live.typed.takes(|| store.now(), typed.len())?;
        }
        let of = terminal_of(op.args().program.clone());
        let enter = entering(move |tx| op.enter(tx));
        let live = self.opus.admits(id, None, enter, of).await?;
        let reached = self.opus.gives_to(&live).await?;
        let _changes = size.is_none().then(|| self.opus.held.changes(&live.server));
        let given = match size {
            Some(size) => reached.resize(size).await,
            None => reached.input(typed).await,
        };
        self.opus.given(&live, given).await
    }

    /// What the call `op` opened when it was first made. Of anything else it
    /// did nobody knows. Its program is what the session runs for as long as it
    /// is at the version the session was opened at.
    pub(crate) fn opened(
        rows: &impl arca::ScopedRead,
        op: &Repeat<ProgramSession>,
    ) -> Result<Acted, Refusal> {
        let opens = matches!(op.args().act, program::Act::Open(_));
        let opened = opens.then(|| rows::session_by_key(rows, op.key().key()));
        let opened = opened.transpose()?.flatten();
        let opened = opened.ok_or(Repeat::<ProgramSession>::unanswerable())?;
        let program = rows::program_of(rows, &opened.server)?;
        let runs = program.filter(|it| it.epoch == opened.epoch);
        Ok(Acted::Opened(opened.id, runs.map(|it| it.revision)))
    }

    /// Ends the session `id` of `program`, whatever it is used as. One that
    /// ended is closed.
    async fn closes(&self, id: RunId, program: String, enter: Enter) -> Result<(), Refusal> {
        let held = self.opus.held.clone();
        let closed = self.opus.sanctum.store().write(Lane::Control, move |tx| {
            let rows = tx.athanor(&enter(tx)?);
            let session = rows::session(&rows, id)?.ok_or(NO_SESSION)?;
            let of = rows::program_of(&rows, &session.server)?.ok_or(NO_SESSION)?;
            if of.name != program {
                return Err(NO_SESSION);
            }
            settle(&held, tx, &rows, id, &Over::CLOSED).map(drop)
        });
        closed.await
    }

    /// What a terminal shows, from the oldest that is still held, or from
    /// after the piece `after`.
    pub async fn output(
        &self,
        grant: Grant<ProgramOutput>,
        after: Option<Seq>,
    ) -> Result<Source<Event<Written>>, Refusal> {
        let id = RunId::parse(&grant.subject().session).map_err(|_| NO_SESSION)?;
        let found = self.opus.sanctum.store().read(move |tx: &ReadTx<'_>| {
            let rows = grant.read(tx)?;
            let session = rows::session(&rows, id)?.ok_or(NO_SESSION)?;
            let of = rows::program_of(&rows, &session.server)?.ok_or(NO_SESSION)?;
            let named = grant.subject().program.clone();
            let is_it = terminal_of(named)(&of, &session);
            is_it.then_some(session).ok_or(NO_SESSION)
        });
        let session = found.await?;
        let live = self.opus.held.live(id);
        let Some(live) = live.filter(|_| session.state != State::Ended) else {
            let over = session.reason.unwrap_or(Over::CLOSED);
            return Ok(Source::new(Ended(Some((after.unwrap_or_default(), over)))));
        };
        let place = live.tail.begins(after.map(|after| after.0));
        Ok(Source::new(Watch {
            opus: self.opus.clone(),
            live: Some(live),
            place,
        }))
    }
}

impl Opus {
    /// What `given` says of something the session's process was handed. A
    /// program that has ended is found to have by whoever reads on: what it
    /// wrote last is still there for them.
    pub(super) async fn given(&self, live: &Live, given: Answer<Given>) -> Result<(), Refusal> {
        match given {
            Ok(Given::Running) => Ok(()),
            Ok(Given::Ended(by)) => Err(over(Some(&ended_by(by, None)))),
            Err(undone) => Err(self.meets(live, undone).await),
        }
    }
}

/// The end of a session that is over already.
struct Ended(Option<(Seq, Over)>);

impl Items<Event<Written>> for Ended {
    fn next(&mut self) -> BoxFuture<'_, Option<Event<Written>>> {
        let ended = self.0.take();
        Box::pin(async move { ended.map(|(after, over)| end(after.0 + 1, &over)) })
    }
}

fn end(seq: u64, over: &Over) -> Event<Written> {
    let reason = Some(over.says().into_owned());
    Event {
        seq: Seq(seq),
        data: Written::Ended(WrittenEnded { reason }),
    }
}

/// One reader of a terminal, at its own pace. The service is asked for more
/// by whoever has read all that is held, one at a time.
struct Watch {
    opus: Opus,
    /// None once its end was told.
    live: Option<Arc<Live>>,
    place: u64,
}

impl Items<Event<Written>> for Watch {
    fn next(&mut self) -> BoxFuture<'_, Option<Event<Written>>> {
        Box::pin(async move {
            let live = self.live.clone()?;
            loop {
                if let Some((place, told)) = live.tail.after(self.place) {
                    self.place = place;
                    live.uses(self.opus.sanctum.store().now().0);
                    let data = match told {
                        Told::Piece(bytes) => Written::Base64(b64::encode(&bytes)),
                        Told::Missed(missed) => Written::Missed(missed),
                        Told::Over(over) => {
                            self.live = None;
                            return Some(end(place, &over));
                        }
                    };
                    return Some(Event {
                        seq: Seq(place),
                        data,
                    });
                }
                self.opus.reads_on(&live, self.place).await;
            }
        })
    }
}

impl Opus {
    /// Has the next of what the session's process writes be held for whoever
    /// reads it, unless there is some past `place` by the time it is asked
    /// for. One that ended is written down as ended. What was typed there can
    /// have done its work only by then, so that marks the program as well.
    async fn reads_on(&self, live: &Arc<Live>, place: u64) {
        let mut written = live.reads(self).await;
        if live.tail.after(place).is_some() {
            return;
        }
        let next = written.next().await;
        match &next {
            super::output::Next::Over(over) => self.ends(live, over.clone()).await,
            _ => self.held.marks(&live.server),
        }
        live.tail.takes(next);
    }
}
