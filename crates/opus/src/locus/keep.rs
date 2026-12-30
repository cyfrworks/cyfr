// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What keeps the home on its Locus: it dials, says which opening of which
//! home it is, and carries the stream on until that is over, and then again.

use std::collections::BTreeSet;
use std::sync::Arc;
use std::time::Duration;

use arca::Lane;
use prima::locus::stream::{
    AGAIN_AFTER_MS, ENDS_AFTER_MS, End, GREETED_WITHIN_MS, Hello, MAX_WELCOMED, Unwelcome, Welcome,
};
use prima::task::{Exit, Tasks, Token, Work};
use prima::{HomeId, Refusal, RunId};
use tokio::time::{Instant, sleep, timeout};

use super::stream::{self, Asked, Line, NotWelcomed};
use super::{At, LocusClient, LocusEndpoint, host, random, read_attempt_id};
use crate::ports::{DialedLocus, NoLocus};
use crate::rows::Claimed;
use crate::runs::{Ending, RUNNER_EXITED, RunEnd, settle_anywhere};
use crate::tables::OpusTables;
use crate::{Opus, rows};

const GREETED_WITHIN: Duration = Duration::from_millis(GREETED_WITHIN_MS);
/// How long a Locus that hears nothing of a home goes on with what it runs.
const ENDS_AFTER: Duration = Duration::from_millis(ENDS_AFTER_MS);

/// How long to wait before the next dial: something between the least and
/// `most`, so that the homes of a Locus that comes back do not all ask it at
/// once.
fn again_after(most: u64) -> Duration {
    let (least, _) = AGAIN_AFTER_MS;
    let drawn = random::<8>().map_or(0, u64::from_le_bytes);
    Duration::from_millis(least + drawn % (most.saturating_sub(least) + 1))
}

/// The attempts among `held` whose runners a Locus that names `attempts` has
/// no more. It knows of a run what it was given, and of nothing that the run
/// began itself: that is with the same runner, and goes on for as long as
/// that is there.
fn gone(home: HomeId, held: &[Claimed], attempts: &[String]) -> Vec<(RunId, u64)> {
    // One that names as many as it may may have more.
    if attempts.len() >= MAX_WELCOMED {
        return Vec::new();
    }
    let named = attempts.iter().filter_map(|it| read_attempt_id(home, it));
    let named: BTreeSet<(RunId, u64)> = named.collect();
    let of = |it: &Claimed| (it.run, it.fence.get());
    let there = held.iter().filter(|it| named.contains(&of(it)));
    let there: BTreeSet<&str> = there.map(|it| &*it.runner).collect();
    let gone = held.iter().filter(|it| !there.contains(&*it.runner));
    gone.map(of).collect()
}

/// A Locus that welcomed the home, and its connection.
struct Greeted {
    welcome: Welcome,
    dialed: DialedLocus,
}

impl Opus {
    /// Keeps the home on `locus` until `token` is cancelled, or `ended` is, and
    /// has `tasks` answer what that asks.
    pub(crate) fn keeps_on_locus(
        self: &Arc<Self>,
        locus: Arc<LocusClient>,
        ended: Token,
        tasks: Arc<dyn Tasks>,
    ) -> Work {
        let opus = self.clone();
        Box::new(move |token| {
            let (opus, locus) = (opus.clone(), locus.clone());
            let (ended, tasks) = (ended.clone(), tasks.clone());
            Box::pin(async move {
                tokio::select! {
                    () = token.cancelled() => {}
                    () = ended.cancelled() => {}
                    () = opus.dials(&locus, &tasks) => {}
                }
                locus.is(At::Nowhere);
                Exit::Done
            })
        })
    }

    /// Dials `locus` again each time its stream is over. It ends where there is
    /// none.
    async fn dials(self: &Arc<Self>, locus: &Arc<LocusClient>, tasks: &Arc<dyn Tasks>) {
        let Ok(endpoint) = locus.endpoint() else {
            return;
        };
        let (least, most) = AGAIN_AFTER_MS;
        let mut wait = least;
        // What its runners had as the stream before was over, and when that
        // was. On a node the client before this one may have left some, by a
        // secret that the home is known by no more.
        let mut held = self.held_there(locus).await.unwrap_or_default();
        let mut over = Instant::now();
        loop {
            let greeted = timeout(GREETED_WITHIN, self.arrives(endpoint)).await;
            let greeted = greeted.unwrap_or(Err(NoLocus::Silent));
            endpoint.dial.comes_to(greeted.as_ref().map(drop));
            match greeted {
                Ok(Greeted { welcome, dialed }) => {
                    let since = Instant::now();
                    let line = Line::new(End::Home);
                    locus.is(At::On {
                        line: line.clone(),
                        boot: welcome.boot.clone(),
                    });
                    let answers = |asked: Asked| {
                        let answered = host::answers(self.clone(), locus.clone(), asked);
                        tasks.effect("opus.host_call", Box::pin(answered));
                    };
                    let lost = async {
                        // What cannot be written now lapses by itself.
                        let _ = self.runs_no_more(&held, &welcome.attempts).await;
                        std::future::pending::<()>().await;
                    };
                    tokio::select! {
                        _ = line.carries(dialed.from, dialed.to, answers) => {}
                        () = lost => {}
                    }
                    locus.is(At::Dialing);
                    over = Instant::now();
                    held = self.held_there(locus).await.unwrap_or_default();
                    // One that is over as soon as it began was none.
                    if since.elapsed() > Duration::from_millis(most) {
                        wait = least;
                    }
                }
                Err(why) => {
                    if let NoLocus::Refused(Unwelcome::UnknownHome | Unwelcome::BadMac) = why {
                        locus.doubt().arises();
                    }
                    locus.is(At::Nowhere);
                    // Whether or not it is there, it has ended them by now.
                    if over.elapsed() > ENDS_AFTER {
                        let ended = self.runs_no_more(&held, &[]).await;
                        if ended.is_ok() {
                            held.clear();
                        }
                    }
                }
            }
            sleep(again_after(wait)).await;
            wait = (wait * 2).min(most);
        }
    }

    /// A connection to the home's Locus, which welcomed this opening on it.
    async fn arrives(&self, endpoint: &LocusEndpoint) -> Result<Greeted, NoLocus> {
        let mut dialed = endpoint.dial.dial().await.map_err(NoLocus::Unreached)?;
        let store = self.sanctum.store();
        let key = endpoint.root.worker_key(&endpoint.service);
        let hello = key.and_then(|key| {
            let (opening, generation) = (store.activation().to_string(), store.generation().get());
            Hello::sign(&key, store.home(), &opening, generation, &dialed.exporter)
        });
        // Its service has a name no key is made for, and nobody has one.
        let hello = hello.map_err(|_| NoLocus::Refused(Unwelcome::BadMac))?;
        let welcomed = stream::greets(hello, &mut dialed.from, &mut dialed.to).await;
        match welcomed {
            Ok(welcome) if welcome.service == endpoint.service => Ok(Greeted { welcome, dialed }),
            Err(NotWelcomed::Refused(why)) => Err(NoLocus::Refused(why)),
            Ok(_) | Err(NotWelcomed::Over(_)) => Err(NoLocus::Silent),
        }
    }

    /// The attempts of this opening that are open and that runners of `locus`
    /// have.
    async fn held_there(&self, locus: &Arc<LocusClient>) -> Result<Vec<Claimed>, Refusal> {
        let store = self.sanctum.store();
        let opening = store.activation().to_string();
        let held = store.write(Lane::Control, move |tx| {
            Ok::<_, Refusal>(rows::claimed(&tx.home::<OpusTables>(), &opening)?)
        });
        let held: Vec<Claimed> = held.await?;
        let is_there = |it: &Claimed| self.loci.has_runs(locus, it.athanor);
        Ok(held.into_iter().filter(is_there).collect())
    }

    /// Ends each of `held` whose runner is gone from the Locus, which has
    /// these `attempts` by now: nobody else is left to say so.
    async fn runs_no_more(&self, held: &[Claimed], attempts: &[String]) -> Result<(), Refusal> {
        let gone = gone(self.sanctum.store().home(), held, attempts);
        if gone.is_empty() {
            return Ok(());
        }
        let sanctum = self.sanctum.clone();
        let ended = self.sanctum.store().write(Lane::Control, move |tx| {
            for (run, fence) in gone {
                let live = rows::live(&tx.home::<OpusTables>(), run)?;
                if live.is_some_and(|live| live.generation.get() == fence && !live.ended) {
                    let end = RunEnd::Failed(RUNNER_EXITED);
                    settle_anywhere(&sanctum, tx, run, &end, Ending::GONE)?;
                }
            }
            Ok::<_, Refusal>(())
        });
        ended.await
    }
}

#[cfg(test)]
#[path = "keep/tests.rs"]
mod tests;
