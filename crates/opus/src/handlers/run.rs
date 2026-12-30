// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::sync::Arc;

use arca::ReadTx;
use prima::json::{self, Document, Value};
use prima::task::BoxFuture;
use prima::{Class, Reason, Refusal, Seq};
use sanctum::{Admitted, Event, Grant, Repeat, Source};
use serde::{Deserialize, de::value::StrDeserializer};

use crate::ops::{
    RunEvents, RunGet, RunGetAnswer, RunHandlers, RunList, RunListAnswer, RunStart, RunStartAnswer,
    RunStop, RunStopAnswer, run,
};
use crate::rows::{self, Listed, Told};
use crate::runs::{Origin, RUN_ENDED, RUN_EVENTS, RunEnd, RunState, RunView, Stopped};
use crate::watch::{Look, watch};
use crate::{Opus, runs};

const NO_PIECE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("piece_invalid"),
    "Nothing is read from there. Read on from what the piece before named.",
);

/// The most bytes of what a run returned that one answer has.
const PIECE_BYTES: usize = 32 * 1024;
/// The most runs one answer lists, and how many things of a run are read at
/// once.
const AT_ONCE: u64 = 50;
/// The most posts of unknown fate one answer names.
const POSTS: usize = 64;
/// The most characters of a reason.
const REASON_CHARS: usize = 1_024;

/// The piece of `text` that begins at the byte `from`, and where the next one
/// does. Neither cuts a character.
fn piece(text: &str, from: Option<u64>) -> Result<(String, Option<u64>), Refusal> {
    let from = usize::try_from(from.unwrap_or_default()).map_err(|_| NO_PIECE)?;
    if from > 0 && from >= text.len() {
        return Err(NO_PIECE);
    }
    let end = text.floor_char_boundary(from.saturating_add(PIECE_BYTES));
    let held = text.get(from..end).ok_or(NO_PIECE)?;
    Ok((held.to_owned(), (end < text.len()).then_some(end as u64)))
}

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
            card,
            reason,
            call_refusal,
            origin: view.origin.into(),
            standing: view.standing,
            parent: view.parent,
            started_at: view.started_at,
            ended_at: view.ended_at,
        }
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
            drew_on!(call, view);
            let uncertain = view.uncertain_posts.iter().take(POSTS);
            let uncertain = uncertain.map(|post| run::Uncertain {
                op: post.op.clone(),
                key: post.key.clone(),
            });
            let uncertain = uncertain.collect();
            let returned = match &view.state {
                RunState::Ended(RunEnd::Completed(output)) => Some(json::write(output)),
                _ => None,
            };
            let returned = returned.map(|text| piece(&text, args.from)).transpose()?;
            let (output, next) = returned.unzip();
            let changes = view.changes.as_deref().map(Document::parse).transpose();
            let changes = changes.map_err(|_| rows::CORRUPT)?;
            Ok(RunGetAnswer::Run {
                run: view.into(),
                changes,
                output,
                next: next.flatten(),
                uncertain,
            })
        }))
    }

    fn list(&self, call: Admitted<RunList>) -> BoxFuture<'_, Result<RunListAnswer, Refusal>> {
        Box::pin(self.sanctum.store().read(move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let args = call.args();
            let listed = Listed {
                before: args.before,
                entry: args.entry.clone(),
                open: args.open.unwrap_or_default(),
                most: AT_ONCE + 1,
            };
            let mut views = rows::views(&rows, &listed)?;
            let more = views.len() as u64 > AT_ONCE;
            views.truncate(AT_ONCE as usize);
            for view in &views {
                drew_on!(call, view);
            }
            let next = views.last().filter(|_| more).map(|view| view.id);
            let runs = views.into_iter().map(run::Run::from).collect();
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
                Stopped::Ended(state) => RunStopAnswer::Ended {
                    run,
                    state: (&state).into(),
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
            let of = store.clone();
            let read = move |after: Seq| {
                let (grant, store) = (grant.clone(), of.clone());
                let looks = move |tx: &ReadTx<'_>| {
                    let (rows, run) = (grant.read(tx)?, grant.subject().run);
                    rows::run(&rows, run)?.ok_or(runs::NOT_FOUND)?;
                    let told = rows::told_of(&rows, run, after, AT_ONCE)?;
                    let more = told.len() as u64 == AT_ONCE;
                    let events = told.into_iter().map(|rows::ToldOf(seq, told)| {
                        let data = match told {
                            Told::Said(event) => run::RunEvent::Said(document(&event)?),
                            Told::State(state, card) => run::RunEvent::State(run::Stands {
                                state: state_of(state),
                                card,
                            }),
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
