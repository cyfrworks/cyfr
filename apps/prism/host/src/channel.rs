// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One home's device channel (`cyfr-device/v1`) as the host holds it: how the
//! home lets this device in, and the session the device unlocks and locks.
//!
//! It is rules alone, as `sync` is. What happens to the socket is told to it,
//! and what is to be done is its answer (`Out`), in order.
//!
//! **Nothing goes from one channel to the next but what the home calls the
//! device.** One the home has let in asks for a new certificate and proves its
//! key, which is all a home lets it in by. The certificate is the home's own
//! word to itself: it is never kept here, and says only when the next is due.
//! A device the home has not let in, or whose key it takes no more, says
//! hello.
//!
//! **A session outlives a channel that is lost.** The home ends it with the
//! last channel of the device, or a minute after nothing was heard of it. So
//! the channel is dialed again at once, and another session is unlocked only
//! when `/sync` says that this one is over.
//!
//! **A locked device has no channel.** `rest` locks the session, by what the
//! device signed as it unlocked it, and nothing is dialed until it is woken.
//!
//! Whether anything comes too late is the home's to say, by its own clock.

use std::sync::Arc;

use prima::Class;
use prima::device::Id;
use prima::device::cert::Certificate;
use prima::device::login::Unnamed;
use prima::device::proof::{Challenge, Proof};
use prima::device::unlock::{LOCK, UNLOCK};
use prima::device::wire::{Admission, Close, FromDevice, FromHome, Hello, Intent, retry_after_s};
use prima::identity::grammar::{Address, Home};
use prima::identity::sign_in::Request;
use prima::identity::{Identifier, sign_in};
use prima::json::{self, Members, Value};
use prima::op::OpName;
use prima::websocket::Closed;

use crate::keys::{HolderError, SignInRequest, Unattended};
use crate::lock::Keys;
use crate::outside::{Draw, Millis, Retry, Steady};
use crate::proof::ProofRequest;
use crate::sync::SILENCE_MS;
use crate::wire::Text;

/// How long the home may take over its next word, which may be to read the
/// account's log first.
pub const STEP_MS: Millis = 30_000;

/// How long until a home is dialed again that the key could not be proved to,
/// or that could not read what this host says.
const LATER_MS: Millis = 60_000;

/// The longest a home has a device wait before it comes again.
const LONGEST_MS: Millis = 10 * 60_000;

/// The device whose channel it is, and its person's account.
pub struct Device<'a> {
    pub keys: &'a Keys,
    pub home: &'a Home,
    pub account: Identifier,
    /// Where the account is.
    pub directory: &'a Address,
    /// What the device calls itself.
    pub name: &'a str,
}

/// What came of coming to a home that has not let this device in.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Door {
    /// Nobody answers there. It is tried again.
    Unreached,
    /// Whoever answers there is no home.
    NoHome,
    /// Its people have their accounts at another directory.
    OtherDirectory,
    /// The device waits for its person, who answers for it where this says.
    Waits(String),
    /// The home lets the device in no more, or did not let it in.
    Refused { class: Class, message: String },
    /// It is let in, and is called this from now on.
    Admitted(Id),
}

/// What is to be done, in the order given.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Out {
    /// Reads the page that names the home's account directory.
    /// `Channel::looked` is told.
    Look,
    /// Opens the channel's socket.
    Dial,
    Send(Text),
    Close,
    /// Posts the ticket for its session. `Channel::redeemed` is told.
    Redeem(Text),
    /// There is a session, by which the home may be dialed.
    Unlocked,
    /// Sends what was sent, and then has nothing of the home's any more: no
    /// socket, no session and nothing that is asked.
    Leave,
    Door(Door),
    /// The home ended the device.
    Revoked,
}

enum Link {
    /// Nothing is dialed until it is started.
    Off,
    /// Nothing is dialed until it is woken.
    Rests,
    Waiting {
        until: Steady,
    },
    /// The page that names the directory is read.
    Looking {
        until: Steady,
    },
    /// The socket opens, and the device proves its key over it.
    Proving {
        until: Steady,
    },
    /// The home waits for the device's person.
    Held,
    /// The device is let in.
    In {
        since: Steady,
    },
}

/// The session the device has at the home. What locks it was signed as it was
/// unlocked.
enum Session {
    /// None. One is asked for once the device is in, and not before this.
    None {
        again: Steady,
    },
    /// The challenge is asked for, by the call of this number.
    Asked {
        number: u64,
        by: Steady,
    },
    /// The ticket is.
    Proved {
        number: u64,
        by: Steady,
        lock: Proof,
    },
    Redeeming {
        lock: Proof,
    },
    Open {
        since: Steady,
        lock: Proof,
    },
}

/// Why the key did not sign what the home asked.
enum Unsigned {
    /// It is nothing the home may ask of this device here.
    Unasked,
    Holder(HolderError),
}

impl From<HolderError> for Unsigned {
    fn from(why: HolderError) -> Self {
        Self::Holder(why)
    }
}

pub struct Channel {
    draw: Arc<dyn Draw>,
    /// What the home calls the device, where it let it in.
    client: Option<Id>,
    /// What lets in a person who is new to the home.
    admission: Option<Admission>,
    link: Link,
    /// Whether the network has anything of the home: from the first it was
    /// asked for there, until it is told that all of it is over.
    is_reached: bool,
    session: Session,
    /// By when the home has to answer a device that asked for a certificate.
    certifies: Option<Steady>,
    /// When the next certificate is asked for.
    renews: Option<Steady>,
    /// Why the home lets the device in no more, until it closes on that.
    refused: Option<(Class, String)>,
    calls: u64,
    retry: Retry,
    unlocks: Retry,
}

fn says(message: &FromDevice) -> Out {
    let said = message.to_json(&|code| code.expose_secret().clone());
    Out::Send(Text(json::write(&said)))
}

fn call_id(number: u64) -> Id {
    Id::parse(&format!("int_{number}")).expect("a number is an id's")
}

/// `challenge`, as `device` signs it for its home.
fn proves(challenge: Challenge, device: &Device<'_>) -> Result<Proof, Unsigned> {
    let key = device.keys.key().ok_or(HolderError::SignedOut)?;
    let request = ProofRequest::of(challenge, device.home, &key).ok_or(Unsigned::Unasked)?;
    let signature = device.keys.sign_unattended(Unattended::Proof(&request))?;
    Ok(request.answer(&signature))
}

/// The answer to the home's request to sign in there.
fn signs_in(request: Request, device: &Device<'_>) -> Result<sign_in::DeviceAnswer, Unsigned> {
    let key = device.keys.key().ok_or(HolderError::SignedOut)?;
    let request = SignInRequest::of(request, device.home).ok_or(Unsigned::Unasked)?;
    let signature = device.keys.sign_unattended(Unattended::SignIn(&request))?;
    Ok(request.answer(&key, &signature))
}

impl Channel {
    /// `client` is what the home calls the device, where it let it in before.
    pub fn new(client: Option<Id>, draw: Arc<dyn Draw>) -> Self {
        Self {
            draw,
            client,
            admission: None,
            link: Link::Off,
            is_reached: false,
            session: Session::None { again: 0 },
            certifies: None,
            renews: None,
            refused: None,
            calls: 0,
            retry: Retry::default(),
            unlocks: Retry::default(),
        }
    }

    /// Goes to the home, with what lets its person in where they are new
    /// there, and comes back until it is stopped or the home ends the device.
    pub fn start(
        &mut self,
        admission: Option<Admission>,
        device: &Device<'_>,
        now: Steady,
    ) -> Vec<Out> {
        if !matches!(self.link, Link::Off) {
            return Vec::new();
        }
        self.admission = admission;
        self.begin(device, now)
    }

    fn begin(&mut self, device: &Device<'_>, now: Steady) -> Vec<Out> {
        if !device.keys.is_unlocked() {
            self.link = Link::Rests;
            return Vec::new();
        }
        self.is_reached = true;
        let until = now + STEP_MS;
        if self.client.is_some() {
            self.link = Link::Proving { until };
            vec![Out::Dial]
        } else {
            self.link = Link::Looking { until };
            vec![Out::Look]
        }
    }

    /// Whether the home is gone to by nobody.
    pub fn is_off(&self) -> bool {
        matches!(self.link, Link::Off)
    }

    /// The system says that the network, or the device, is back.
    pub fn wake(&mut self, device: &Device<'_>, now: Steady) -> Vec<Out> {
        match self.link {
            Link::Waiting { .. } | Link::Rests => self.begin(device, now),
            Link::Off
            | Link::Looking { .. }
            | Link::Proving { .. }
            | Link::Held
            | Link::In { .. } => Vec::new(),
        }
    }

    /// The device is locked, or goes to sleep.
    pub fn rest(&mut self) -> Vec<Out> {
        let is_off = self.is_off();
        let out = self.leave();
        if !is_off {
            self.link = Link::Rests;
        }
        out
    }

    /// The device has no more to do with the home.
    pub fn stop(&mut self) -> Vec<Out> {
        self.admission = None;
        self.leave()
    }

    fn leave(&mut self) -> Vec<Out> {
        let mut out = Vec::new();
        let is_in = matches!(self.link, Link::In { .. });
        let session = std::mem::replace(&mut self.session, Session::None { again: 0 });
        if let Session::Proved { lock, .. }
        | Session::Redeeming { lock }
        | Session::Open { lock, .. } = session
            && is_in
        {
            out.push(self.call(LOCK, Some(&lock)).1);
        }
        out.extend(self.over());
        self.end();
        self.link = Link::Off;
        out
    }

    /// Tells the network, once, that all of the home is over.
    fn over(&mut self) -> Option<Out> {
        std::mem::take(&mut self.is_reached).then_some(Out::Leave)
    }

    /// Forgets what was asked over a channel that is no more.
    fn end(&mut self) {
        (self.certifies, self.renews, self.refused) = (None, None, None);
        // A ticket that is on its way is redeemed or not, which is told.
        if let Session::Asked { .. } | Session::Proved { .. } = self.session {
            self.session = Session::None { again: 0 };
        }
    }

    /// The channel is gone, and is dialed again after a while: `least` at the
    /// least.
    fn lose(&mut self, least: Millis, now: Steady) {
        if let Link::In { since } = self.link
            && now >= since + SILENCE_MS
        {
            self.retry.reset();
        }
        self.end();
        let wait = self.retry.next(&*self.draw).max(least);
        self.link = Link::Waiting { until: now + wait };
    }

    /// Closes a channel that is of no use.
    fn give_up(&mut self, least: Millis, now: Steady) -> Vec<Out> {
        self.lose(least, now);
        vec![Out::Close]
    }

    /// The key did not sign what the home asked: where the device is locked,
    /// or its person said no, it is asked nothing more until it is woken.
    fn unsigned(&mut self, why: &Unsigned, now: Steady) -> Vec<Out> {
        match why {
            Unsigned::Unasked => self.give_up(0, now),
            Unsigned::Holder(HolderError::Absent | HolderError::Unavailable) => {
                self.give_up(LATER_MS, now)
            }
            Unsigned::Holder(
                HolderError::Locked
                | HolderError::SignedOut
                | HolderError::Cancelled
                | HolderError::OtherRecord
                | HolderError::PresenceExpired,
            ) => {
                self.end();
                self.link = Link::Rests;
                vec![Out::Close]
            }
        }
    }

    /// The home does not let the device in, for the reason `out` says, and is
    /// not asked again.
    fn shut(&mut self, out: Out) -> Vec<Out> {
        self.end();
        (self.link, self.admission) = (Link::Off, None);
        self.session = Session::None { again: 0 };
        self.over().into_iter().chain([out]).collect()
    }

    /// What the page that names the home's directory says, or none where it
    /// was not to be had.
    pub fn looked(
        &mut self,
        page: Option<Result<Address, Unnamed>>,
        device: &Device<'_>,
        now: Steady,
    ) -> Vec<Out> {
        if !matches!(self.link, Link::Looking { .. }) {
            return Vec::new();
        }
        match page {
            None => {
                self.lose(0, now);
                vec![Out::Door(Door::Unreached)]
            }
            Some(Ok(named)) if named == *device.directory => {
                let until = now + STEP_MS;
                self.link = Link::Proving { until };
                vec![Out::Dial]
            }
            Some(Ok(_)) => self.shut(Out::Door(Door::OtherDirectory)),
            Some(Err(_)) => self.shut(Out::Door(Door::NoHome)),
        }
    }

    /// The socket is open.
    pub fn opened(&mut self, device: &Device<'_>, now: Steady) -> Vec<Out> {
        let by = now + STEP_MS;
        let Link::Proving { until } = &mut self.link else {
            return Vec::new();
        };
        *until = by;
        if self.client.is_some() {
            return self.certify(by);
        }
        let Some(key) = device.keys.key() else {
            return self.unsigned(&HolderError::SignedOut.into(), now);
        };
        let hello = FromDevice::Hello(Box::new(Hello {
            kid: key.kid(),
            identifier: device.account,
            holder: device.keys.kind(),
            display_name: device.name.to_owned(),
            admission: self.admission.take(),
        }));
        let said = says(&hello);
        // It is brought again where this hello comes to nothing.
        if let FromDevice::Hello(hello) = hello {
            self.admission = hello.admission;
        }
        vec![said]
    }

    /// Asks for a certificate, which the home answers `by` then.
    fn certify(&mut self, by: Steady) -> Vec<Out> {
        self.renews = None;
        let Some(client_id) = self.client.clone() else {
            return Vec::new();
        };
        self.certifies = Some(by);
        vec![says(&FromDevice::Renew {
            client_id,
            certificate: None,
        })]
    }

    /// What the channel brought. What is no message of a home's, or none it
    /// has to say now, is passed over.
    pub fn text(&mut self, text: &str, device: &Device<'_>, now: Steady) -> Vec<Out> {
        let read = json::read(text.as_bytes()).ok();
        let Some(message) = read.and_then(|it| FromHome::read(&it).ok()) else {
            return Vec::new();
        };
        let is_proving = matches!(self.link, Link::Proving { .. });
        match message {
            FromHome::SignInRequest(request) if is_proving && self.client.is_none() => {
                match signs_in(*request, device) {
                    Ok(answer) => vec![says(&FromDevice::SignInAnswer(Box::new(answer)))],
                    Err(why) => self.unsigned(&why, now),
                }
            }
            FromHome::Challenge(challenge) if self.certifies.is_some() => {
                let is_asked = challenge.purpose() == "renew"
                    && self.client.as_ref() == Some(&challenge.binding().client_id);
                let proof = if is_asked {
                    proves(*challenge, device)
                } else {
                    Err(Unsigned::Unasked)
                };
                match proof {
                    Ok(proof) => vec![says(&FromDevice::Proof(Box::new(proof)))],
                    Err(why) => self.unsigned(&why, now),
                }
            }
            FromHome::Certificate(certificate) if self.certifies.is_some() => {
                self.certified(&certificate, now);
                Vec::new()
            }
            FromHome::Admitted {
                client_id,
                certificate,
                ..
            } if is_proving || matches!(self.link, Link::Held) => {
                self.certified(&certificate, now);
                (self.client, self.admission) = (Some(client_id.clone()), None);
                let mut out = vec![Out::Door(Door::Admitted(client_id))];
                out.extend(self.enter(now));
                out
            }
            FromHome::Standing(_) if is_proving && self.certifies.is_none() => self.enter(now),
            FromHome::Waits(message) if is_proving => {
                self.link = Link::Held;
                vec![Out::Door(Door::Waits(message))]
            }
            FromHome::Refused { class, message } => {
                self.refused = Some((class, message));
                Vec::new()
            }
            FromHome::Answer { id, outcome } => self.answered(&id, outcome, device, now),
            // The home closes on it.
            FromHome::Revoke { .. }
            | FromHome::SignInRequest(_)
            | FromHome::Challenge(_)
            | FromHome::Certificate(_)
            | FromHome::Admitted { .. }
            | FromHome::Standing(_)
            | FromHome::Waits(_)
            | FromHome::Stream(_)
            | FromHome::Event { .. } => Vec::new(),
        }
    }

    /// The home issued a certificate. The next is asked for halfway through
    /// it, as long as it is by the home's own clock.
    fn certified(&mut self, certificate: &Certificate, now: Steady) {
        let terms = certificate.terms();
        let lasts = terms.expires_at - terms.not_before;
        (self.certifies, self.renews) = (None, Some(now + (lasts / 2).max(STEP_MS)));
    }

    /// The device is let in.
    fn enter(&mut self, now: Steady) -> Vec<Out> {
        self.link = Link::In { since: now };
        self.unlock(now)
    }

    // ----- The session.

    /// One call of the device's, as its person, and its number.
    fn call(&mut self, operation: &'static str, proof: Option<&Proof>) -> (u64, Out) {
        self.calls += 1;
        let proof = proof.map(|proof| ("proof".to_owned(), proof.to_json()));
        let intent = Intent {
            id: call_id(self.calls),
            operation: OpName::declared(operation),
            args: Members::from_iter(proof),
            confirmation: None,
        };
        (self.calls, says(&FromDevice::Intent(Box::new(intent))))
    }

    /// Asks for a session, where there is none and it is time.
    fn unlock(&mut self, now: Steady) -> Vec<Out> {
        let is_in = matches!(self.link, Link::In { .. });
        let is_due = matches!(self.session, Session::None { again } if now >= again);
        if !is_in || !is_due {
            return Vec::new();
        }
        let (number, call) = self.call(UNLOCK, None);
        let by = now + STEP_MS;
        self.session = Session::Asked { number, by };
        vec![call]
    }

    /// No session came of it. One is asked for again after a while.
    fn unlock_later(&mut self, now: Steady) -> Vec<Out> {
        let again = now + self.unlocks.next(&*self.draw);
        self.session = Session::None { again };
        Vec::new()
    }

    fn answered(
        &mut self,
        id: &Id,
        outcome: Result<Value, Members>,
        device: &Device<'_>,
        now: Steady,
    ) -> Vec<Out> {
        let part = |name: &str| outcome.as_ref().ok()?.get(name).cloned();
        match std::mem::replace(&mut self.session, Session::None { again: now }) {
            Session::Asked { number, .. } if *id == call_id(number) => {
                let challenge = part("challenge").and_then(|it| Challenge::read(&it).ok());
                let challenge = challenge.filter(|it| it.purpose() == "unlock");
                let Some((challenge, session)) =
                    challenge.and_then(|it| Some((it.clone(), it.session()?.clone())))
                else {
                    return self.unlock_later(now);
                };
                let lock = Challenge::lock(challenge.binding().clone(), session);
                let signed =
                    proves(challenge, device).and_then(|proof| Ok((proof, proves(lock, device)?)));
                let (proof, lock) = match signed {
                    Ok(signed) => signed,
                    Err(why) => return self.unsigned(&why, now),
                };
                let (number, call) = self.call(UNLOCK, Some(&proof));
                let by = now + STEP_MS;
                self.session = Session::Proved { number, by, lock };
                vec![call]
            }
            Session::Proved { number, lock, .. } if *id == call_id(number) => {
                let ticketed = part("ticketed");
                let ticket = ticketed.as_ref().and_then(|it| it.get("ticket")?.as_text());
                let Some(ticket) = ticket else {
                    return self.unlock_later(now);
                };
                let ticket = Text(ticket.to_owned());
                self.session = Session::Redeeming { lock };
                vec![Out::Redeem(ticket)]
            }
            other => {
                self.session = other;
                Vec::new()
            }
        }
    }

    /// Whether the last ticket came to a session.
    pub fn redeemed(&mut self, came: bool, now: Steady) -> Vec<Out> {
        match std::mem::replace(&mut self.session, Session::None { again: now }) {
            Session::Redeeming { lock } => {
                if came {
                    self.session = Session::Open { since: now, lock };
                    return vec![Out::Unlocked];
                }
                self.unlock_later(now)
            }
            other => {
                self.session = other;
                Vec::new()
            }
        }
    }

    /// The home says that the session is over. The device asks for another,
    /// and after longer each time where the last did not hold.
    pub fn session_over(&mut self, now: Steady) -> Vec<Out> {
        let Session::Open { since, .. } = self.session else {
            return Vec::new();
        };
        if now >= since + SILENCE_MS {
            self.unlocks.reset();
        }
        self.unlock_later(now)
    }

    // ----- The end of a channel, and time.

    /// The socket closed, by what the home said of it where it said anything.
    pub fn closed(&mut self, why: Option<&Closed>, now: Steady) -> Vec<Out> {
        let was_there = matches!(
            self.link,
            Link::Proving { .. } | Link::Held | Link::In { .. }
        );
        if !was_there {
            return Vec::new();
        }
        let refused = self.refused.take();
        let close = why.and_then(|it| Close::of(it.code));
        let least = match close {
            Some(Close::StandingEnded) => {
                self.client = None;
                return self.shut(Out::Revoked);
            }
            Some(Close::Unproven) => {
                if let Some((class, message)) = refused {
                    self.client = None;
                    return self.shut(Out::Door(Door::Refused { class, message }));
                }
                // The home has let in no device of this key: it says hello.
                self.client = None;
                0
            }
            Some(Close::TryAgain) => {
                let after = why.and_then(|it| retry_after_s(&it.reason));
                let after = after.unwrap_or(0).saturating_mul(1_000);
                after.min(LONGEST_MS)
            }
            Some(Close::Malformed) => LATER_MS,
            Some(Close::Renew | Close::Closing) | None => 0,
        };
        self.lose(least, now);
        Vec::new()
    }

    /// When `tick` has something to do, if nothing happens before.
    pub fn due(&self) -> Option<Steady> {
        match self.link {
            Link::Off | Link::Rests | Link::Held => None,
            Link::Waiting { until } | Link::Looking { until } | Link::Proving { until } => {
                Some(until)
            }
            Link::In { .. } => {
                let session = match self.session {
                    Session::None { again } => Some(again),
                    Session::Asked { by, .. } | Session::Proved { by, .. } => Some(by),
                    Session::Redeeming { .. } | Session::Open { .. } => None,
                };
                let due = [session, self.certifies, self.renews];
                due.into_iter().flatten().min()
            }
        }
    }

    pub fn tick(&mut self, device: &Device<'_>, now: Steady) -> Vec<Out> {
        if self.due().is_none_or(|due| now < due) {
            return Vec::new();
        }
        match self.link {
            Link::Off | Link::Rests | Link::Held => Vec::new(),
            Link::Waiting { .. } => self.begin(device, now),
            Link::Looking { .. } => self.looked(None, device, now),
            Link::Proving { .. } => self.give_up(0, now),
            Link::In { .. } => {
                let is_late = |by: Option<Steady>| by.is_some_and(|by| now >= by);
                let answers = match self.session {
                    Session::Asked { by, .. } | Session::Proved { by, .. } => Some(by),
                    Session::None { .. } | Session::Redeeming { .. } | Session::Open { .. } => None,
                };
                if is_late(answers) || is_late(self.certifies) {
                    return self.give_up(0, now);
                }
                let mut out = Vec::new();
                if is_late(self.renews) {
                    out.extend(self.certify(now + STEP_MS));
                }
                out.extend(self.unlock(now));
                out
            }
        }
    }
}

#[cfg(test)]
mod tests;
