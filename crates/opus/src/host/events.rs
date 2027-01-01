// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a run says while it runs, and what its worker service refused it.
//!
//! What an attempt says that was shown a credential passes the teller's mask
//! before a row has it (`core::unsaid`). Each batch is masked by itself, and
//! what is left of the one before with it: an event whose end could be the
//! beginning of a credential is kept here, in memory, until what follows
//! says that it is none, or the attempt closes. Nothing of it is written
//! meanwhile, and it goes with an attempt that ends any other way, as an
//! event does that was never said.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, PoisonError};

use prima::Refusal;
use prima::json::{self, Value, object};
use prima::locus::host_api::{Callback, End, read_push_deltas, read_record_denial};
use prima::task::BoxFuture;
use prima::words::is_unseen;
use prima::{Class, Generation, Reason, RunId};
use sanctum::{Items, Raw, Reader, Source};
use tokio::sync::OwnedMutexGuard;

use super::{ENDED, LOST, Live, Of, answered, denied, unread};
use crate::core::budget::Kind;
use crate::core::unsaid::{Place, asked, places, without};
use crate::locus::brain::reason::plain;
use crate::locus::host::{Answer, Call};
use crate::places::Use;
use crate::runs::RUN_EVENTS;
use crate::{Opus, kept, rows};

/// The most bytes one event spans, and how many a run may say.
const MAX_EVENT_BYTES: usize = 64 * 1024;
pub(crate) const MAX_EVENTS: u64 = Kind::Emits.most().spent;

/// The most bytes of what waits of one attempt: several times what the
/// longest credential takes in any form it is looked for in.
const MAX_UNSAID_BYTES: usize = 256 * 1024;
/// How many places are asked of one by one whether a credential begins at
/// their end. What is said in more of them waits for the attempt's close.
const MAX_PLACES: usize = 16;
/// How often a text is masked before it is given up: once to find a
/// credential, once to find one that several events spell, and once to find
/// nothing.
const MASKS: usize = 4;

/// What a worker service refuses a guest that its manifest does not allow.
/// Anything else it refuses is no more than a request that failed.
const DENIALS: [&str; 7] = [
    "domain_blocked",
    "method_blocked",
    "scheme_blocked",
    "request_too_large",
    "response_too_large",
    "private_ip_blocked",
    "rate_limited",
];

const NO_MASK: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("mask_unsettled"),
    "This couldn't be saved.",
);

/// What waits of each attempt that was shown a credential, by its run.
#[derive(Default)]
pub(crate) struct Unsaid(Mutex<HashMap<(RunId, Generation), Arc<Waiting>>>);

type Waiting = tokio::sync::Mutex<Vec<Value>>;

impl Unsaid {
    /// What waits of the attempt `of`, for as long as whoever has it works on
    /// it: what an attempt says is masked one batch after another.
    async fn of(&self, of: &Of) -> OwnedMutexGuard<Vec<Value>> {
        let waiting = {
            let mut all = self.0.lock().unwrap_or_else(PoisonError::into_inner);
            all.entry((of.run, of.fence)).or_default().clone()
        };
        waiting.lock_owned().await
    }

    /// The runs something waits of.
    pub(crate) fn runs(&self) -> Vec<RunId> {
        let all = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        all.keys().map(|(run, _)| *run).collect()
    }

    /// Forgets what waits of `run`, which has ended.
    pub(crate) fn forget(&self, run: RunId) {
        let mut all = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        all.retain(|(of, _), _| *of != run);
    }
}

/// One text on its way to the teller, whole or cut short at its end.
struct Text(Vec<Raw>);

impl Items<Raw> for Text {
    fn next(&mut self) -> BoxFuture<'_, Option<Raw>> {
        let next = self.0.pop();
        Box::pin(async { next })
    }
}

/// What one event is refused for, as its guest is told.
fn refused(kind: &str, message: &str) -> String {
    let refusal = object([("type", kind.into()), ("message", message.into())]);
    json::write(&object([("error", refusal)]))
}

/// What an event is answered that was taken, and what one that was not
/// because its tree has no more to say, or no more of it may wait.
fn taken() -> String {
    json::write(&object([("ok", Value::Bool(true))]))
}

fn too_much() -> String {
    refused(
        "resource_limit",
        "The run has written as much as it is allowed to.",
    )
}

/// The answer to a batch, of what each of its events is answered.
fn answer(replies: &[String]) -> Answer {
    let replies = replies.iter().map(|reply| reply.as_str().into());
    Answer::Ok(Value::List(replies.collect()))
}

/// The event `text` spells, a JSON object, or why it is none.
fn read_event(text: &str) -> Result<Value, String> {
    if text.len() > MAX_EVENT_BYTES {
        return Err(refused("request_too_large", "The event is too large."));
    }
    let not = |message| refused("dispatch_error", message);
    let event = json::read(text.as_bytes()).map_err(|_| not("The event is not JSON."))?;
    match event {
        Value::Object(_) => Ok(event),
        _ => Err(not("The event is not a JSON object.")),
    }
}

impl Opus {
    /// Answers what a run says and what was refused it.
    pub(super) async fn says(&self, of: Of, call: Call) -> Answer {
        match call.callback {
            Callback::PushDeltas => match read_push_deltas(&call.args) {
                Some(deltas) => {
                    let own = &of.call.attempt;
                    let its = deltas.iter().all(|delta| {
                        (&delta.attempt, &delta.execution_id, delta.fence)
                            == (&own.attempt, &own.execution_id, own.fence)
                    });
                    if !its {
                        return Answer::refused(LOST);
                    }
                    let events = deltas.into_iter().map(|delta| delta.event).collect();
                    self.push_deltas(of, events).await
                }
                None => unread(),
            },
            _ => match read_record_denial(&call.args) {
                Some(denial) => {
                    self.answered(move |tx| {
                        let live = of.live(tx, false)?;
                        if DENIALS.contains(&denial.kind.as_str()) {
                            denied(&live, &denial.kind)?;
                        }
                        Ok(Answer::Ok(Value::Bool(true)))
                    })
                    .await
                }
                None => unread(),
            },
        }
    }

    /// Adds what the run said to its events, in order, and answers each. What
    /// is no event spends nothing of what its tree may say.
    async fn push_deltas(&self, of: Of, events: Vec<String>) -> Answer {
        let at = of.clone();
        let read = self.step(move |tx| {
            let live = at.live(tx, false)?;
            let (root, holder) = (live.run.root, at.run.to_string());
            let (mut replies, mut said) = (Vec::with_capacity(events.len()), Vec::new());
            for event in &events {
                replies.push(match read_event(event) {
                    Err(why) => why,
                    // What a run says is of what its whole tree may say.
                    Ok(_) if !rows::spend(&live.rows, root, Kind::Emits, &holder, 1)? => too_much(),
                    Ok(event) => {
                        said.push(event);
                        taken()
                    }
                });
            }
            if !live.holder && !write(&live, std::mem::take(&mut said))? {
                return answered(Answer::refused(ENDED));
            }
            Ok((replies, said, live.holder))
        });
        let (mut replies, said, holder) = match read.await {
            Ok(read) => read,
            Err(answer) => return answer,
        };
        if !holder || said.is_empty() {
            return answer(&replies);
        }
        // One batch of it after another, each with what waits of the last.
        let mut waiting = self.unsaid.of(&of).await;
        let all = waiting.iter().cloned().chain(said).collect();
        let Ok((said, waits)) = self.settled(&of, all, false).await else {
            return Answer::refused("unavailable");
        };
        let bytes: usize = waits.iter().map(|it| json::write(it).len()).sum();
        if bytes > MAX_UNSAID_BYTES {
            // None of the batch is taken, and what waited waits on.
            let ours = replies.iter_mut().filter(|reply| **reply == taken());
            ours.for_each(|reply| *reply = too_much());
            return answer(&replies);
        }
        let written = self.step(move |tx| {
            let live = of.live(tx, false)?;
            if write(&live, said)? {
                Ok(())
            } else {
                answered(Answer::refused(ENDED))
            }
        });
        match written.await {
            Ok(()) => {
                *waiting = waits;
                answer(&replies)
            }
            Err(refused) => refused,
        }
    }

    /// The last of what an attempt said that was shown a credential, and its
    /// end, both masked. None when the mask cannot be had.
    pub(super) async fn last_said(&self, of: &Of, end: End) -> Option<(Vec<Value>, End)> {
        let waiting = self.unsaid.of(of).await;
        let (said, _) = self.settled(of, waiting.clone(), true).await.ok()?;
        let masked = async |value: Value| {
            let (mut whole, _) = self.settled(of, vec![value], true).await.ok()?;
            whole.pop()
        };
        let text = async |text: String| match masked(text.as_str().into()).await? {
            Value::Text(text) => Some(text),
            _ => None,
        };
        let end = match end {
            End::Completed { output } => End::Completed {
                output: masked(output).await?,
            },
            // As it came, and once more without what nobody sees: a credential
            // that holds such a thing is found in the first alone, and one that
            // such a thing was put into in the second alone.
            End::Failed { error, abandoned } => {
                let masked = text(error).await?;
                let seen = legible(&masked);
                let error = if seen == masked {
                    seen
                } else {
                    text(seen).await?
                };
                End::Failed { error, abandoned }
            }
            End::Refused { .. } => end,
        };
        Some((said, end))
    }

    /// What may be written down of `said`, each with nothing in it that the
    /// teller finds, by itself or with the others, and what has to wait: the
    /// first in which something may begin that is not said whole yet, and
    /// all after it, so that they stay in their order. Of what is `over`
    /// nothing waits.
    async fn settled(
        &self,
        of: &Of,
        said: Vec<Value>,
        over: bool,
    ) -> Result<(Vec<Value>, Vec<Value>), Refusal> {
        if said.is_empty() {
            return Ok((said, Vec::new()));
        }
        let (mut said, mut at) = (said, None);
        for _ in 0..MASKS {
            let places = places(&said);
            let text = asked(&said, &places);
            let masked = self.masks((of.run, of.fence), &text, false).await?;
            if masked == text {
                at = Some(places);
                break;
            }
            said = without(said, &places, &masked).ok_or(NO_MASK)?;
        }
        // It is masked for ever: a credential the mask itself spells.
        let places = at.ok_or(NO_MASK)?;
        if over {
            return Ok((said, Vec::new()));
        }
        let mut from = said.len();
        for (nth, place) in places.iter().enumerate() {
            let waits = self.waits_at(of, place, nth < MAX_PLACES).await?;
            from = waits.map_or(from, |waits| from.min(waits));
        }
        let waits = said.split_off(from);
        Ok((said, waits))
    }

    /// Which event has to wait for what is said next at `place`, if one does.
    async fn waits_at(
        &self,
        of: &Of,
        place: &Place,
        is_asked: bool,
    ) -> Result<Option<usize>, Refusal> {
        if !is_asked {
            return Ok(Some(place.first()));
        }
        let cut = self.masks((of.run, of.fence), &place.text, true).await?;
        Ok(place.unfinished(&cut))
    }

    /// `text` as the teller masks it of all that `attempt` of `run` was shown,
    /// as one that is whole or was `cut` short.
    pub(super) async fn masks(
        &self,
        of: (RunId, Generation),
        text: &str,
        cut: bool,
    ) -> Result<String, Refusal> {
        let masked = self.masked(of, text.as_bytes(), cut).await?;
        String::from_utf8(masked).map_err(|_| NO_MASK)
    }

    /// The same of bytes that need be no text.
    pub(super) async fn masked(
        &self,
        (run, attempt): (RunId, Generation),
        bytes: &[u8],
        cut: bool,
    ) -> Result<Vec<u8>, Refusal> {
        let mut raw = vec![Raw::Data(bytes.to_vec())];
        if cut {
            // The last goes first.
            raw.insert(0, Raw::Cut);
        }
        let place = self.place_of(run, Use::Look).await?;
        let of = Reader::Attempt { run, attempt };
        let mut masked = place.masks(of, Source::new(Text(raw))).await?;
        let mut out = Vec::with_capacity(bytes.len());
        while let Some(piece) = masked.masked.next().await {
            out.extend(piece?);
        }
        Ok(out)
    }
}

/// `text` without what nobody sees in it, a terminal's sequences among it. Its
/// lines and tabs stay.
pub(super) fn legible(text: &str) -> String {
    let is_seen = |c: &char| matches!(c, '\n' | '\t') || !is_unseen(*c);
    plain(text).chars().filter(is_seen).collect()
}

/// Tells whoever reads the run's events each of `said`. False where its tree
/// has said all it may, and ended there.
pub(super) fn write(live: &Live<'_, '_>, said: Vec<Value>) -> Result<bool, Refusal> {
    live.home.signal(RUN_EVENTS);
    for event in said {
        if !kept::says(&live.rows, live.run.root, live.run.id, event)? {
            return Ok(false);
        }
    }
    Ok(true)
}
