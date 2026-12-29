// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Going on with a program whose virtual machine may have slept meanwhile.
//!
//! Where a person's programs run in a virtual machine, the Locus says of it
//! which disk it has, the last checkpoint that was made with that, and whether
//! that checkpoint is of the very machine that runs
//! (`prima::locus::attested`). What it said as a session began is remembered with
//! the session, and what it said last of the athanor's disk is written down
//! (`opus_disks`).
//!
//! A program that waits for its next work may sleep with its machine. So may one
//! whose service this home lost sight of for a while. Before either is given
//! anything, its process is asked for again: the service answers once its machine
//! runs, with the Locus's word for what that is. It is gone on with only if the
//! word is the Locus's own, for this opening, and says that the machine went on
//! from where it was: the same disk, no earlier a checkpoint than any heard of,
//! and a later one only of that same machine. Anything else is another machine,
//! or an earlier one, however alike it looks, and ends the session: its program
//! begins anew with whatever its disk has now.
//!
//! A machine sleeps while its service and its keeper go on. When either starts
//! again, every session with it is over as before, and nothing here has it back.

use std::cmp::Ordering;
use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Arc, Mutex};

use arca::Lane;
use prima::locus::attested::{Of, Vm, statement};
use prima::teller::SessionOwner;
use prima::{Refusal, RunId, b64};

use super::held::{Asked, Live, Owner, lock};
use super::sessions::over;
use super::{NO_SESSION, UNANSWERED};
use crate::Opus;
use crate::core::session::Over;
use crate::loci::rows;
use crate::locus::backends::answer::Attested;
use crate::locus::backends::client::{Backends, Controller, Undone};
use crate::locus::backends::message::Open;
use crate::locus::backends::{MAX_STATUS_OWNERS, OwnerVersion};
use crate::tables::OpusTables;

/// What was last said of the machine a session runs in.
struct Last {
    /// None for one that runs in none, which never sleeps.
    vm: Option<Vm>,
    /// Whether its process is to be found again before it is given anything.
    is_unsure: bool,
}

/// That of each session that goes on.
#[derive(Default)]
pub(super) struct Resumes {
    all: Mutex<BTreeMap<RunId, Last>>,
    /// The starts of a service that was asked something and not heard since.
    unheard: Mutex<BTreeSet<String>>,
}

impl Resumes {
    fn has(&self, id: RunId, vm: Option<Vm>) {
        let last = Last {
            vm,
            is_unsure: false,
        };
        lock(&self.all).insert(id, last);
    }

    fn vm(&self, id: RunId) -> Option<Vm> {
        lock(&self.all).get(&id)?.vm.clone()
    }

    fn is_unsure(&self, id: RunId) -> bool {
        lock(&self.all).get(&id).is_some_and(|last| last.is_unsure)
    }

    fn doubts(&self, id: RunId) {
        if let Some(last) = lock(&self.all).get_mut(&id) {
            last.is_unsure = last.vm.is_some();
        }
    }

    /// The session `id` ended.
    pub(super) fn forgets(&self, id: RunId) {
        lock(&self.all).remove(&id);
    }
}

/// Whether the machine that is `now` is the one that was `last`, gone on.
fn is_the_same(last: &Vm, now: &Vm) -> bool {
    last.disk == now.disk
        && match now.checkpoint.cmp(&last.checkpoint) {
            Ordering::Less => false,
            // It did not sleep. One that booted since is said to be another
            // than one that had gone on from that checkpoint.
            Ordering::Equal => now.resumed == last.resumed,
            Ordering::Greater => now.resumed,
        }
}

impl Opus {
    /// The session's process as it is spoken to, once it is known to be where it
    /// was left.
    pub(super) async fn runs_as(&self, live: &Live) -> Result<(String, SessionOwner), Refusal> {
        let named = self.process(live).await?;
        let asked = live.asked().ok_or(NO_SESSION)?;
        if self.held.resumes.is_unsure(live.id) {
            self.finds_again(live, &named, &asked).await?;
        }
        Ok((named, asked.owner.of.clone()))
    }

    /// Tells the service whether the program of `live` waits for its next work.
    /// From when it is told that it does the program may sleep. False where it was
    /// not told.
    pub(super) async fn says_it_waits(&self, live: &Live, waits: bool) -> bool {
        let Ok(named) = self.process(live).await else {
            return false;
        };
        let (Some(asked), Ok(locus)) = (live.asked(), self.loci.programs_now(live.athanor)) else {
            return false;
        };
        let Ok(backends) = locus.backends() else {
            return false;
        };
        let told = backends.send(&asked.owner.of, &named, Vec::new(), waits);
        if waits {
            self.held.resumes.doubts(live.id);
        }
        let is_told = told.await.is_ok();
        // Whatever is passed on to it meanwhile may have found it again before
        // the service knew that it waits.
        if waits {
            self.held.resumes.doubts(live.id);
        }
        is_told
    }

    /// The process of `live` was started and runs in what `said` says. What an
    /// athanor's disk is said to be is so from here on.
    pub(super) async fn begins_in(
        &self,
        live: &Live,
        of: &SessionOwner,
        said: Option<Attested>,
    ) -> Result<(), Refusal> {
        let vm = match said {
            None => None,
            Some(said) if !self.is_vouched(of, &said) => {
                self.ends(live, Over::UNATTESTED).await;
                return Err(over(live.over()));
            }
            Some(said) => {
                let (athanor, vm) = (live.athanor, said.vm.clone());
                let written = self.sanctum.store().write(Lane::Control, move |tx| {
                    rows::begins_with(&tx.home::<OpusTables>(), athanor, &vm)
                });
                written.await?;
                Some(said.vm)
            }
        };
        self.held.resumes.has(live.id, vm);
        Ok(())
    }

    /// Asks for the process of `live` again, which the service calls `named`, and
    /// ends the session unless it is there as it was. Where nobody can say, it
    /// goes on and nothing is given it: it is asked for again the next time.
    async fn finds_again(&self, live: &Live, named: &str, asked: &Asked) -> Result<(), Refusal> {
        let locus = self.loci.programs_now(live.athanor)?;
        let of = &asked.owner.of;
        let open = Open {
            process: asked.process.clone(),
            argv: live.argv.clone(),
            size: live.size,
            packs: *lock(&live.packs),
        };
        let opened = match locus.backends()?.open(of, open).await {
            Ok(opened) => opened,
            Err(Undone::Lost) => return Err(UNANSWERED),
            Err(undone) => return Err(self.meets(live, undone).await),
        };
        let is_it = opened.resumed && opened.session == named;
        if is_it && self.went_on(live, of, opened.vm).await? {
            return Ok(());
        }
        self.ends(live, Over::UNATTESTED).await;
        Err(over(live.over()))
    }

    /// Whether what `said` says is the machine `live` was in, gone on. It is
    /// written down then.
    async fn went_on(
        &self,
        live: &Live,
        of: &SessionOwner,
        said: Option<Attested>,
    ) -> Result<bool, Refusal> {
        let (Some(last), Some(said)) = (self.held.resumes.vm(live.id), said) else {
            return Ok(false);
        };
        if !self.is_vouched(of, &said) || !is_the_same(&last, &said.vm) {
            return Ok(false);
        }
        let (athanor, vm) = (live.athanor, said.vm.clone());
        let written = self.sanctum.store().write(Lane::Control, move |tx| {
            rows::goes_on_with(&tx.home::<OpusTables>(), athanor, &vm)
        });
        // Another session may have heard of a later checkpoint than this says.
        let went_on = written.await?;
        if went_on {
            self.held.resumes.has(live.id, Some(said.vm));
        }
        Ok(went_on)
    }

    /// Whether `said` is the word of the Locus that greeted the home, for this
    /// athanor and this opening.
    fn is_vouched(&self, of: &SessionOwner, said: &Attested) -> bool {
        let Ok(locus) = self.loci.programs_now(of.athanor) else {
            return false;
        };
        let (greeting, athanor) = (locus.greeting(), of.athanor.to_string());
        let Some(greeting) = greeting.get().filter(|it| it.boot == of.boot) else {
            return false;
        };
        let service = greeting.recipient.service.as_str();
        let of = Of {
            home: self.sanctum.store().home(),
            athanor: &athanor,
            service,
            boot: &of.boot,
            generation: of.generation,
        };
        let (Ok(statement), Some(signature)) =
            (statement(&said.vm, of), b64::decode_url(&said.signature))
        else {
            return false;
        };
        let endpoint = locus.endpoint();
        endpoint.is_ok_and(|its| its.dial.vouches(service, &statement, &signature))
    }

    /// The service at its start `boot` was not heard, and runs `owners`. What it
    /// has of them may be another by when it is.
    pub(super) fn lost_sight(&self, boot: &str, owners: &[Arc<Owner>]) {
        lock(&self.held.resumes.unheard).insert(boot.to_owned());
        for live in owners.iter().flat_map(|owner| self.held.of_owner(owner)) {
            self.held.resumes.doubts(live.id);
        }
    }

    /// The service at its start `by` names is heard. Where it was not for a while
    /// it is asked what each machine of `owners` is, and a session is over whose
    /// machine is another. Of one that sleeps nothing is said: it is found again
    /// before it is given anything.
    pub(super) async fn sees_again(
        &self,
        backends: &Backends,
        by: &Controller,
        owners: &[Arc<Owner>],
    ) {
        if !lock(&self.held.resumes.unheard).remove(&by.boot) {
            return;
        }
        for owners in owners.chunks(MAX_STATUS_OWNERS) {
            let named = owners.iter().map(|it| OwnerVersion::from(&it.of).owner);
            // Those of whom nothing is heard are unsure still.
            let reports = backends.status(by, named.collect()).await;
            for report in reports.unwrap_or_default() {
                let Some(said) = report.vm else {
                    continue;
                };
                let mut its = owners.iter();
                let Some(owner) = its.find(|it| OwnerVersion::from(&it.of) == report.of) else {
                    continue;
                };
                let is_in_one = |live: &Arc<Live>| self.held.resumes.vm(live.id).is_some();
                for live in self.held.of_owner(owner).into_iter().filter(is_in_one) {
                    let went_on = self.went_on(&live, &owner.of, Some(said.clone()));
                    if went_on.await == Ok(false) {
                        self.ends(&live, Over::UNATTESTED).await;
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use prima::locus::attested::Incarnation;

    use super::*;

    fn vm(disk: char, checkpoint: u64, resumed: bool) -> Vm {
        Vm {
            disk: Incarnation::read(&disk.to_string().repeat(32)).unwrap(),
            checkpoint,
            resumed,
        }
    }

    #[test]
    fn a_machine_is_the_same_only_where_it_went_on() {
        for (last, now, is_it, why) in [
            (
                vm('a', 0, false),
                vm('a', 0, false),
                true,
                "it did not sleep",
            ),
            (vm('a', 0, false), vm('a', 1, true), true, "it slept once"),
            (
                vm('a', 1, true),
                vm('a', 1, true),
                true,
                "it did not sleep again",
            ),
            (
                vm('a', 1, true),
                vm('a', 4, true),
                true,
                "it slept more than once",
            ),
            (
                vm('a', 3, false),
                vm('a', 3, false),
                true,
                "it booted after a checkpoint of another",
            ),
            (
                vm('a', 1, true),
                vm('a', 1, false),
                false,
                "it booted since",
            ),
            (
                vm('a', 1, false),
                vm('a', 1, true),
                false,
                "one of before has come back",
            ),
            (
                vm('a', 1, true),
                vm('a', 2, false),
                false,
                "another slept and it booted since",
            ),
            (vm('a', 2, true), vm('a', 1, true), false, "it went back"),
            (
                vm('a', 1, true),
                vm('b', 1, true),
                false,
                "it has another disk",
            ),
            (
                vm('a', 1, true),
                vm('b', 2, true),
                false,
                "another disk went on",
            ),
        ] {
            assert_eq!(is_the_same(&last, &now), is_it, "{why}");
        }
    }
}
