// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The jobs: what is asked over one connection, and what is answered.

use std::net::SocketAddr;
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use prima::teller::{
    Answer, Binding, Control, Envelope, Flow, Frame, IntakeKey, Job, MAX_FRAME_BYTES, Owed,
    Placement, RequestHead, Sealed, SendLimits, TellerRefusal, VERSION, WireRefusal,
};
use prima::{Generation, HomeId, Secret};
use tokio::net::UnixStream;
use tokio::sync::mpsc;
use tokio::time::timeout;

use crate::floor::Floor;
use crate::folder::Folder;
use crate::http::{Failed, Said, Sending, Upload};
use crate::keyring::Keyring;
use crate::log::{Entry, Outcome};
use crate::mask::Mask;
use crate::policy::Policy;
use crate::request::Ready;
use crate::wire::{Gone, Home, Turn};
use crate::{envelope, intake, log, request};

/// How long a connection may take to say its job.
const JOB_WITHIN: Duration = Duration::from_secs(10);

/// How long the home may take to read the end of an answer and hang up.
const HANG_UP_WITHIN: Duration = Duration::from_secs(5);

/// What the first job reads from the folder. Until then no key is in
/// memory.
struct Warm {
    keyring: Keyring,
    floor: Floor,
}

pub(crate) struct Teller {
    folder: Folder,
    policy: Policy,
    warm: Mutex<Option<Warm>>,
    /// Where a test's upstream is, in the place of the address a job pinned
    /// and only after that one was judged: a test's own is one that is
    /// never dialed.
    #[cfg(test)]
    pub(crate) upstream: Option<SocketAddr>,
}

/// A request to send, as its job says it.
struct Send {
    generation: Generation,
    binding: Box<Binding>,
    envelope: Envelope,
    head: RequestHead,
    address: SocketAddr,
    placement: Placement,
    limits: SendLimits,
}

/// Why a job ended before it was answered whole.
enum Ended {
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
    pub(crate) fn new(folder: Folder, policy: Policy) -> Self {
        Self {
            folder,
            policy,
            warm: Mutex::new(None),
            #[cfg(test)]
            upstream: None,
        }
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
    fn with_keys<T>(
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

    /// The keyring, for a job of an opening that is still served.
    fn admitted<T>(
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
        opening: Option<Generation>,
    ) -> Result<(Option<Generation>, IntakeKey), TellerRefusal> {
        self.with_keys(|folder, warm| {
            let floor = match opening {
                Some(generation) => warm.floor.raise(folder, home, generation)?,
                None => warm.floor.probe(home)?,
            };
            Ok((floor, warm.keyring.intake().public()))
        })
    }

    /// Opens what a browser sealed, under the binding the home says it was
    /// sealed for, and seals it for keeping under the same.
    fn seal(
        &self,
        generation: Generation,
        binding: &Binding,
        sealed: &Sealed,
    ) -> Result<Envelope, TellerRefusal> {
        self.admitted(binding.home, generation, |keyring| {
            let secret = intake::open(keyring.intake(), binding, sealed)
                .map_err(|_| TellerRefusal::BindingMismatch)?;
            intake::credential(binding.kind, &secret).ok_or(TellerRefusal::KindRefused)?;
            envelope::seal(keyring, binding, &secret).map_err(|_| TellerRefusal::BindingMismatch)
        })
    }

    /// Every rule a request is held to, in order: the opening, the
    /// envelope, and then the request itself.
    fn ready(&self, job: &Send) -> Result<(Ready, Mask), TellerRefusal> {
        let secret: Secret<Vec<u8>> =
            self.admitted(job.binding.home, job.generation, |keyring| {
                envelope::open(keyring, &job.binding, &job.envelope)
                    .map_err(|_| TellerRefusal::BindingMismatch)
            })?;
        let credential =
            intake::credential(job.binding.kind, &secret).ok_or(TellerRefusal::KindRefused)?;
        let ready = request::ready(
            &job.binding,
            &self.policy,
            credential,
            &job.head,
            job.address,
            &job.placement,
        )?;
        #[cfg(test)]
        let ready = Ready {
            address: self.upstream.unwrap_or(ready.address),
            ..ready
        };
        Ok((ready, Mask::of(credential)))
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
        let ended = self.answer(&mut home, job, &mut entry).await;
        entry.write(match &ended {
            Ok(()) => Outcome::Done,
            Err(Ended::Refused(why)) => Outcome::Refused(*why),
            Err(Ended::Cut) => Outcome::Uncertain,
            Err(Ended::Gone(Gone::Closed)) => Outcome::HomeLeft,
            Err(Ended::Gone(Gone::Broke(why))) => Outcome::Broke(*why),
        });
        let answered = match ended {
            Ok(()) => true,
            Err(Ended::Refused(why)) => home.say(Answer::Refused { why }).is_ok(),
            Err(Ended::Cut | Ended::Gone(_)) => false,
        };
        if answered {
            let _ = timeout(HANG_UP_WITHIN, home.finish()).await;
        }
    }

    async fn answer(&self, home: &mut Home, job: Job, entry: &mut Entry) -> Result<(), Ended> {
        match job {
            Job::Hello {
                home: id, opening, ..
            } => {
                let generation = opening.map(|opening| opening.generation);
                let (floor, intake) = self.hello(id, generation)?;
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
            Job::Send {
                generation,
                binding,
                envelope,
                head,
                address,
                placement,
                limits,
            } => {
                let job = Send {
                    generation,
                    binding,
                    envelope,
                    head,
                    address,
                    placement,
                    limits,
                };
                let within = Duration::from_millis(limits.timeout_ms);
                timeout(within, self.send(home, job, entry))
                    .await
                    .unwrap_or(Err(TellerRefusal::Timeout.into()))
            }
        }
    }

    /// Sends one request and answers what comes back. Both bodies move at
    /// once, each held to its credit, and whichever way this ends the
    /// connection to the upstream ends with it.
    async fn send(&self, home: &mut Home, job: Send, entry: &mut Entry) -> Result<(), Ended> {
        let (ready, mask) = self.ready(&job)?;
        let upload = Upload::default();
        let (tell, mut heard) = mpsc::channel(1);
        let upstream = Sending {
            ready,
            upload: upload.clone(),
            mask: &mask,
            tls: self.policy.tls(),
            response_bytes: job.limits.response_bytes,
            admitted: || self.admitted(job.binding.home, job.generation, |_| Ok(())),
        }
        .run(tell);
        tokio::pin!(upstream);

        let mut running = true;
        let mut owed = Owed::default();
        // What the upstream said and the home has not been told.
        let mut left: Vec<u8> = Vec::new();
        loop {
            while !left.is_empty() && !home.is_behind() {
                let next = left.len().min(MAX_FRAME_BYTES);
                if home.room() < next {
                    break;
                }
                let rest = left.split_off(next);
                home.say(Frame::Data(std::mem::replace(&mut left, rest)))?;
            }
            tokio::select! {
                turn = home.turn() => match turn? {
                    Turn::Written => {}
                    Turn::Took(Frame::Data(bytes)) => {
                        entry.request_bytes += bytes.len() as u64;
                        if entry.request_bytes > job.limits.request_bytes {
                            return Err(TellerRefusal::TooLarge.into());
                        }
                        upload.push(&bytes);
                        if home.home_is_full() {
                            upload.settle();
                        }
                    }
                    Turn::Took(Frame::Control(control)) => {
                        if *control == Control::Flow(Flow::End) {
                            upload.end();
                        }
                    }
                },
                passed = upload.passed() => {
                    if let Some(ack) = owed.take(passed) {
                        home.say(ack)?;
                    }
                }
                said = heard.recv(), if left.is_empty() => match said {
                    Some(Said::Head { status, headers }) => {
                        entry.status = Some(status);
                        home.say(Answer::Head { status, headers })?;
                    }
                    Some(Said::Data(bytes)) => {
                        entry.response_bytes += bytes.len() as u64;
                        left = bytes;
                    }
                    Some(Said::End) => {
                        home.say(Flow::End)?;
                        return Ok(());
                    }
                    Some(Said::Failed(Failed::Refused(why))) => return Err(why.into()),
                    Some(Said::Failed(Failed::Cut)) | None => return Err(Ended::Cut),
                },
                () = &mut upstream, if running => running = false,
            }
        }
    }
}
