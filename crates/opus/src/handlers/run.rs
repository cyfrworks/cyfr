// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::sync::Arc;

use arca::{ReadTx, ScopedRead, StoreError};
use prima::answer;
use prima::json::{self, Document, Value};
use prima::piece::of_text;
use prima::task::BoxFuture;
use prima::{Operation, Refusal, RunId, Seq};
use sanctum::{Admitted, Event, Grant, Repeat, Source};
use serde::{Deserialize, de::value::StrDeserializer};

use crate::ops::{
    RunEvents, RunGet, RunGetAnswer, RunHandlers, RunList, RunListAnswer, RunStart, RunStartAnswer,
    RunStop, RunStopAnswer, run,
};
use crate::rows::{self, Listed, Told};
use crate::runs::{Answered, Origin, RUN_ENDED, RUN_EVENTS, RunEnd, RunState, RunView, Stopped};
use crate::watch::{Look, watch};
use crate::{Opus, runs};

/// The least room the first piece of what a run returned has, however much
/// describes the run.
const LEAST_ROOM: usize = answer::TO_A_TURN / 4;
/// The most runs one answer lists, and how many things of a run are read at
/// once.
const AT_ONCE: u64 = 50;
/// The most posts of unknown fate one answer names.
const POSTS: usize = 64;
/// The most characters of a reason.
const REASON_CHARS: usize = 1_024;

/// What a run said, as the object it is.
fn document(event: &Value) -> Result<Document, Refusal> {
    let read = Document::parse(&json::write(event));
    Ok(read.map_err(|_| rows::CORRUPT)?)
}

impl From<Origin> for run::RunOrigin {
    fn from(origin: Origin) -> Self {
        match origin {
            Origin::Interactive => Self::Interactive,
            Origin::Programmatic => Self::Programmatic,
            Origin::Schedule => Self::Schedule,
            Origin::Webhook => Self::Webhook,
            Origin::Feed => Self::Feed,
        }
    }
}

impl From<&RunState> for run::State {
    fn from(state: &RunState) -> Self {
        match state {
            RunState::Admitted => Self::Admitted,
            RunState::Running => Self::Running,
            RunState::Parked(_) => Self::Parked,
            RunState::Ended(RunEnd::Completed(_)) => Self::Completed,
            RunState::Ended(RunEnd::Failed(_)) => Self::Failed,
            RunState::Ended(RunEnd::Stopped) => Self::Stopped,
            RunState::Ended(RunEnd::Lapsed) => Self::Lapsed,
            RunState::Ended(RunEnd::Uncertain) => Self::Uncertain,
        }
    }
}

impl From<Answered> for run::Answered {
    fn from(answered: Answered) -> Self {
        match answered {
            Answered::Ok => Self::Ok,
            Answered::Err => Self::Err,
        }
    }
}

/// A state by the name its row has.
fn state_of(name: &str) -> run::State {
    match name {
        "running" => run::State::Running,
        "parked" => run::State::Parked,
        "completed" => run::State::Completed,
        "failed" => run::State::Failed,
        "stopped" => run::State::Stopped,
        "lapsed" => run::State::Lapsed,
        _ => run::State::Uncertain,
    }
}

impl From<RunView> for run::Run {
    fn from(view: RunView) -> Self {
        let state = run::State::from(&view.state);
        let (card, reason, call_refusal) = match view.state {
            RunState::Parked(card) => (Some(card), None, None),
            RunState::Ended(RunEnd::Failed(why)) => {
                let name = StrDeserializer::<serde::de::value::Error>::new(why.reason.as_str());
                let call_refusal = <run::CallRefusal as Deserialize>::deserialize(name).ok();
                let reason = call_refusal
                    .is_none()
                    .then(|| why.message.chars().take(REASON_CHARS).collect());
                (None, reason, call_refusal)
            }
            _ => (None, None, None),
        };
        Self {
            run: view.id,
            entry: view.entry,
            function: view.function,
            state,
            answered: view.answered.map(Into::into),
            input: None,
            card,
            reason,
            call_refusal,
            origin: view.origin.into(),
            standing: view.standing,
            thread: view.thread,
            parent: view.parent,
            started_at: view.started_at,
            ended_at: view.ended_at,
        }
    }
}

/// The most characters of what it was called with told with a run among
/// others.
const INPUT_CHARS: usize = 200;

/// `input` as a run among others tells it.
fn first(input: &str) -> String {
    if input.chars().nth(INPUT_CHARS).is_none() {
        return input.to_owned();
    }
    let first = input.chars().take(INPUT_CHARS - 1);
    first.chain(['…']).collect()
}

/// The beginning of what the run was called with, read where its person asks
/// and for no turn.
fn input<O: Operation>(
    call: &Admitted<O>,
    rows: &impl ScopedRead,
    run: RunId,
) -> Result<Option<String>, StoreError> {
    match call.execution() {
        None => rows::input(rows, run),
        Some(_) => Ok(None),
    }
}

/// Whoever is answered of a run has read what the run drew on.
macro_rules! drew_on {
    ($call:expr, $view:expr) => {
        for scope in $view.read_scopes.iter() {
            $call.drew_on(*scope);
        }
    };
}

impl RunHandlers for Opus {
    fn get(&self, call: Admitted<RunGet>) -> BoxFuture<'_, Result<RunGetAnswer, Refusal>> {
        let opus = self.clone();
        Box::pin(self.sanctum.store().read(move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let args = call.args();
            let view = opus.runs().get(&rows, args.run)?.ok_or(runs::NOT_FOUND)?;
            opus.lately.notes(&rows, args.run, tx.now().0)?;
            drew_on!(call, view);
            // What describes the run comes with the first piece of what it returned
            // alone, so that the pieces after it always have room.
            let is_first = args.from.unwrap_or_default() == 0;
            let posts = if is_first { POSTS } else { 0 };
            let uncertain = view.uncertain_posts.iter().take(posts);
            let uncertain = uncertain.map(|post| run::Uncertain {
                op: post.op.clone(),
                key: post.key.clone(),
            });
            let uncertain = uncertain.collect();
            let input = input(&call, &rows, args.run)?.filter(|_| is_first);
            let returned = match &view.state {
                RunState::Ended(RunEnd::Completed(output)) => Some(json::write(output)),
                _ => None,
            };
            let changes = view.changes.as_deref().filter(|_| is_first);
            let changes = changes.map(Document::parse).transpose();
            let changes = changes.map_err(|_| rows::CORRUPT)?;
            let mut answer = RunGetAnswer::Run {
                run: run::Run {
                    input: input.as_deref().map(first),
                    ..view.into()
                },
                changes,
                input,
                output: None,
                next: None,
                uncertain,
            };
            let left = answer::TO_A_TURN.saturating_sub(answer::bytes(&answer));
            let RunGetAnswer::Run { output, next, .. } = &mut answer;
            if let Some(text) = returned {
                let (piece, goes_on) = of_text(&text, args.from, left.max(LEAST_ROOM))?;
                (*output, *next) = (Some(piece.to_owned()), goes_on);
            }
            Ok(answer)
        }))
    }

    fn list(&self, call: Admitted<RunList>) -> BoxFuture<'_, Result<RunListAnswer, Refusal>> {
        Box::pin(self.sanctum.store().read(move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let args = call.args();
            let listed = Listed {
                before: args.before,
                // A name has no capitals.
                named: args.named.as_deref().map(str::to_ascii_lowercase),
                open: args.open.unwrap_or_default(),
                most: AT_ONCE + 1,
            };
            let views = rows::views(&rows, &listed)?;
            // That there is more says that the next one is there too.
            for view in &views {
                drew_on!(call, view);
            }
            let runs = views.into_iter().map(|view| {
                let input = input(&call, &rows, view.id)?;
                Ok(run::Run {
                    input: input.as_deref().map(first),
                    ..view.into()
                })
            });
            let runs = runs.collect::<Result<Vec<run::Run>, StoreError>>()?;
            let room = answer::room(call.execution().is_some());
            let (runs, more) = answer::page(runs, AT_ONCE as usize, room);
            let next = runs.last().filter(|_| more).map(|run| run.run);
            Ok(RunListAnswer::Runs { runs, next })
        }))
    }

    fn start(&self, call: Admitted<RunStart>) -> BoxFuture<'_, Result<RunStartAnswer, Refusal>> {
        Box::pin(async move {
            let run = self.runs().start(call).await?;
            Ok(RunStartAnswer::Started { run })
        })
    }

    fn start_repeat(
        &self,
        call: Repeat<RunStart>,
    ) -> BoxFuture<'_, Result<RunStartAnswer, Refusal>> {
        Box::pin(async move {
            let run = self.runs().started(call).await?;
            Ok(RunStartAnswer::Started { run })
        })
    }

    fn stop(&self, call: Admitted<RunStop>) -> BoxFuture<'_, Result<RunStopAnswer, Refusal>> {
        Box::pin(async move {
            let run = call.args().run;
            Ok(match self.runs().stop(call).await? {
                Stopped::Stopped => RunStopAnswer::Stopped { run },
                Stopped::Ended(state, answered) => RunStopAnswer::Ended {
                    run,
                    state: (&state).into(),
                    answered: answered.map(Into::into),
                },
            })
        })
    }

    fn events(
        &self,
        grant: Grant<RunEvents>,
        after: Option<Seq>,
    ) -> BoxFuture<'_, Result<Source<Event<run::RunEvent>>, Refusal>> {
        Box::pin(async move {
            let (grant, store) = (Arc::new(grant), self.sanctum.store().clone());
            let (of, lately) = (store.clone(), self.lately.clone());
            let read = move |after: Seq| {
                let (grant, store, lately) = (grant.clone(), of.clone(), lately.clone());
                let looks = move |tx: &ReadTx<'_>| {
                    let (rows, run) = (grant.read(tx)?, grant.subject().run);
                    let answered = rows::run(&rows, run)?.ok_or(runs::NOT_FOUND)?.answered;
                    let told = rows::told_of(&rows, run, after, AT_ONCE)?;
                    let more = told.len() as u64 == AT_ONCE;
                    if !told.is_empty() {
                        lately.notes(&rows, run, tx.now().0)?;
                    }
                    let events = told.into_iter().map(|rows::ToldOf(seq, told)| {
                        let data = match told {
                            Told::Said(event) => run::RunEvent::Said(document(&event)?),
                            Told::State(state, card) => {
                                let state = state_of(state);
                                let answered = answered.filter(|_| state == run::State::Completed);
                                run::RunEvent::State(run::Stands {
                                    state,
                                    answered: answered.map(Into::into),
                                    card,
                                })
                            }
                        };
                        Ok(Event { seq, data })
                    });
                    let events = events.collect::<Result<Vec<_>, Refusal>>()?;
                    let upto = events.last().map_or(after, |last| last.seq);
                    Ok(Look { events, upto, more })
                };
                Box::pin(async move { store.read(looks).await }) as BoxFuture<'static, _>
            };
            let heads = [RUN_EVENTS, RUN_ENDED];
            watch(&store, heads, after.unwrap_or_default(), read).await
        })
    }
}
