// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The jobs: what is asked over one connection, and what is answered.

#[cfg(feature = "testkit")]
use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use prima::teller::{
    Answer, Binding, Control, CredentialKind, Envelope, Frame, Held, IntakeKey, Job, Sealed,
    TellerRefusal, VERSION, WireRefusal,
};
use prima::{Generation, HomeId, Mark};
use tokio::net::UnixStream;
use tokio::sync::{Semaphore, SemaphorePermit, watch};
use tokio::time::{Instant, timeout};

use crate::control::MAX_FOLLOWING;
use crate::custody::Custody;
use crate::document::Document;
use crate::envelope::NotResealed;
use crate::exchange::Refreshes;
use crate::floor::Floor;
use crate::folder::Folder;
use crate::http::Failed;
use crate::keyring::{self, Keyring};
use crate::leaving::Leave;
use crate::loci::Loci;
use crate::log::{Entry, Outcome};
use crate::policy::Policy;
use crate::request::Ready;
use crate::send::Send;
use crate::socket::Socket;
use crate::transfer::Why;
use crate::verify::Verify;
use crate::wire::{Gone, Home, Turn};
use crate::{envelope, intake, log};

/// How long a connection may take to say its job.
const JOB_WITHIN: Duration = Duration::from_secs(10);

/// How long the home may take to read the end of an answer and hang up.
const HANG_UP_WITHIN: Duration = Duration::from_secs(5);

/// The most masks and sockets at once. Each is held open for as long as
/// what it is for, so the rest of the connections there may be
/// (`process.rs`) are left to the jobs that end.
const MAX_SESSIONS: usize = 256;

/// What the first job reads from the folder. Until then no key is in
/// memory.
pub(crate) struct Warm {
    pub(crate) keyring: Keyring,
    pub(crate) floor: Floor,
}

pub(crate) struct Teller {
    pub(crate) folder: Folder,
    pub(crate) policy: Policy,
    pub(crate) loci: Loci,
    warm: Mutex<Option<Warm>>,
    sessions: Semaphore,
    pub(crate) followers: Semaphore,
    /// The last opening greeted, for the masks and sockets of those before
    /// it.
    pub(crate) served: watch::Sender<Option<Generation>>,
    pub(crate) refreshes: Refreshes,
    /// Where the connections of its jobs go as they end.
    pub(crate) leave: Leave,
    /// Where a test's upstream is (`testkit::Handed::open`).
    #[cfg(feature = "testkit")]
    pub(crate) upstream: Option<SocketAddr>,
}

/// Whether any of a job's request may have gone out, however the job ends:
/// what the other side did with it is then not known.
#[derive(Default)]
pub(crate) struct Sent(AtomicBool);

impl Sent {
    pub(crate) fn set(&self) {
        self.0.store(true, Ordering::Relaxed);
    }

    pub(crate) fn is_set(&self) -> bool {
        self.0.load(Ordering::Relaxed)
    }
}

/// Why a job ended before it was answered whole.
pub(crate) enum Ended {
    Refused(TellerRefusal),
    /// The connection to the home is over, or ends here without an answer:
    /// the home cannot be told whether its request was done.
    Cut,
    Gone(Gone),
}

impl From<TellerRefusal> for Ended {
    fn from(why: TellerRefusal) -> Self {
        Self::Refused(why)
    }
}

impl From<Failed> for Ended {
    fn from(why: Failed) -> Self {
        match why {
            Failed::Refused(why) => Self::Refused(why),
            Failed::Cut => Self::Cut,
        }
    }
}

impl From<Gone> for Ended {
    fn from(gone: Gone) -> Self {
        Self::Gone(gone)
    }
}

/// A frame that cannot be said: an answer too long for one, or a job's
/// order this file broke.
impl From<WireRefusal> for Ended {
    fn from(why: WireRefusal) -> Self {
        Self::Refused(match why {
            WireRefusal::TooLarge => TellerRefusal::TooLarge,
            _ => TellerRefusal::Internal,
        })
    }
}

impl Teller {
    pub(crate) fn new(folder: Folder, policy: Policy, loci: Loci, leave: Leave) -> Self {
        Self {
            folder,
            policy,
            loci,
            warm: Mutex::new(None),
            sessions: Semaphore::new(MAX_SESSIONS),
            followers: Semaphore::new(MAX_FOLLOWING),
            served: watch::Sender::new(None),
            refreshes: Refreshes::default(),
            leave,
            #[cfg(feature = "testkit")]
            upstream: None,
        }
    }

    /// Where a request goes, which in a test is the test's own.
    pub(crate) fn dialed(&self, ready: Ready) -> Ready {
        #[cfg(feature = "testkit")]
        let ready = Ready {
            address: self.upstream.unwrap_or(ready.address),
            ..ready
        };
        ready
    }

    /// A place among the masks and sockets that are open, until it is
    /// dropped.
    pub(crate) fn session(&self) -> Result<SemaphorePermit<'_>, TellerRefusal> {
        self.sessions.try_acquire().map_err(|_| TellerRefusal::Busy)
    }

    fn state(&self) -> MutexGuard<'_, Option<Warm>> {
        self.warm.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Whether a key was read.
    pub(crate) fn is_warm(&self) -> bool {
        self.state().is_some()
    }

    /// Does `job` with the keys, which the first one reads. A folder whose
    /// files do not read answers every job `Internal` and is changed by
    /// none.
    pub(crate) fn with_keys<T>(
        &self,
        job: impl FnOnce(&Folder, &mut Warm) -> Result<T, TellerRefusal>,
    ) -> Result<T, TellerRefusal> {
        let mut state = self.state();
        let warm = match &mut *state {
            Some(warm) => warm,
            cold => {
                let floor = Floor::load(&self.folder).map_err(|why| {
                    log::trouble("floor", &why);
                    TellerRefusal::Internal
                })?;
                let keyring = Keyring::load(&self.folder, floor.never_served()).map_err(|why| {
                    log::trouble("keyring.json", &why);
                    TellerRefusal::Internal
                })?;
                cold.insert(Warm { keyring, floor })
            }
        };
        job(&self.folder, warm)
    }

    /// All it keeps for `home`, as it is at this moment. Whatever changes the
    /// floor or the keyring has the same lock while it does, and has it in the
    /// folder before it is done. No key it reads stays in memory.
    pub(crate) fn custody(&self, home: HomeId) -> Result<Custody, Why> {
        let _unchanged = self.state();
        Custody::read(&self.folder, home)
    }

    /// The keyring, whichever opening asks: for what was done under one
    /// that was served, and is lost unless it is sealed.
    pub(crate) fn sealing<T>(
        &self,
        job: impl FnOnce(&Keyring) -> Result<T, TellerRefusal>,
    ) -> Result<T, TellerRefusal> {
        self.with_keys(|_, warm| job(&warm.keyring))
    }

    /// Whether an opening is still served.
    pub(crate) fn admits(&self, home: HomeId, generation: Generation) -> Result<(), TellerRefusal> {
        self.admitted(home, generation, |_| Ok(()))
    }

    /// Lets a job's request out, if its opening is still served.
    pub(crate) fn goes_out(
        &self,
        home: HomeId,
        generation: Generation,
        sent: &Sent,
    ) -> Result<(), TellerRefusal> {
        self.admits(home, generation)?;
        sent.set();
        Ok(())
    }

    /// Does `job`, a mask or a socket that an opening's own check let in,
    /// until it is over or a later opening is greeted.
    async fn while_served<T>(
        &self,
        generation: Generation,
        job: impl Future<Output = Result<T, Ended>>,
    ) -> Result<T, Ended> {
        let mut served = self.served.subscribe();
        // The last greeting is looked at first: one that came between the
        // job's own check and this is not missed.
        let is_over = served.wait_for(|last| last.is_some_and(|last| generation < last));
        tokio::select! {
            biased;
            _ = is_over => Err(TellerRefusal::StaleGeneration.into()),
            done = job => done,
        }
    }

    /// The credential an envelope holds, for a job of an opening that is
    /// still served.
    pub(crate) fn opened(
        &self,
        generation: Generation,
        held: &Held,
    ) -> Result<Document, TellerRefusal> {
        let secret = self.admitted(held.binding.home, generation, |keyring| {
            envelope::open(keyring, &held.binding, &held.envelope)
                .map_err(|_| TellerRefusal::BindingMismatch)
        })?;
        Document::read(held.binding.kind, &secret).ok_or(TellerRefusal::KindRefused)
    }

    /// The keyring, for a job of an opening that is still served.
    pub(crate) fn admitted<T>(
        &self,
        home: HomeId,
        generation: Generation,
        job: impl FnOnce(&Keyring) -> Result<T, TellerRefusal>,
    ) -> Result<T, TellerRefusal> {
        self.with_keys(|_, warm| {
            warm.floor.admits(home, generation)?;
            job(&warm.keyring)
        })
    }

    fn hello(
        &self,
        home: HomeId,
        opening: Option<Mark>,
    ) -> Result<(Option<Mark>, IntakeKey), TellerRefusal> {
        self.with_keys(|folder, warm| {
            let floor = match opening {
                Some(mark) => {
                    let floor = warm.floor.raise(folder, home, mark)?;
                    // Under the lock, so that no earlier one is told last.
                    self.served.send_replace(Some(mark.generation));
                    floor
                }
                None => warm.floor.probe(home)?,
            };
            // A key that could not be replaced is given out a while longer.
            if let Err(why) = warm.keyring.tend(folder, keyring::now()) {
                log::trouble("keyring.json", &why);
            }
            // A greeting alone changes the floor or the keyring, and is told of
            // though neither did.
            self.served.send_modify(|_| ());
            Ok((floor, warm.keyring.intake().public()))
        })
    }

    /// Opens what a browser sealed, under the binding the home says it was
    /// sealed for, and seals it for keeping under the same. An account is
    /// none of it: what its provider granted is sealed as it is redeemed
    /// (`exchange`). A client says whose it is, and nothing else does.
    fn seal(
        &self,
        generation: Generation,
        binding: &Binding,
        sealed: &Sealed,
    ) -> Result<Envelope, TellerRefusal> {
        self.admitted(binding.home, generation, |keyring| {
            let secret = intake::open(keyring, keyring::now(), binding, sealed)
                .map_err(|_| TellerRefusal::BindingMismatch)?;
            Document::read(binding.kind, &secret)
                .filter(Document::is_a_persons)
                .filter(|_| {
                    let is_a_client = binding.kind == CredentialKind::OauthClient;
                    binding.oauth.is_some() == is_a_client
                })
                .ok_or(TellerRefusal::KindRefused)?;
            envelope::seal(keyring, binding, &secret).map_err(|_| TellerRefusal::BindingMismatch)
        })
    }

    /// Seals an envelope again for no more than it was sealed for.
    fn rewrap(
        &self,
        generation: Generation,
        held: &Held,
        narrower: &Binding,
    ) -> Result<Envelope, TellerRefusal> {
        self.admitted(held.binding.home, generation, |keyring| {
            envelope::reseal(keyring, &held.binding, &held.envelope, narrower).map_err(|why| {
                match why {
                    NotResealed::Unopened => TellerRefusal::BindingMismatch,
                    NotResealed::Widened => TellerRefusal::BindingWidened,
                }
            })
        })
    }

    /// Does the one job `stream` brings.
    pub(crate) async fn serve(&self, stream: UnixStream) {
        let mut home = Home::new(stream);
        let first = async {
            loop {
                if let Turn::Took(frame) = home.turn().await? {
                    return Ok(frame);
                }
            }
        };
        let job = match timeout(JOB_WITHIN, first).await {
            Ok(Ok(Frame::Control(control))) => match *control {
                Control::Job(job) => job,
                // `Exchange` lets nothing before a job through.
                Control::Answer(_) | Control::Flow(_) => return,
            },
            Ok(Err(Gone::Broke(why))) => return log::broke(why),
            Ok(Ok(Frame::Data(_)) | Err(Gone::Closed)) | Err(_) => return,
        };
        let mut entry = Entry::of(&job);
        let sent = Sent::default();
        let ended = self.answer(&mut home, job, &mut entry, &sent).await;
        entry.write(match &ended {
            Ok(()) => Outcome::Done,
            Err(Ended::Refused(why)) => Outcome::Refused(*why),
            Err(Ended::Cut) => Outcome::Uncertain,
            Err(Ended::Gone(Gone::Closed)) => Outcome::HomeLeft,
            Err(Ended::Gone(Gone::Broke(why))) => Outcome::Broke(*why),
        });
        let answered = match ended {
            Ok(()) => true,
            Err(Ended::Refused(why)) => {
                let sent = sent.is_set();
                home.say(Answer::Refused { why, sent }).is_ok()
            }
            Err(Ended::Cut | Ended::Gone(_)) => false,
        };
        if answered {
            let _ = timeout(HANG_UP_WITHIN, home.finish()).await;
        }
    }

    async fn answer(
        &self,
        home: &mut Home,
        job: Job,
        entry: &mut Entry,
        sent: &Sent,
    ) -> Result<(), Ended> {
        match job {
            Job::Hello {
                home: id, opening, ..
            } => {
                let mark = opening.map(|opening| opening.mark());
                let (floor, intake) = self.hello(id, mark)?;
                home.say(Answer::Hello {
                    v: VERSION.to_owned(),
                    floor,
                    intake,
                })?;
                Ok(())
            }
            Job::Seal {
                generation,
                binding,
                sealed,
            } => {
                let envelope = self.seal(generation, &binding, &sealed)?;
                home.say(Answer::Sealed { envelope })?;
                Ok(())
            }
            Job::Rewrap {
                generation,
                binding,
                envelope,
                narrower,
            } => {
                let held = Held { binding, envelope };
                let envelope = self.rewrap(generation, &held, &narrower)?;
                home.say(Answer::Sealed { envelope })?;
                Ok(())
            }
            Job::Send {
                generation,
                binding,
                envelope,
                head,
                address,
                limits,
            } => {
                let job = Send {
                    generation,
                    held: Held { binding, envelope },
                    head,
                    address,
                    limits,
                };
                within(limits.timeout_ms, self.send(home, job, entry, sent)).await
            }
            Job::Exchange {
                generation,
                client,
                grant,
                timeout_ms,
            } => {
                let until = Instant::now() + Duration::from_millis(timeout_ms);
                let step = self.exchange(generation, &client, &grant, until, sent);
                home.say(step.await?)?;
                Ok(())
            }
            Job::Disclose {
                generation,
                values,
                to,
            } => {
                let disclosed = self.disclose(generation, &values, &to)?;
                home.say(Answer::Disclosed(disclosed))?;
                Ok(())
            }
            Job::Mask {
                generation,
                disclosed,
            } => {
                let masked = self.mask(home, generation, &disclosed, entry);
                self.while_served(generation, masked).await
            }
            Job::Verify {
                generation,
                binding,
                envelope,
                scheme,
                signature,
            } => {
                let job = Verify {
                    generation,
                    held: Held { binding, envelope },
                    scheme,
                    signature,
                };
                let valid = self.verify(home, &job, entry).await?;
                home.say(Answer::Verified { valid })?;
                Ok(())
            }
            Job::Vouch {
                generation,
                home: id,
                key,
            } => {
                home.say(self.vouch(id, generation, &key)?)?;
                Ok(())
            }
            Job::Socket {
                generation,
                binding,
                envelope,
                head,
                address,
                message,
                timeout_ms,
            } => {
                let job = Socket {
                    generation,
                    held: Held { binding, envelope },
                    head,
                    address,
                    message,
                    timeout_ms,
                };
                let relayed = self.socket(home, &job, entry, sent);
                self.while_served(generation, relayed).await
            }
        }
    }
}

/// What `job` comes to in `ms` milliseconds, or that it took longer.
pub(crate) async fn within<T>(
    ms: u64,
    job: impl Future<Output = Result<T, Ended>>,
) -> Result<T, Ended> {
    timeout(Duration::from_millis(ms), job)
        .await
        .unwrap_or(Err(TellerRefusal::Timeout.into()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::{Scratch, home, opening};

    /// The floor and the keyring are changed together, over and over, and the
    /// policy beside them: whatever is read meanwhile is of one step and of no
    /// two, and each policy is whole.
    #[test]
    fn what_it_keeps_is_read_as_it_is_at_one_moment() {
        const STEP: u64 = 31 * 24 * 60 * 60;
        const STEPS: u64 = 150;
        let scratch = Scratch::new();
        let teller = Teller::new(
            scratch.folder(),
            Policy::nothing_more(),
            Loci::default(),
            crate::leaving::places().0,
        );
        teller.hello(home(), Some(Mark::of(opening(1)))).unwrap();
        let since = |keyring: &[u8]| {
            let keyring: serde_json::Value = serde_json::from_slice(keyring).unwrap();
            keyring["since"].as_u64().unwrap()
        };
        let began = since(&teller.custody(home()).unwrap().keyring);
        let is_over = AtomicBool::new(false);
        let seen = std::thread::scope(|scope| {
            let reads = || {
                let mut seen = std::collections::BTreeSet::new();
                while !is_over.load(Ordering::SeqCst) {
                    let custody = teller.custody(home()).unwrap();
                    let step = custody.mark.generation.get() - 1;
                    assert_eq!(since(&custody.keyring), began + step * STEP, "{step}");
                    seen.insert((step, custody.revision()));
                }
                seen
            };
            let readers = [scope.spawn(reads), scope.spawn(reads)];
            for step in 1..=STEPS {
                let changed = teller.with_keys(|folder, warm| {
                    warm.floor
                        .raise(folder, home(), Mark::of(opening(step + 1)))?;
                    let tended = warm.keyring.tend(folder, began + step * STEP);
                    tended.map_err(|_| TellerRefusal::Internal)
                });
                changed.unwrap();
                let policy = format!("{{\"private_hosts\":[\"m{step}.lan\"]}}");
                let (new, old) = ("policy.new", "policy.json");
                std::fs::write(scratch.path().join(new), policy).unwrap();
                std::fs::rename(scratch.path().join(new), scratch.path().join(old)).unwrap();
            }
            is_over.store(true, Ordering::SeqCst);
            readers.map(|it| it.join().unwrap())
        });
        for seen in seen {
            let steps: std::collections::BTreeSet<_> = seen.iter().map(|(step, _)| step).collect();
            assert!(steps.len() > 10, "it was read at {} steps", steps.len());
        }
    }

    /// A later opening is greeted between a session's own check and its
    /// first turn, or in the middle of it: either way it is over.
    #[tokio::test]
    async fn a_session_never_outlives_its_opening() {
        let scratch = Scratch::new();
        let teller = Teller::new(
            scratch.folder(),
            Policy::nothing_more(),
            Loci::default(),
            crate::leaving::places().0,
        );
        let greeted = |generation| {
            teller
                .hello(home(), Some(Mark::of(opening(generation))))
                .unwrap()
        };
        let endless = || std::future::pending::<Result<(), Ended>>();
        let within = Duration::from_secs(5);
        let ended = |it| matches!(it, Ok(Err(Ended::Refused(TellerRefusal::StaleGeneration))));

        greeted(1);
        assert!(teller.admits(home(), opening(1)).is_ok());
        greeted(2);
        let session = teller.while_served(opening(1), endless());
        assert!(ended(timeout(within, session).await));

        let session = teller.while_served(opening(2), endless());
        tokio::pin!(session);
        let a_while = Duration::from_millis(20);
        // A greeting that raises nothing, and one that is refused.
        greeted(2);
        assert!(teller.hello(home(), Some(Mark::of(opening(1)))).is_err());
        assert!(timeout(a_while, &mut session).await.is_err());
        greeted(3);
        assert!(ended(timeout(within, session).await));
    }
}
