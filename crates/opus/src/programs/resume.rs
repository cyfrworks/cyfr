// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Going on with a program whose virtual machine may have slept meanwhile.
//!
//! Where a person's programs run in a virtual machine, the Locus says of it
//! which disk it has, the last checkpoint that was made with that, and which
//! machine it is (`prima::locus::attested`). What it said as a session began is
//! remembered with the session, and what it said last of the athanor's disk is
//! written down (`opus_disks`).
//!
//! A program that waits for its next work may sleep with its machine. So may one
//! whose service this home lost sight of for a while. Before either is given
//! anything, its process is asked for again: the service answers once its machine
//! runs, with the Locus's word for what that is. It is gone on with only if the
//! word is the Locus's own, for this very question, and says that the machine is
//! the one it was: the same disk, the same machine, and no earlier a checkpoint
//! than any heard of. Anything else is another machine, or an earlier one, however
//! alike it looks, and ends the session: its program begins anew with whatever its
//! disk has now. Whatever else is heard of a machine meanwhile may end a session,
//! and never spares it that question.
//!
//! Where a person's programs are known to run in one, the word may not be missing:
//! nothing is given to a process of which none came.
//!
//! A machine sleeps while its service and its keeper go on. When either starts
//! again, every session with it is over as before, and nothing here has it back.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Arc, Mutex};

use arca::Lane;
use prima::locus::attested::{DrawnId, Of, Vm, statement};
use prima::teller::SessionOwner;
use prima::{AthanorId, Refusal, RunId, b64};

use super::controller::Start;
use super::held::{Asked, Live, Owner, lock};
use super::sessions::over;
use super::{NO_SESSION, UNANSWERED};
use crate::Opus;
use crate::core::session::Over;
use crate::loci::{At, rows};
use crate::locus::backends::answer::{Attested, Opened, Written};
use crate::locus::backends::client::{Asked as Answer, Backends, Undone};
use crate::locus::backends::message::{Open, Size};
use crate::locus::backends::{Code, MAX_STATUS_OWNERS, OwnerVersion};
use crate::locus::random;
use crate::ops::program::Way;
use crate::tables::OpusTables;

/// What was last heard of what a session runs in.
enum Last {
    /// The machine, and whether its process is to be found again before it is
    /// given anything.
    In { vm: Vm, is_unsure: bool },
    /// None, which never sleeps.
    InNone,
    /// Nothing, since its process had ended by then. Only a terminal's is read on.
    Ended,
}

/// That of each session that goes on.
#[derive(Default)]
pub(super) struct Resumes {
    all: Mutex<BTreeMap<RunId, Last>>,
    /// The starts of a service that was asked something and not heard since, and
    /// how often each was not.
    unheard: Mutex<BTreeMap<Start, u64>>,
    /// The athanors whose programs run in a machine at a start of a service: all of
    /// them do, for as long as that start lasts.
    in_one: Mutex<BTreeSet<(String, AthanorId)>>,
}

impl Resumes {
    fn is(&self, id: RunId, last: Last) {
        lock(&self.all).insert(id, last);
    }

    fn vm(&self, id: RunId) -> Option<Vm> {
        match lock(&self.all).get(&id)? {
            Last::In { vm, .. } => Some(vm.clone()),
            Last::InNone | Last::Ended => None,
        }
    }

    fn is_unsure(&self, id: RunId) -> bool {
        let all = lock(&self.all);
        matches!(
            all.get(&id),
            Some(Last::In {
                is_unsure: true,
                ..
            })
        )
    }

    pub(super) fn has_ended(&self, id: RunId) -> bool {
        matches!(lock(&self.all).get(&id), Some(Last::Ended))
    }

    fn doubts(&self, id: RunId) {
        if let Some(Last::In { is_unsure, .. }) = lock(&self.all).get_mut(&id) {
            *is_unsure = true;
        }
    }

    /// The machine of the session `id` is as `now` says, unless something later was
    /// heard of it. It is as unsure as it was whether its process is found there.
    fn hears(&self, id: RunId, now: Vm) {
        if let Some(Last::In { vm, .. }) = lock(&self.all).get_mut(&id)
            && now.checkpoint > vm.checkpoint
        {
            *vm = now;
        }
    }

    /// The session `id` ended.
    pub(super) fn forgets(&self, id: RunId) {
        lock(&self.all).remove(&id);
    }

    /// The start `start` of a service is there no more, which has the programs of
    /// each athanor that `is_its`.
    pub(super) fn restarted(&self, start: &Start, is_its: impl Fn(AthanorId) -> bool) {
        lock(&self.unheard).remove(start);
        lock(&self.in_one).retain(|(boot, athanor)| *boot != start.boot || !is_its(*athanor));
    }
}

/// Whether `now` is said of the machine that was `last`.
fn is_that_one(last: &Vm, now: &Vm) -> bool {
    last.id == now.id && last.disk == now.disk
}

/// Whether the machine that is `now` is the one that was `last`, gone on.
fn is_the_same(last: &Vm, now: &Vm) -> bool {
    is_that_one(last, now) && now.checkpoint >= last.checkpoint
}

/// The process of a session, for whoever gives it something once.
pub(super) struct Reached {
    locus: At,
    named: String,
    of: SessionOwner,
    /// Whether its service said that it had ended before anything was said of its
    /// machine. Nothing is given to it, and it is as one that ended is: whoever
    /// reads on finds how.
    has_ended: bool,
}

impl Reached {
    fn backends(&self) -> Result<&Backends, Undone> {
        let backends = self.locus.backends();
        backends.map_err(|_| Undone::Refused(Code::Unavailable.into()))
    }

    pub(super) async fn send(&self, lines: Vec<String>, rests: bool) -> Answer<Written> {
        if self.has_ended {
            return Ok(Written::Ended(None));
        }
        let backends = self.backends()?;
        backends.send(&self.of, &self.named, lines, rests).await
    }

    pub(super) async fn input(&self, bytes: Vec<u8>) -> Answer<Written> {
        if self.has_ended {
            return Ok(Written::Ended(None));
        }
        self.backends()?.input(&self.of, &self.named, bytes).await
    }

    pub(super) async fn resize(&self, size: Size) -> Answer<Written> {
        if self.has_ended {
            return Ok(Written::Ended(None));
        }
        self.backends()?.resize(&self.of, &self.named, size).await
    }
}

/// What is asked about a machine is asked for by this, and once.
pub(super) fn nonce() -> Result<DrawnId, Refusal> {
    random().map(DrawnId::of)
}

impl Opus {
    /// The session's process as it is given something, once it is known to be
    /// where it was left.
    pub(super) async fn gives_to(&self, live: &Live) -> Result<Reached, Refusal> {
        let named = self.process(live).await?;
        let asked = live.asked().ok_or(NO_SESSION)?;
        if self.held.resumes.is_unsure(live.id) {
            self.finds_again(live, &named, &asked).await?;
        }
        Ok(Reached {
            locus: self.programs_of(live.athanor).await?,
            named,
            of: asked.owner.of.clone(),
            has_ended: self.held.resumes.has_ended(live.id),
        })
    }

    /// Tells the service whether the program of `live` waits for its next work.
    /// From when it is told that it does the program may sleep. False where it was
    /// not told.
    pub(super) async fn says_it_waits(&self, live: &Live, waits: bool) -> bool {
        let Ok(named) = self.process(live).await else {
            return false;
        };
        let (Some(asked), Ok(locus)) = (live.asked(), self.programs_of(live.athanor).await) else {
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

    /// The process of `live` was started, and runs in what `opened` says, which
    /// was asked for by `nonce`. What an athanor's disk is said to be is so from
    /// here on.
    pub(super) async fn begins_in(
        &self,
        live: &Live,
        of: &SessionOwner,
        opened: Opened,
        nonce: &DrawnId,
    ) -> Result<(), Refusal> {
        let resumes = &self.held.resumes;
        let said = match opened.vm {
            Some(said) => said,
            // What a command printed before it ended is there to be shown at its
            // terminal, and is asked for no longer than it can be there.
            None if opened.is_over && live.way == Way::Terminal => {
                resumes.is(live.id, Last::Ended);
                return Ok(());
            }
            None if self.is_in_one(of) => return Err(self.is_unattested(live).await),
            // Nothing is heard of what was to be spoken with either: whatever it
            // says after its end is nobody's word.
            None if opened.is_over => {
                self.ends(live, Over::exited(None)).await;
                return Err(over(live.over()));
            }
            None => {
                resumes.is(live.id, Last::InNone);
                return Ok(());
            }
        };
        if !self.is_vouched(of, &said, nonce) {
            return Err(self.is_unattested(live).await);
        }
        let (loci, athanor, vm) = (self.loci.clone(), live.athanor, said.vm.clone());
        let written = self.sanctum.store().write(Lane::Control, move |tx| {
            // An erasure says so as it commits, before this is let write.
            if loci.is_erased(athanor) {
                return Ok(false);
            }
            Ok::<_, Refusal>(rows::begins_with(&tx.home::<OpusTables>(), athanor, &vm)?)
        });
        // It may be an earlier disk than any session had.
        if !written.await? {
            return Err(self.is_unattested(live).await);
        }
        lock(&resumes.in_one).insert((of.boot.clone(), athanor));
        let last = Last::In {
            vm: said.vm,
            is_unsure: false,
        };
        resumes.is(live.id, last);
        Ok(())
    }

    /// Whether every program of `of`'s athanor runs in a machine there, so that
    /// one of which nothing is said is not to be gone on with.
    fn is_in_one(&self, of: &SessionOwner) -> bool {
        let there = (of.boot.clone(), of.athanor);
        self.loci.is_placed(of.athanor) || lock(&self.held.resumes.in_one).contains(&there)
    }

    /// Ends the session, whose machine nobody vouches for, and answers so.
    async fn is_unattested(&self, live: &Live) -> Refusal {
        self.ends(live, Over::UNATTESTED).await;
        over(live.over())
    }

    /// Asks for the process of `live` again, which the service calls `named`, and
    /// ends the session unless it is there as it was. Where nobody can say, it
    /// goes on and nothing is given it: it is asked for again the next time.
    async fn finds_again(&self, live: &Live, named: &str, asked: &Asked) -> Result<(), Refusal> {
        let locus = self.programs_of(live.athanor).await?;
        let (of, nonce) = (&asked.owner.of, nonce()?);
        let open = Open {
            process: asked.process.clone(),
            argv: live.argv.clone(),
            size: live.size,
            packs: lock(&live.packs).as_ref().map(|given| given.name),
            apart: live.apart,
            nonce: nonce.clone(),
        };
        let opened = match locus.backends()?.open(of, open).await {
            Ok(opened) => opened,
            Err(Undone::Lost) => return Err(UNANSWERED),
            Err(undone) => return Err(self.meets(live, undone).await),
        };
        let resumes = &self.held.resumes;
        let is_it = opened.resumed && opened.session == named;
        let last = resumes.vm(live.id);
        if let (true, Some(last), Some(said)) = (is_it, last, opened.vm)
            && self.is_vouched(of, &said, &nonce)
            && is_the_same(&last, &said.vm)
            && self.goes_on_with(live.athanor, &said.vm).await?
        {
            let vm = said.vm;
            let is_unsure = false;
            resumes.is(live.id, Last::In { vm, is_unsure });
            return Ok(());
        }
        Err(self.is_unattested(live).await)
    }

    /// Writes down that the disk of `athanor` is as `vm` says. False where another
    /// session heard of a later checkpoint than this says.
    async fn goes_on_with(&self, athanor: AthanorId, vm: &Vm) -> Result<bool, Refusal> {
        let vm = vm.clone();
        let written = self.sanctum.store().write(Lane::Control, move |tx| {
            Ok::<_, Refusal>(rows::goes_on_with(&tx.home::<OpusTables>(), athanor, &vm)?)
        });
        written.await
    }

    /// Whether `said` is the word of the Locus that greeted the home, for this
    /// athanor, this opening and what was asked by `nonce`.
    fn is_vouched(&self, of: &SessionOwner, said: &Attested, nonce: &DrawnId) -> bool {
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
            nonce,
        };
        let (Ok(statement), Some(signature)) =
            (statement(&said.vm, of), b64::decode_url(&said.signature))
        else {
            return false;
        };
        let endpoint = locus.endpoint();
        endpoint.is_ok_and(|its| its.dial.vouches(service, &statement, &signature))
    }

    /// The service at its start `start` was not heard, and runs `owners`. What it
    /// has of them may be another by when it is.
    pub(super) fn lost_sight(&self, start: &Start, owners: &[Arc<Owner>]) {
        *lock(&self.held.resumes.unheard)
            .entry(start.clone())
            .or_default() += 1;
        for live in owners.iter().flat_map(|owner| self.held.of_owner(owner)) {
            self.held.resumes.doubts(live.id);
        }
    }

    /// The service at its start `start`, which runs `owners`, is heard. Where it was
    /// not for a while it is asked what each machine of theirs is, until it says,
    /// and a session is over whose machine is another. That spares none of the
    /// others being found again before it is given anything: a machine that runs
    /// now may sleep before then, and nothing is said of whose process is in it. Of
    /// one that sleeps nothing is said. Where the service is out of sight once more
    /// before it has said all, it is asked again.
    pub(super) async fn sees_again(&self, start: Start, owners: Vec<Arc<Owner>>) {
        let unheard = lock(&self.held.resumes.unheard).get(&start).copied();
        let (Some(times), Some(first)) = (unheard, owners.first()) else {
            return;
        };
        let Ok(locus) = self.programs_of(first.of.athanor).await else {
            return;
        };
        let Ok(backends) = locus.backends() else {
            return;
        };
        let by = self.controller(&start.boot);
        for owners in owners.chunks(MAX_STATUS_OWNERS) {
            let Ok(nonce) = nonce() else {
                return;
            };
            let named = owners.iter().map(|it| OwnerVersion::from(&it.of).owner);
            let reports = backends.status(&by, named.collect(), nonce.clone()).await;
            let Ok(reports) = reports else {
                return;
            };
            for report in reports {
                let Some(said) = report.vm else {
                    continue;
                };
                let mut its = owners.iter();
                let Some(owner) = its.find(|it| OwnerVersion::from(&it.of) == report.of) else {
                    continue;
                };
                self.sees(owner, &said, &nonce).await;
            }
        }
        lock(&self.held.resumes.unheard).retain(|of, now| *of != start || *now != times);
    }

    /// What `said` says of the machine of `owner`'s sessions.
    async fn sees(&self, owner: &Arc<Owner>, said: &Attested, nonce: &DrawnId) {
        let is_vouched = self.is_vouched(&owner.of, said, nonce);
        for live in self.held.of_owner(owner) {
            let Some(last) = self.held.resumes.vm(live.id) else {
                continue;
            };
            if !is_vouched || !is_that_one(&last, &said.vm) {
                self.is_unattested(&live).await;
                continue;
            }
            // One that says less than was heard since it was asked is late.
            if is_the_same(&last, &said.vm)
                && self.goes_on_with(live.athanor, &said.vm).await == Ok(true)
            {
                self.held.resumes.hears(live.id, said.vm.clone());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn vm(disk: char, checkpoint: u64, id: char) -> Vm {
        let drawn = |of: char| DrawnId::read(&of.to_string().repeat(32)).unwrap();
        Vm {
            disk: drawn(disk),
            checkpoint,
            id: drawn(id),
        }
    }

    #[test]
    fn a_machine_is_the_same_only_where_it_went_on() {
        for (last, now, is_it, why) in [
            (vm('a', 0, '1'), vm('a', 0, '1'), true, "it did not sleep"),
            (vm('a', 0, '1'), vm('a', 1, '1'), true, "it slept once"),
            (vm('a', 1, '1'), vm('a', 4, '1'), true, "it slept more"),
            (
                vm('a', 1, '1'),
                vm('a', 1, '2'),
                false,
                "it ended before it slept again, and another booted",
            ),
            (
                vm('a', 1, '1'),
                vm('a', 2, '2'),
                false,
                "another booted, and slept once",
            ),
            (vm('a', 2, '1'), vm('a', 1, '1'), false, "it went back"),
            (
                vm('a', 1, '1'),
                vm('b', 1, '1'),
                false,
                "it has another disk",
            ),
        ] {
            assert_eq!(is_the_same(&last, &now), is_it, "{why}");
        }
    }

    /// What is heard of a machine on the way changes nothing of whether its
    /// process is to be found again.
    #[test]
    fn a_session_is_sure_only_once_it_was_found() {
        let (resumes, id) = (Resumes::default(), RunId::mint(1, [1; 10]));
        let last = |is_unsure| Last::In {
            vm: vm('a', 1, '1'),
            is_unsure,
        };
        resumes.is(id, last(false));
        resumes.doubts(id);
        resumes.hears(id, vm('a', 2, '1'));
        assert!(resumes.is_unsure(id));
        assert_eq!(resumes.vm(id), Some(vm('a', 2, '1')));
        // One that comes late takes nothing back.
        resumes.hears(id, vm('a', 1, '1'));
        assert_eq!(resumes.vm(id), Some(vm('a', 2, '1')));
        resumes.is(id, last(false));
        assert!(!resumes.is_unsure(id));
    }
}
