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
//! hello, which proves its key and says nothing of whose it is.
//!
//! **A passkey lets it in, and the home is asked for that by its person's press
//! alone.** What they sign names the home, this device's key and a number drawn
//! here for it. Until they press nothing is waited for: a home that closes the
//! channel of a device that it has wait is gone to again as they do, or as what
//! they signed is here.
//!
//! **The home has shown which one it is before anything is said to it**
//! (`whose`). One whose key the host does not know yet names it as it lets the
//! device in, and is held to what it showed as the channel opened. What the
//! device signs there names how it came, so it is good on no other connection.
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
use prima::device::came::{Came, READS};
use prima::device::cert::Certificate;
use prima::device::login::Unnamed;
use prima::device::proof::{Challenge, Proof};
use prima::device::unlock::{LOCK, UNLOCK};
use prima::device::whose::HomeKey;
use prima::device::wire::{
    Admission, Close, FromDevice, FromHome, Hello, Intent, Ways, is_name, retry_after_s,
};
use prima::identity::grammar::{Address, Home};
use prima::identity::sign_in;
use prima::identity::sign_in::{PasskeyAnswer, Purpose, Request};
use prima::json::{self, Members, Value};
use prima::link::PeerKey;
use prima::op::OpName;
use prima::websocket::Closed;
use prima::words::titled;

use crate::keys::{HolderError, SignInRequest, Unattended};
use crate::lock::Keys;
use crate::outside::{Draw, Millis, Retry, Steady};
use crate::proof::ProofRequest;
use crate::sync::{Older, SILENCE_MS};
use crate::transport::Unmet;
use crate::whose::{Met, Shown};
use crate::wire::Text;

/// How long the home may take over its next word, which may be to read the
/// account's log first. It answers nothing meanwhile, whoever asks whether it
/// is there.
pub const STEP_MS: Millis = 30_000;

/// How long until a home is dialed again that the key could not be proved to,
/// or that could not read what this host says.
const LATER_MS: Millis = 60_000;

/// The longest a home has a device wait before it comes again.
const LONGEST_MS: Millis = 10 * 60_000;

/// What a computer is called whose own name shows nobody anything.
const UNNAMED: &str = "This computer";

/// What a computer that its system says is called `written` calls itself: on
/// one line, with nothing in it that nobody sees, and no longer than a
/// device's name is.
pub fn device_name(written: &str) -> String {
    let mut name = titled(written).unwrap_or_else(|| UNNAMED.to_owned());
    while !is_name(&name) {
        name.pop();
        name.truncate(name.trim_end().len());
    }
    name
}

/// The device whose channel it is.
pub struct Device<'a> {
    pub keys: &'a Keys,
    pub home: &'a Home,
    /// Where its person's account is, or will be.
    pub directory: &'a Address,
    /// What the device calls itself.
    pub name: &'a str,
    /// Whether it is somebody's: they have said who they are, by their own passkey.
    pub is_somebodys: bool,
}

/// What came of coming to a home that has not let this device in. That nobody
/// vouches for who answers is told of every home.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Door {
    /// Nobody answers there. It is tried again.
    Unreached,
    /// Somebody answers there whom nobody the system trusts vouches for, and
    /// was told nothing. It is tried again.
    Untrusted,
    /// This computer does not reach the relay that the home's link goes
    /// through. It is tried again.
    Unrelayed,
    /// Somebody does, and this time the device did not come in, for what the
    /// home says of it where it says anything. It is tried again.
    Failed(Option<(Class, String)>),
    /// The home takes itself to be at this address, which is not the one its
    /// person gave: what is before it tells it so. A key signs for the address
    /// it was asked at alone. It is tried again.
    Elsewhere(Home),
    /// Whoever answers does not show that it is this home. It is tried again.
    Another,
    /// One of the two speaks nothing that the other still does, by which is the
    /// older. It is tried again: it may be updated.
    TooOld(Older),
    /// Whoever answers there is no home.
    NoHome,
    /// Its people have their accounts at another directory.
    OtherDirectory,
    /// It let the device in, and nobody has said yet whose that is. No home may say
    /// that by itself, so nothing that it says is taken.
    Unusable,
    /// The device waits for its person, who lets it in by a passkey. The home
    /// says why.
    Waits(String),
    /// The home did not let it in by what its person signed for that, and says
    /// why. They may sign anew.
    NotConfirmed(String),
    /// The home lets the device in no more, or did not let it in.
    Refused { class: Class, message: String },
    /// It is let in, and is called this from now on.
    Admitted(Id),
}

impl Door {
    /// Whether it says only that the way that was gone by leads to nobody, or not
    /// to the home.
    pub const fn is_of_one_way(&self) -> bool {
        matches!(
            self,
            Self::Unreached
                | Self::Untrusted
                | Self::Unrelayed
                | Self::Elsewhere(_)
                | Self::Another
        )
    }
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
    /// The home is known by this key from now on.
    Knows(HomeKey),
    Door(Door),
    /// The home let the device in by its key, over the channel there is.
    Stands,
    /// The home says how it is reached.
    Ways(Box<Ways>),
    /// What its person signs, on their account's pages, to let the device in.
    /// `Channel::confirmed` is told what they signed.
    Confirm(Box<Request>),
    /// Whether the home lists the tunnel key that the device said last as its
    /// own.
    Listed(bool),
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
    /// It does, and there is no channel. It is gone to again once they have done
    /// something for it.
    Told,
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
    /// It asks for another address than the one it was reached at.
    Elsewhere(Home),
    Holder(HolderError),
}

impl From<HolderError> for Unsigned {
    fn from(why: HolderError) -> Self {
        Self::Holder(why)
    }
}

/// A home that the host knows, by the key that is that home's for life.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Known {
    pub key: HomeKey,
    /// What it calls the device, where it let it in.
    pub client: Option<Id>,
}

pub struct Channel {
    draw: Arc<dyn Draw>,
    /// The key that the home is known by, where the host knows one.
    key: Option<HomeKey>,
    /// What the home calls the device, where it let it in.
    client: Option<Id>,
    /// How the device came by the socket there is.
    came: Option<Came>,
    /// What was shown on it, until it is held to the home's key.
    shown: Option<Shown>,
    /// What lets in a person who is new to the home, which hears it with each
    /// hello. It is used up by nothing but their passkey's word.
    admission: Option<Admission>,
    link: Link,
    /// Whether the network has anything of the home: from the first it was
    /// asked for there, until it is told that all of it is over.
    is_reached: bool,
    session: Session,
    /// Whether the home may still have something signed: once for each hello,
    /// and once for each certificate that is asked for.
    is_to_sign: bool,
    /// By when the home has to answer a device that asked for a certificate.
    certifies: Option<Steady>,
    /// When the next certificate is asked for.
    renews: Option<Steady>,
    /// The number drawn for its person's press to let the device in, until the
    /// home has said what they sign for that.
    asks: Option<[u8; 32]>,
    /// What they signed, until the home has said what comes of it, and whether
    /// it was brought over this channel.
    confirmed: Option<Box<PasskeyAnswer>>,
    is_brought: bool,
    /// Why the home does not let the device in, until it closes on that.
    refused: Option<(Class, String)>,
    calls: u64,
    retry: Retry,
    unlocks: Retry,
}

/// How long the home has a device wait before it comes again, where it says so
/// as it closes.
fn comes_after(why: Option<&Closed>) -> Millis {
    let after = why.and_then(|it| retry_after_s(&it.reason));
    after.unwrap_or(0).saturating_mul(1_000).min(LONGEST_MS)
}

fn says(message: &FromDevice) -> Out {
    let said = message.to_json(&|code| code.expose_secret().clone());
    Out::Send(Text(json::write(&said)))
}

fn call_id(number: u64) -> Id {
    Id::parse(&format!("int_{number}")).expect("a number is an id's")
}

/// `challenge`, as `device` signs it for its home, where it `came` so.
fn proves(
    challenge: Challenge,
    device: &Device<'_>,
    came: Option<Came>,
) -> Result<Proof, Unsigned> {
    let came = came.ok_or(Unsigned::Unasked)?;
    let key = device.keys.key().ok_or(HolderError::SignedOut)?;
    let asked = &challenge.binding().home;
    if asked != device.home {
        return Err(Unsigned::Elsewhere(asked.clone()));
    }
    let request = ProofRequest::of(challenge, (device.home, &came), &key);
    let request = request.ok_or(Unsigned::Unasked)?;
    let signature = device.keys.sign_unattended(Unattended::Proof(&request))?;
    Ok(request.answer(&signature))
}

/// The answer to the home's request to sign in there, where it `came` so.
fn signs_in(
    request: Request,
    device: &Device<'_>,
    came: Option<Came>,
) -> Result<sign_in::DeviceAnswer, Unsigned> {
    let came = came.ok_or(Unsigned::Unasked)?;
    let key = device.keys.key().ok_or(HolderError::SignedOut)?;
    if request.audience != *device.home {
        return Err(Unsigned::Elsewhere(request.audience));
    }
    let request = SignInRequest::of(request, device.home, came).ok_or(Unsigned::Unasked)?;
    let signature = device.keys.sign_unattended(Unattended::SignIn(&request))?;
    Ok(request.answer(&key, &signature))
}

impl Channel {
    /// Whether the home let this device in, by all that is known.
    pub fn is_let_in(&self) -> bool {
        self.client.is_some()
    }

    /// `known` is what the host has of the home from before.
    pub fn new(known: Option<Known>, draw: Arc<dyn Draw>) -> Self {
        let (key, client) = known.map_or((None, None), |it| (Some(it.key), it.client));
        Self {
            draw,
            key,
            client,
            came: None,
            shown: None,
            admission: None,
            link: Link::Off,
            is_reached: false,
            session: Session::None { again: 0 },
            is_to_sign: false,
            certifies: None,
            renews: None,
            asks: None,
            confirmed: None,
            is_brought: false,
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

    /// The key that the home is known by, where one is known.
    pub const fn key(&self) -> Option<&HomeKey> {
        self.key.as_ref()
    }

    /// Whether what lets its person in is brought to the home, which has not said
    /// yet what comes of it.
    pub const fn brings(&self) -> bool {
        self.admission.is_some()
    }

    /// Whether the home is gone to by nobody.
    pub fn is_off(&self) -> bool {
        matches!(self.link, Link::Off)
    }

    /// Whether there is a socket, or one that opens.
    fn is_dialed(&self) -> bool {
        matches!(
            self.link,
            Link::Proving { .. } | Link::Held | Link::In { .. }
        )
    }

    /// The system says that the network, or the device, is back.
    pub fn wake(&mut self, device: &Device<'_>, now: Steady) -> Vec<Out> {
        match self.link {
            Link::Waiting { .. } | Link::Rests | Link::Told => self.begin(device, now),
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
        (self.admission, self.confirmed) = (None, None);
        self.leave()
    }

    fn leave(&mut self) -> Vec<Out> {
        let mut out = Vec::new();
        let is_in = self.is_in();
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
        self.is_to_sign = false;
        (self.certifies, self.renews, self.refused) = (None, None, None);
        (self.came, self.shown) = (None, None);
        (self.asks, self.is_brought) = (None, false);
        // A ticket that is on its way is redeemed or not, which is told.
        if let Session::Asked { .. } | Session::Proved { .. } = self.session {
            self.session = Session::None { again: 0 };
        }
    }

    /// The channel is gone, and is dialed again after a while: `least` at the
    /// least.
    fn dial_later(&mut self, least: Millis, now: Steady) {
        if let Link::In { since } = self.link
            && now >= since + SILENCE_MS
        {
            self.retry.reset();
        }
        self.end();
        let wait = self.retry.next(&*self.draw).max(least);
        self.link = Link::Waiting { until: now + wait };
    }

    /// The channel of a device that waits is gone, and nothing is dialed before
    /// its person has done something for it.
    fn told(&mut self) {
        self.end();
        self.link = Link::Told;
    }

    /// The same, and of a home that has not let the device in, whoever waits
    /// for that is told. What a home said of it is told of every home.
    fn lose(&mut self, least: Millis, now: Steady) -> Vec<Out> {
        let refused = self.refused.take();
        let door = match self.link {
            Link::Looking { .. } => Some(Door::Unreached),
            Link::Proving { .. } => Some(Door::Failed(refused)),
            Link::Held => {
                // What its person pressed for, or signed, is still to be said.
                let is_pressed = self.asks.is_some() || self.confirmed.is_some();
                if !is_pressed {
                    self.told();
                    return refused
                        .map(|why| Out::Door(Door::Failed(Some(why))))
                        .into_iter()
                        .collect();
                }
                refused.map(|why| Door::Failed(Some(why)))
            }
            Link::Off | Link::Rests | Link::Told | Link::Waiting { .. } | Link::In { .. } => None,
        };
        let asks = self.asks;
        self.dial_later(least, now);
        self.asks = asks;
        let is_let_in = self.client.is_some();
        let has_answered = |door: &Door| matches!(door, Door::Failed(Some(_)));
        let told = door.filter(|door| !is_let_in || has_answered(door));
        told.map(Out::Door).into_iter().collect()
    }

    /// Closes a channel that is of no use.
    fn give_up(&mut self, least: Millis, now: Steady) -> Vec<Out> {
        let told = self.lose(least, now);
        [Out::Close].into_iter().chain(told).collect()
    }

    /// The key did not sign what the home asked: where the device is locked,
    /// or its person said no, it is asked nothing more until it is woken.
    fn unsigned(&mut self, why: &Unsigned, now: Steady) -> Vec<Out> {
        match why {
            Unsigned::Unasked => self.give_up(0, now),
            Unsigned::Elsewhere(home) => {
                self.dial_later(0, now);
                vec![Out::Close, Out::Door(Door::Elsewhere(home.clone()))]
            }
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
            None => self.lose(0, now),
            Some(Ok(named)) if named == *device.directory => {
                let until = now + STEP_MS;
                self.link = Link::Proving { until };
                vec![Out::Dial]
            }
            Some(Ok(_)) => self.shut(Out::Door(Door::OtherDirectory)),
            Some(Err(_)) => self.shut(Out::Door(Door::NoHome)),
        }
    }

    /// Nobody is met there for this, so no page is read and no socket opens,
    /// which is told of every home, also of one that has let the device in:
    /// that its relay is not reached is nothing that is wrong with it.
    pub fn unmet(&mut self, why: Unmet, now: Steady) -> Vec<Out> {
        if !matches!(self.link, Link::Looking { .. } | Link::Proving { .. }) {
            return Vec::new();
        }
        let (least, door) = match why {
            Unmet::Untrusted => (0, Door::Untrusted),
            Unmet::Unrelayed => (0, Door::Unrelayed),
            // Nobody knows yet that a home is there.
            Unmet::NoHome if self.key.is_none() => return self.shut(Out::Door(Door::NoHome)),
            Unmet::NoHome | Unmet::Another => (0, Door::Another),
            Unmet::TooOld => (LATER_MS, Door::TooOld(Older::Home)),
        };
        self.dial_later(least, now);
        vec![Out::Door(door)]
    }

    /// The socket is open, and was come by so.
    pub fn opened(&mut self, met: Met, device: &Device<'_>, now: Steady) -> Vec<Out> {
        let by = now + STEP_MS;
        let Link::Proving { until } = &mut self.link else {
            return Vec::new();
        };
        *until = by;
        (self.came, self.shown) = (Some(met.came), met.shown);
        if self.client.is_some() {
            return self.certify(by);
        }
        self.is_to_sign = true;
        let Some(key) = device.keys.key() else {
            return self.unsigned(&HolderError::SignedOut.into(), now);
        };
        let hello = FromDevice::Hello(Box::new(Hello {
            key: key.0,
            holder: device.keys.kind(),
            display_name: device.name.to_owned(),
            admission: self.admission.take(),
            reads: READS,
        }));
        let said = says(&hello);
        // The next hello brings it too, until the device is let in.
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
        (self.is_to_sign, self.certifies) = (true, Some(by));
        vec![says(&FromDevice::Renew {
            client_id,
            certificate: None,
            reads: READS,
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
            FromHome::SignInRequest(request) if self.is_to_sign && self.client.is_none() => {
                self.is_to_sign = false;
                match signs_in(*request, device, self.came) {
                    Ok(answer) => vec![says(&FromDevice::SignInAnswer(Box::new(answer)))],
                    Err(why) => self.unsigned(&why, now),
                }
            }
            FromHome::Challenge(challenge) if self.is_to_sign && self.certifies.is_some() => {
                self.is_to_sign = false;
                let is_asked = challenge.purpose() == "renew"
                    && self.client.as_ref() == Some(&challenge.binding().client_id);
                let proof = if is_asked {
                    proves(*challenge, device, self.came)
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
                home_key,
                ..
            } if is_proving || matches!(self.link, Link::Held) => {
                if !device.is_somebodys {
                    return self.shut(Out::Door(Door::Unusable));
                }
                let Some(mut out) = self.is_its(home_key) else {
                    self.dial_later(0, now);
                    return vec![Out::Close, Out::Door(Door::Another)];
                };
                self.certified(&certificate, now);
                (self.client, self.admission) = (Some(client_id.clone()), None);
                self.confirmed = None;
                out.push(Out::Door(Door::Admitted(client_id)));
                out.extend(self.enter(now));
                out
            }
            // One that is new comes in by the name it is given, and only so.
            FromHome::Standing(_)
                if is_proving && self.client.is_some() && self.certifies.is_none() =>
            {
                self.enter(now)
            }
            FromHome::Waits(message) if is_proving => {
                self.link = Link::Held;
                let waits = Out::Door(Door::Waits(message));
                [waits].into_iter().chain(self.confirms()).collect()
            }
            // It waits for another reason now: its person removed it there.
            FromHome::Waits(message) if matches!(self.link, Link::Held) => {
                vec![Out::Door(Door::Waits(message))]
            }
            FromHome::LetInRequest(request)
                if self.asks.is_some() && matches!(self.link, Link::Held) =>
            {
                let asked = device.keys.key().map(|key| key.kid()).zip(self.asks.take());
                let is_its = matches!(request.purpose, Purpose::LetIn { kid, attempt, .. }
                    if Some((kid, attempt)) == asked);
                if request.audience != *device.home {
                    let elsewhere = Unsigned::Elsewhere(request.audience);
                    return self.unsigned(&elsewhere, now);
                }
                if !is_its {
                    return self.unsigned(&Unsigned::Unasked, now);
                }
                vec![Out::Confirm(request)]
            }
            FromHome::Refused { class, message } if self.is_dialed() => {
                self.refused = Some((class, message));
                Vec::new()
            }
            FromHome::Answer { id, outcome } => self.answered(&id, outcome, device, now),
            FromHome::Ways(ways) if self.is_in() => vec![Out::Ways(Box::new(ways))],
            FromHome::Listed(is_its) if self.is_in() => vec![Out::Listed(is_its)],
            // The home closes on it.
            FromHome::Revoke { .. }
            | FromHome::SignInRequest(_)
            | FromHome::Challenge(_)
            | FromHome::Certificate(_)
            | FromHome::Admitted { .. }
            | FromHome::Standing(_)
            | FromHome::Waits(_)
            | FromHome::Refused { .. }
            | FromHome::LetInRequest(_)
            | FromHome::Listed(_)
            | FromHome::Ways(_)
            | FromHome::Stream(_)
            | FromHome::Event { .. } => Vec::new(),
        }
    }

    /// Whether the home that lets the device in is the one of `key`: the one that
    /// is known, or that showed itself as this channel opened. It is known by it
    /// from then on.
    fn is_its(&mut self, key: HomeKey) -> Option<Vec<Out>> {
        match (self.key, self.shown.take()) {
            (Some(known), _) => (known == key).then(Vec::new),
            (None, Some(shown)) if shown.is_of(&key).is_ok() => {
                self.key = Some(key);
                Some(vec![Out::Knows(key)])
            }
            (None, _) => None,
        }
    }

    /// The home issued a certificate. The next is asked for halfway through
    /// it, as long as it is by the home's own clock.
    fn certified(&mut self, certificate: &Certificate, now: Steady) {
        let terms = certificate.terms();
        let lasts = terms.expires_at - terms.not_before;
        (self.certifies, self.renews) = (None, Some(now + (lasts / 2).max(STEP_MS)));
    }

    /// Whether the device is let in, over the channel there is.
    pub fn is_in(&self) -> bool {
        matches!(self.link, Link::In { .. })
    }

    /// Says by which tunnel key the device would come by the home's link. It is
    /// said to a home that the device stands at.
    pub fn would_come_by(&self, own: PeerKey) -> Option<Out> {
        self.is_in().then(|| says(&FromDevice::Tunnel(own)))
    }

    /// Says that the device has the home's ways of this time.
    pub fn has_ways(&self, at: u64) -> Option<Out> {
        self.is_in().then(|| says(&FromDevice::HasWays(at)))
    }

    /// The home is gone to by another way from now on. The session was of the one
    /// before, where its home has it end.
    pub fn moves(&mut self) {
        self.session = Session::None { again: 0 };
    }

    /// The device is let in.
    fn enter(&mut self, now: Steady) -> Vec<Out> {
        self.link = Link::In { since: now };
        [Out::Stands].into_iter().chain(self.unlock(now)).collect()
    }

    // ----- The person's passkey, while the device waits.

    /// Whether the home is gone to, or has the device wait: a word of its person's
    /// reaches it.
    fn is_to_wait(&self) -> bool {
        let is_off = matches!(self.link, Link::Off | Link::Rests | Link::In { .. });
        self.client.is_none() && !is_off
    }

    /// Its person lets the device in themselves: the home is asked what they sign
    /// for that, now or as soon as it has the device wait again.
    pub fn asks_to_confirm(&mut self, device: &Device<'_>, now: Steady) -> Vec<Out> {
        // What was asked on this channel would be void by that.
        if !self.is_to_wait() || self.asks.is_some() {
            return Vec::new();
        }
        (self.asks, self.confirmed) = (Some(self.draw.bytes()), None);
        let mut out: Vec<Out> = self.confirms().into_iter().collect();
        out.extend(self.wake(device, now));
        out
    }

    /// Nothing is waited for from the home any more, nor brought to it: the next
    /// press asks anew.
    pub fn waits_for_nothing(&mut self) {
        (self.asks, self.confirmed) = (None, None);
    }

    /// They signed it. The home hears it now or as soon as it has the device wait
    /// again, which may have lost it while they were at the browser.
    pub fn confirmed(
        &mut self,
        answer: PasskeyAnswer,
        device: &Device<'_>,
        now: Steady,
    ) -> Vec<Out> {
        // A device that is locked brings it once it is open again.
        let rests = self.client.is_none() && matches!(self.link, Link::Rests);
        if !rests && !self.is_to_wait() {
            return Vec::new();
        }
        (self.asks, self.confirmed) = (None, Some(Box::new(answer)));
        let mut out: Vec<Out> = self.confirms().into_iter().collect();
        out.extend(self.wake(device, now));
        out
    }

    /// What its person's press has the device say while it waits, once on each
    /// channel.
    fn confirms(&mut self) -> Option<Out> {
        if !matches!(self.link, Link::Held) || self.is_brought {
            return None;
        }
        let said = match (&self.confirmed, self.asks) {
            (Some(answer), _) => {
                self.is_brought = true;
                FromDevice::LetInAnswer(answer.clone())
            }
            (None, Some(attempt)) => FromDevice::LetIn { attempt },
            (None, None) => return None,
        };
        Some(says(&said))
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
        let is_in = self.is_in();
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
    fn unlock_later(&mut self, now: Steady) {
        let again = now + self.unlocks.next(&*self.draw);
        self.session = Session::None { again };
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
                    self.unlock_later(now);
                    return Vec::new();
                };
                let lock = Challenge::lock(challenge.binding().clone(), session);
                let signed = proves(challenge, device, self.came)
                    .and_then(|proof| Ok((proof, proves(lock, device, self.came)?)));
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
                    self.unlock_later(now);
                    return Vec::new();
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
                self.unlock_later(now);
                Vec::new()
            }
            other => {
                self.session = other;
                Vec::new()
            }
        }
    }

    /// The home says that the session is over. The device asks for another,
    /// and after longer each time where the last did not hold.
    pub fn session_over(&mut self, now: Steady) {
        let Session::Open { since, .. } = self.session else {
            return;
        };
        if now >= since + SILENCE_MS {
            self.unlocks.reset();
        }
        self.unlock_later(now);
    }

    // ----- The end of a channel, and time.

    /// The socket closed, by what the home said of it where it said anything.
    pub fn closed(&mut self, why: Option<&Closed>, now: Steady) -> Vec<Out> {
        if !self.is_dialed() {
            return Vec::new();
        }
        let close = why.and_then(|it| Close::of(it.code));
        // What its person signed is good once, so the next press is theirs. What is said
        // to a hello is of neither.
        if matches!(self.link, Link::Held)
            && (self.is_brought || self.asks.is_some())
            && let Some((_, message)) = self.refused.take()
        {
            self.confirmed = None;
            self.told();
            return vec![Out::Door(Door::NotConfirmed(message))];
        }
        let least = match close {
            Some(Close::StandingEnded) => {
                self.client = None;
                return self.shut(Out::Revoked);
            }
            Some(Close::Unproven) => {
                if let Some((class, message)) = self.refused.take() {
                    self.client = None;
                    return self.shut(Out::Door(Door::Refused { class, message }));
                }
                // The home has let in no device of this key: it says hello.
                let told = self.lose(0, now);
                self.client = None;
                return told;
            }
            Some(Close::TryAgain) => comes_after(why),
            Some(Close::TooOld) => {
                self.dial_later(LATER_MS, now);
                return vec![Out::Door(Door::TooOld(Older::Host))];
            }
            Some(Close::Malformed) => LATER_MS,
            Some(Close::Renew | Close::Closing) | None => 0,
        };
        self.lose(least, now)
    }

    /// When `tick` has something to do, if nothing happens before.
    pub fn due(&self) -> Option<Steady> {
        match self.link {
            Link::Off | Link::Rests | Link::Held | Link::Told => None,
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
            Link::Off | Link::Rests | Link::Held | Link::Told => Vec::new(),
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
