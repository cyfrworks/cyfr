// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! An attempt from its claim to its close, and what its worker service says
//! of the runners it had.

use std::sync::Arc;

use arca::{HomeTx, StoreError, WriteTx};
use prima::digest::Digest;
use prima::json::{self, Members, Value, object};
use prima::locus::host_api::{
    Callback, End, MAX_ANSWER_BYTES, MemoryEnd, RunnerExited, Uncertain, is_out_of_time,
    read_attach, read_fetch_artifact, read_outcome, read_renew, read_runner_exited,
};
use prima::locus::worker::{Assignment, Token, TokenRefusal};
use prima::seal::sealed_len;
use prima::{Class, Reason, Refusal, b64};

use super::events::{legible, write};
use super::{ENDED, Gone, LOST, Live, Of, Step, unread};
use crate::core::run::Closed;
use crate::locus::brain::reason::held;
use crate::locus::calls::read_report_events;
use crate::locus::host::{Answer, Call};
use crate::locus::{LocusClient, now_ms, read_attempt_id};
use crate::rows::{CloseAnswer, Known};
use crate::runs::{
    Ending, LEASE_MS, MEMORY_LIMIT_MET, MEMORY_RAN_OUT, REFUSED_BY_LOCUS, RUN_EVENTS,
    RUN_TOO_LARGE, RUNNER_EXITED, RunEnd, UncertainPost, settle, settle_anywhere,
};
use crate::tables::OpusTables;
use crate::{Opus, rows};

const TOO_LARGE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("output_too_large"),
    "What it returned is larger than it may return.",
);
const UNMASKED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("output_unmasked"),
    "It was shown a credential, and what it returned could not be kept without it.",
);
const GUEST_FAILED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("run_failed"),
    "It did not finish.",
);
const OUT_OF_TIME: Refusal = Refusal::new(
    Class::Timeout,
    Reason::new("run_timed_out"),
    "It ran out of time.",
);

/// The most bytes that are kept of what was said of a failure. Quoted, and
/// with the home's own sentence before it, that is within what `run.get`
/// says of why a run failed.
const MAX_WORDS_BYTES: usize = 400;

/// Why a run failed that its runner closed with `error`, in the home's own
/// sentence alone.
fn failed(error: &str) -> Refusal {
    if is_out_of_time(error) {
        OUT_OF_TIME
    } else {
        GUEST_FAILED
    }
}

/// The same with what was said of it. That is none of the home's: a reagent
/// can have a part in it, by what it names what it has. It follows the home's
/// sentence quoted as JSON, so that nothing in it ends the quotation.
fn failed_saying(error: &str) -> Refusal {
    let (why, said) = (failed(error), held(error, MAX_WORDS_BYTES));
    if said.is_empty() {
        return why;
    }
    let quoted = json::write(&said.as_str().into());
    Refusal {
        message: format!("{} What was said of it: {quoted}", why.message).into(),
        ..why
    }
}

/// What a close is answered: what its runner posted, or why that was not
/// taken.
fn closed_answer(end: &End, answer: CloseAnswer) -> Answer {
    match answer {
        CloseAnswer::TooLarge => Answer::failed("the output exceeds the node's response size"),
        CloseAnswer::Unmasked => Answer::failed(&UNMASKED.message),
        CloseAnswer::Posted | CloseAnswer::Masked => match end {
            End::Completed { output } => Answer::Ok(output.clone()),
            End::Failed { error, .. } => Answer::Ok(error.as_str().into()),
            End::Refused { reason } => Answer::Ok(reason.message().into()),
        },
    }
}

/// Whether a reagent of `bytes` bytes reaches its runner: `fetch_artifact`
/// answers it as base64 in one sealed answer, which the keeper reads to a
/// bound.
pub(crate) fn deliverable(bytes: usize) -> bool {
    let encoded = bytes.div_ceil(3) * 4;
    // The answer's own members around it.
    sealed_len(encoded + 64) <= MAX_ANSWER_BYTES
}

impl Of {
    /// Whether the attempt is held by a runner that is not this call's.
    fn claimed_by_another(&self, tx: &WriteTx<'_>) -> Result<bool, StoreError> {
        let attempt = rows::live(&tx.home::<OpusTables>(), self.run)?;
        Ok(attempt.is_some_and(|attempt| {
            let another = attempt
                .runner
                .is_some_and(|runner| runner != self.call.runner);
            another && attempt.generation == self.fence
        }))
    }

    /// What this very close was answered when it was first posted, by the
    /// runner that closed the attempt. Any other close of an ended run is
    /// answered as one that ended, and so is a repeat of one that was masked:
    /// what was answered is kept nowhere, and what is posted again is not it.
    fn closed_as(
        &self,
        home: &HomeTx<'_, '_, OpusTables>,
        posted: Digest,
        end: &End,
    ) -> Result<Option<Answer>, StoreError> {
        let Some(attempt) = rows::live(home, self.run)? else {
            return Ok(None);
        };
        let its_runner = attempt.runner.as_deref() == Some(self.call.runner.as_str());
        let same =
            attempt.generation == self.fence && attempt.opening == self.call.member && its_runner;
        let closed = attempt.closed.filter(|(outcome, answer)| {
            *outcome == posted && same && *answer != CloseAnswer::Masked
        });
        Ok(closed.map(|(_, answer)| closed_answer(end, answer)))
    }
}

impl Opus {
    /// Answers a call of an attempt's own life.
    pub(super) async fn lives(&self, of: Of, call: Call) -> Answer {
        let args = &call.args;
        match call.callback {
            Callback::Attach => match read_attach(args) {
                Some(token) => self.attach(of, &token).await,
                None => unread(),
            },
            Callback::Renew => match read_renew(args) {
                Some(attempts) => {
                    self.answered(move |tx| Self::renew(tx, &of, &attempts))
                        .await
                }
                None => unread(),
            },
            Callback::FetchArtifact => match read_fetch_artifact(args) {
                Some(digest) => self.fetch_artifact(of, digest).await,
                None => unread(),
            },
            callback => match read_outcome(callback, args) {
                Some(outcome) if outcome.attempt == of.call.attempt.attempt => {
                    let posted = json::write(&Value::Object(args.clone()));
                    let posted = Digest::of(posted.as_bytes());
                    self.close(of, posted, outcome.end, outcome.uncertain).await
                }
                _ => unread(),
            },
        }
    }

    /// The runner claims the attempt its assignment names.
    async fn attach(&self, of: Of, token: &Token) -> Answer {
        let Ok(endpoint) = of.locus.endpoint() else {
            return Answer::refused("unavailable");
        };
        let assignment = match Assignment::verify(token, &endpoint.root.assign_key(), now_ms()) {
            Ok(assignment) => assignment,
            Err(why) => {
                return Answer::refused(match why {
                    TokenRefusal::Malformed => "malformed",
                    TokenRefusal::BadMac => "bad_mac",
                    TokenRefusal::UnknownVersion => "unknown_version",
                    TokenRefusal::ClaimExpired => "claim_expired",
                });
            }
        };
        if assignment.attempt != of.call.attempt || assignment.boot != of.call.boot {
            return Answer::refused("malformed");
        }
        self.answered(move |tx| {
            let lease_until = tx.now().0 + LEASE_MS;
            match of.live(tx, true) {
                Ok(live) => {
                    // From here it is its runner's, for as long as it renews.
                    if live.attempt.runner.is_none() {
                        rows::claim(&live.home, of.run, &of.call.runner, lease_until)?;
                        let runs = rows::Told::State("running", None);
                        rows::tell(&live.rows, of.run, &runs)?;
                        live.home.signal(RUN_EVENTS);
                    }
                    Ok(Answer::Ok(object([])))
                }
                // Another runner holds the claim.
                Err(Gone::Lost) if of.claimed_by_another(tx)? => Ok(Answer::refused("replayed")),
                Err(gone) => Err(gone.into()),
            }
        })
        .await
    }

    /// The attempts a runner still holds: its own until its lease's new
    /// end, and any other lost.
    fn renew(tx: &WriteTx<'_>, of: &Of, attempts: &[String]) -> Step<Answer> {
        let live = of.live(tx, false)?;
        // The attempt is its runner's for one lease more from now.
        rows::renew(&live.home, of.run, tx.now().0 + LEASE_MS)?;
        let lease = object([("lease_until", (now_ms() + LEASE_MS).into())]);
        let held = attempts.iter().map(|attempt| {
            let answer = if *attempt == of.call.attempt.attempt {
                lease.clone()
            } else {
                LOST.into()
            };
            (attempt.clone(), answer)
        });
        Ok(Answer::Ok(Value::Object(held.collect())))
    }

    /// The bytes of the reagent the run was admitted with. They are read once
    /// the attempt was found to be its runner's, outside its transaction.
    async fn fetch_artifact(&self, of: Of, digest: Digest) -> Answer {
        let entries = of.compendium.entries();
        let named = self.step(move |tx| Ok(of.live(tx, false)?.runnable(&of)?.artifact));
        match named.await {
            Ok(artifact) if artifact.digest != digest => Answer::refused("not_found"),
            Ok(artifact) => match entries.artifact(&artifact).await {
                Ok(bytes) => Answer::Ok(b64::encode(&bytes).as_str().into()),
                Err(_) => Answer::refused("unavailable"),
            },
            Err(answer) => answer,
        }
    }

    /// Ends the run as its attempt closed. The same close posted again,
    /// when its answer was lost on the way, is answered as it was.
    ///
    /// Of an attempt that was shown a credential, what it returned or failed
    /// with and what it said last pass the teller's mask first, outside any
    /// transaction: where the mask cannot be had, nothing of them is kept, and
    /// the run ends saying so.
    async fn close(&self, of: Of, posted: Digest, end: End, uncertain: Vec<Uncertain>) -> Answer {
        // As it is kept of an attempt that holds no credential.
        let as_kept = match &end {
            End::Failed { error, abandoned } => End::Failed {
                error: legible(error),
                abandoned: *abandoned,
            },
            end => end.clone(),
        };
        let (at, first) = (of.clone(), as_kept.clone());
        let holder = self.step(move |tx| {
            if let Some(answer) = at.closed_as(&tx.home(), posted, &first)? {
                return super::answered(answer);
            }
            Ok(at.live(tx, false)?.holder)
        });
        let holder = match holder.await {
            Ok(holder) => holder,
            Err(answer) => return answer,
        };
        let masked = if holder {
            self.last_said(&of, end.clone()).await
        } else {
            Some((Vec::new(), as_kept.clone()))
        };
        self.answered(move |tx| {
            if let Some(answer) = of.closed_as(&tx.home(), posted, &as_kept)? {
                return Ok(answer);
            }
            let live = of.live(tx, false)?;
            // Shown one since it was looked at: its runner is still at work,
            // and has not closed it.
            if live.holder != holder {
                return Ok(Answer::refused(LOST));
            }
            let (said, end, unmasked) = match masked {
                Some((said, end)) => (said, end, false),
                None => (Vec::new(), end, true),
            };
            // Its tree said more than it may, and has ended with that.
            if !write(&live, said)? {
                return Ok(Answer::refused(ENDED));
            }
            let most = live.run.most_output.ok_or(rows::CORRUPT)?;
            let (ended, answer) = match &end {
                End::Completed { .. } if unmasked => {
                    (RunEnd::Failed(UNMASKED), CloseAnswer::Unmasked)
                }
                End::Completed { output } if json::write(output).len() as u64 > most => {
                    (RunEnd::Failed(TOO_LARGE), CloseAnswer::TooLarge)
                }
                End::Completed { output } => {
                    (RunEnd::Completed(output.clone()), CloseAnswer::Posted)
                }
                // It was stopped, and what it did by then is not known.
                End::Failed {
                    abandoned: true, ..
                } => (RunEnd::Uncertain, CloseAnswer::Posted),
                End::Failed { error, .. } if unmasked => {
                    (RunEnd::Failed(failed(error)), CloseAnswer::Posted)
                }
                End::Failed { error, .. } => {
                    (RunEnd::Failed(failed_saying(error)), CloseAnswer::Posted)
                }
                End::Refused { reason } => (RunEnd::Failed((*reason).into()), CloseAnswer::Posted),
            };
            let answer = match answer {
                CloseAnswer::Posted if holder => CloseAnswer::Masked,
                answer => answer,
            };
            // What its runner could not vouch for stays beside what it
            // returned, with what the home could not vouch for itself.
            for post in uncertain {
                let post = UncertainPost {
                    op: post.op,
                    key: post.key,
                };
                rows::posted(&live.rows, of.run, &post, Known::Unknown)?;
            }
            passes_on(&live)?;
            let answered = match &ended {
                RunEnd::Completed(returned) => live.case_of(&of, returned)?,
                _ => None,
            };
            let how = Ending {
                closed: match &end {
                    End::Completed { .. } => Closed::Complete,
                    End::Failed { .. } | End::Refused { .. } => Closed::Fail,
                },
                kill: false,
                answered,
            };
            settle(&live.rows, of.run, &ended, how)?;
            rows::close(&live.home, of.run, posted, answer)?;
            Ok(match answer {
                // Why it failed is its own words, which could not be masked.
                CloseAnswer::Masked if unmasked => Answer::Ok(GUEST_FAILED.message.as_ref().into()),
                answer => closed_answer(&end, answer),
            })
        })
        .await
    }

    /// What a worker service reports of its runners.
    pub(crate) async fn host_report(
        &self,
        locus: &Arc<LocusClient>,
        callback: Callback,
        args: &Members,
    ) -> Result<(), &'static str> {
        if callback != Callback::RunnerExited {
            // What its runners did is the operator's to read, and nobody
            // here keeps it. One that is none of the events there are is
            // refused with its whole batch.
            return read_report_events(args).map(drop).ok_or("malformed");
        }
        let exited = read_runner_exited(args).ok_or(LOST)?;
        let why = why_gone(&exited);
        let (store, sanctum) = (self.sanctum.store().clone(), self.sanctum.clone());
        let (loci, locus) = (self.loci.clone(), locus.clone());
        let ended = self.write(move |tx| {
            // The opening it reports to is the one that answers, as this
            // transaction finds it.
            if exited.member != store.activation().to_string() {
                return Ok(Err(LOST));
            }
            let (home, rows) = (store.home(), tx.home::<OpusTables>());
            let attempts = exited.attempts.iter();
            for (run, fence) in attempts.filter_map(|attempt| read_attempt_id(home, attempt)) {
                // The runner that held it, or any while none had claimed it.
                let its = rows::live(&rows, run)?.is_some_and(|live| {
                    let runner = live.runner.as_ref();
                    loci.has_runs(&locus, live.athanor)
                        && live.generation.get() == fence
                        && runner.is_none_or(|runner| *runner == exited.runner)
                });
                if its {
                    let end = RunEnd::Failed(why.clone());
                    settle_anywhere(&sanctum, tx, run, &end, Ending::GONE)?;
                }
            }
            Ok(Ok(()))
        });
        ended.await.map_err(|_| "unavailable")?
    }
}

/// Why a run failed whose runner is gone, as its worker service reports it. A
/// runner the keeper refused never ran it: that is what a start refused at once
/// is told.
fn why_gone(exited: &RunnerExited) -> Refusal {
    match (exited.refusal, exited.memory) {
        (Some(_), _) => REFUSED_BY_LOCUS,
        (None, Some(MemoryEnd::Cap)) => RUN_TOO_LARGE,
        (None, Some(MemoryEnd::Machine)) => MEMORY_RAN_OUT,
        (None, Some(MemoryEnd::Either)) => MEMORY_LIMIT_MET,
        (None, None) => RUNNER_EXITED,
    }
}

/// Whatever a run drew on, the run that asked for it draws on from here: what
/// it returned, and why it failed, are its runner's to hand to the one that
/// waits for it, and that runner does so only once this close is answered.
/// So it is so before the parent sees a word of it.
fn passes_on(live: &Live<'_, '_>) -> Result<(), StoreError> {
    let Some(parent) = live.run.parent else {
        return Ok(());
    };
    if let Some(parent) = rows::run(&live.rows, parent)? {
        rows::reads(&live.rows, &parent, &live.run.read_scopes)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_reagent_is_run_only_if_its_bytes_fit_the_answer_that_carries_them() {
        // The larger of the two shipped.
        assert!(deliverable(775_824));
        // Sealed base64 of base64: nine bytes carried for every sixteen.
        let most = (0..MAX_ANSWER_BYTES)
            .rev()
            .find(|bytes| deliverable(*bytes));
        let most = most.unwrap();
        assert!((2_900_000..3_000_000).contains(&most), "{most}");
        assert!(!deliverable(most + 3));
        assert!(!deliverable(16 * 1024 * 1024));
    }
}
