// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A device's own channel, `/device/websocket`: one `cyfr-device/v1` message
//! to a text frame (`contracts/vectors/device.json`), and nothing else.
//!
//! The channel reads no cookie and lets nobody in by itself. A device the
//! home has no certificate of says hello, signs the home's sign-in request
//! with its own key, and is let in with its person or waits for them. One
//! that has a certificate connects under it, or asks for another, and
//! proves its key. Sanctum judges every one of these. After that the device
//! calls operations as its person, each through the Gate, for as long as
//! Sanctum lets it in and its certificate lasts. One that was let in by its
//! hello connects under the certificate that issued it over the same
//! channel, and one that is let in asks for another certificate there. Its
//! connection goes on through either: what it calls meanwhile is answered,
//! and what it unlocked stays.

use std::io;
use std::io::Cursor;
use std::pin::pin;
use std::sync::Arc;
use std::time::Duration;

use arca::{Store, WallTime};
use hyper::body::Bytes;
use prima::device::came;
use prima::device::cert::Certificate;
use prima::device::proof::LIFETIME_MS as PROOF_MS;
use prima::device::proof::Proof;
use prima::device::unlock::REFRESH_INTERVAL_MS;
use prima::device::wire::{self, Close, FromDevice, FromHome, Intent, Standing};
use prima::identity::grammar::Home as Address;
use prima::json::{self, Value};
use prima::link::PeerKey;
use prima::{CardId, Class, GateRejection, Ingress, Reason, Refusal};
use sanctum::{
    Asking, Client, DEVICES, Ends, Greeted, LetIn, PersonCaller, Proving, RawCall, Settled,
    Tracked, Waits,
};
use serde_json::value::RawValue;
use tokio::io::{AsyncRead, AsyncReadExt as _, AsyncWrite, BufReader};
use tokio::sync::{Semaphore, mpsc, watch};
use tokio::time::{Instant, sleep_until};

use crate::Home;
use crate::asking::Holder;
use crate::kernel::{BUSY, NOT_OFFERED};
use crate::places::Held;
use crate::right::{self, Last, REVOKED_WITHIN, WRITE_WITHIN};
use crate::socket::{self, Broken, Incoming, Reader};

/// Of an answer no message of a channel's holds.
const UNREADABLE: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("answer_unreadable"),
    "Something went wrong.",
);

/// How long a device that has proven nothing may take over its next step.
const UNPROVEN_WITHIN: Duration = Duration::from_millis(PROOF_MS);
/// How long a device has to answer what it was asked to sign: its person
/// may be asked for a PIN first.
const SIGNS_WITHIN: Duration = Duration::from_millis(prima::identity::sign_in::LIFETIME_MS);
/// How long a device waits on its channel for its person's answer. It says
/// hello again afterwards, and waits on.
const WAITS_WITHIN: Duration = Duration::from_secs(10 * 60);
/// How often a device that is let in is said to be there still, and asked
/// whether it is.
const REFRESH_EVERY: Duration = Duration::from_millis(REFRESH_INTERVAL_MS);
/// The most calls a device waits for at once.
const MAX_INTENTS: usize = 16;

const UNPROVEN: Refusal = Refusal::new(
    Class::Unauthenticated,
    Reason::new("device_unproven"),
    "The device hasn't proven its key on this connection",
);
const NO_CARD: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("confirmation_unreadable"),
    "That isn't a confirmation.",
);

/// Where a device's channel reached the home, and by what.
pub(crate) struct At {
    /// The home's address there.
    pub(crate) origin: String,
    pub(crate) ingress: Ingress,
    /// Where the device is, for its tries to be counted by.
    pub(crate) client: Client,
    /// The number of the connection, drawn as it began (`sanctum::Link::begins`).
    pub(crate) nth: u64,
    /// The installation it came through the link by.
    pub(crate) peer: Option<PeerKey>,
    /// The socket it came through the link over, which ends once the installation
    /// that holds it may hold it no more.
    pub(crate) tracked: Option<Tracked>,
    /// The installation is joining: it says hello, and connects under no
    /// certificate.
    pub(crate) joining: bool,
    /// The place the channel has: a stranger's until its device is let in,
    /// and one of the device's own from then on. It is given back once the
    /// channel's connection is gone.
    pub(crate) place: Option<Held>,
}

/// Why a channel ends: what the device is told, or nothing for one that is
/// gone already.
type Over = Option<Close>;

/// What a device that is let in may do until it is let in no more.
struct In {
    caller: PersonCaller,
    standing: Standing,
    /// It was let in by its hello over this channel, and has yet to connect
    /// under the certificate that issued it.
    greeted: bool,
    /// When it is let in no more: its person or the device is gone, or its
    /// certificate is at its end.
    ends: Ends,
}

/// What was heard of the device, or why no more is.
type Heard = Result<Incoming, Broken>;

struct Channel<W> {
    home: Arc<Home>,
    at: At,
    to: W,
    inbox: mpsc::Receiver<Heard>,
    /// The device's connection, from when Sanctum let it in: whatever comes
    /// of the channel after, its end closes this.
    within: Option<In>,
    /// When the channel is over, whatever is still to be said over it.
    last: Last,
    /// In how many seconds a device that tried too often may come again.
    retry_after_s: Option<u64>,
}

/// Carries a device's channel until either end closes it. `early` is what
/// came over it before it was a socket.
pub(crate) async fn carry<S>(home: Arc<Home>, stream: S, early: Bytes, at: At)
where
    S: AsyncRead + AsyncWrite + Send + Unpin + 'static,
{
    let (read, to) = tokio::io::split(stream);
    let mut reader = Reader::new(BufReader::new(Cursor::new(early).chain(read)));
    let (heard, inbox) = mpsc::channel(MAX_INTENTS);
    // Whoever reads loses their place when they stop, so one reads to the
    // end and hands on what there was.
    let reads = async {
        loop {
            let next = reader.next().await;
            let over = next.is_err();
            if heard.send(next).await.is_err() || over {
                return;
            }
        }
    };
    let mut channel = Channel {
        home,
        at,
        to,
        inbox,
        within: None,
        last: Last::default(),
        retry_after_s: None,
    };
    let works = async {
        let ends = channel.works().await;
        // The sessions it unlocked end with its last channel, whether or
        // not the device still hears that this one closes.
        if let Some(within) = channel.within.take() {
            let _ = channel.home.sanctum.devices().closed(&within.caller).await;
        }
        channel.last.leaves(WRITE_WITHIN);
        if let Some(why) = ends {
            // Whoever tried too often is told when to come again, as the
            // device reads it.
            let later = channel
                .retry_after_s
                .filter(|_| why.code() == Close::TryAgain.code());
            let reason = later.map(wire::rate_limited);
            let reason = reason.as_deref().unwrap_or_default();
            let closed = socket::close_with(&mut channel.to, why.code(), reason);
            let _ = right::takes(closed, None, &channel.last).await;
        }
    };
    let (mut reads, mut works) = (pin!(reads), pin!(works));
    tokio::select! {
        () = &mut works => {}
        () = &mut reads => works.await,
    }
}

/// What a refusal closes the channel of a device that proved nothing with.
fn closes(why: &Refusal) -> Close {
    match why.class {
        Class::Stale => Close::Renew,
        Class::Unavailable | Class::RateLimited | Class::Timeout | Class::Internal => {
            Close::TryAgain
        }
        _ => Close::Unproven,
    }
}

/// Whether the home speaks anything that a device does which reads as far as
/// `reads`. One it has nothing in common with is told so as its channel closes.
fn speaks_with(reads: u64) -> Result<(), Over> {
    came::spoken(reads)
        .map(drop)
        .map_err(|_| Some(Close::TooOld))
}

/// `rejection` as the members an answer's error has.
fn error_of(rejection: &GateRejection) -> json::Members {
    let written = serde_json::to_string(rejection).unwrap_or_default();
    let read = json::read(written.as_bytes()).ok();
    let members = read.as_ref().and_then(Value::as_object).cloned();
    members.unwrap_or_default()
}

impl<W: AsyncWrite + Unpin> Channel<W> {
    fn devices(&self) -> sanctum::Devices {
        let devices = self.home.sanctum.devices();
        let devices = devices.at(self.at.client).over(self.at.nth);
        match self.at.peer {
            Some(peer) => devices.through(peer),
            None => devices,
        }
    }

    /// Takes the connection Sanctum began for the device as the channel's
    /// own, before anything is said of it. The installation it came
    /// through is its person's from here on. A device that has as many
    /// channels as it may comes back once it has one less.
    fn holds(&mut self, let_in: &LetIn, greeted: bool) -> Result<(), Over> {
        let Some(device) = let_in.caller.device() else {
            return Err(Some(Close::Unproven));
        };
        // From here on its end closes that connection.
        self.within = Some(In {
            caller: let_in.caller.clone(),
            standing: let_in.standing.clone(),
            greeted,
            ends: device.ends(self.home.sanctum.store()),
        });
        let device = Holder::Device(let_in.standing.client_id.as_str().to_owned());
        let Some(place) = self.home.holders.socket(&device) else {
            return Err(Some(Close::TryAgain));
        };
        self.at.place = Some(place);
        if let Some(tracked) = &self.at.tracked {
            tracked.let_in();
        }
        Ok(())
    }

    /// What a refusal closes the channel with. Whoever tried too often is
    /// told when the home counts anew.
    fn closes(&mut self, why: &Refusal) -> Close {
        if why.class == Class::RateLimited {
            let now = self.home.sanctum.store().now();
            self.retry_after_s = Some(sanctum::retry_after_s(now));
        }
        closes(why)
    }

    async fn says(&mut self, message: &FromHome) -> io::Result<()> {
        let text = json::write(&message.to_json());
        let (ends, store) = (self.ends(), self.home.sanctum.store());
        let said = socket::say(&mut self.to, &text);
        takes(said, ends.as_ref(), store, &self.last).await
    }

    /// Sends a device's ping back, or says why the channel is gone.
    async fn pongs(&mut self, ping: &[u8]) -> Result<(), Over> {
        let (ends, store) = (self.ends(), self.home.sanctum.store());
        let ponged = socket::pong(&mut self.to, ping);
        let ponged = takes(ponged, ends.as_ref(), store, &self.last).await;
        ponged.map_err(|_| None)
    }

    /// Asks the device whether it is there.
    async fn pings(&mut self) -> io::Result<()> {
        let (ends, store) = (self.ends(), self.home.sanctum.store());
        let asked = socket::ping(&mut self.to);
        takes(asked, ends.as_ref(), store, &self.last).await
    }

    /// When the device is let in no more, once it is.
    fn ends(&self) -> Option<Ends> {
        self.within.as_ref().map(|within| within.ends.clone())
    }

    /// The next thing a device sends, for as long as `within` lasts, the
    /// home takes anything new and the installation the channel came
    /// through may hold it. Whoever stops waiting for it loses nothing.
    async fn heard_within(&mut self, within: Instant) -> Result<Incoming, Over> {
        let closing = self.home.closing();
        let heard = tokio::select! {
            heard = self.inbox.recv() => heard,
            () = sleep_until(within) => return Err(Some(Close::Unproven)),
            () = closing.cancelled() => return Err(Some(Close::Closing)),
            () = ended(self.at.tracked.as_mut()) => return Err(Some(Close::StandingEnded)),
        };
        match heard {
            Some(Ok(heard)) => Ok(heard),
            Some(Err(Broken::Cut)) | None => Err(None),
            // What came is no WebSocket's, or more than a message holds.
            Some(Err(Broken::Refused(_))) => Err(Some(Close::Malformed)),
        }
    }

    /// The next message of the device's within that time, read as one.
    async fn hears_within(&mut self, within: Instant) -> Result<FromDevice, Over> {
        loop {
            match self.heard_within(within).await? {
                Incoming::Text(text) => return read(&text).ok_or(Some(Close::Malformed)),
                Incoming::Ping(ping) => self.pongs(&ping).await?,
                Incoming::Pong => {}
                Incoming::Close => return Err(None),
            }
        }
    }

    /// What a device answers that was asked to sign for `home`. One that
    /// leaves instead is told of.
    async fn hears_signed(&mut self, within: Instant, home: &Address) -> Result<FromDevice, Over> {
        let heard = self.hears_within(within).await;
        if let Err(None) = heard {
            self.home.is_left_unsigned(home);
        }
        heard
    }

    /// Tells a device that is not let in why, and closes its channel.
    async fn refuses(&mut self, why: &Refusal) -> Over {
        let refused = FromHome::Refused {
            class: why.class,
            message: why.message.to_string(),
        };
        let _ = self.says(&refused).await;
        Some(self.closes(why))
    }

    /// The whole of a channel, and why it ends.
    async fn works(&mut self) -> Over {
        match self.lets_in().await {
            Ok(()) => self.serves().await,
            Err(ends) => ends,
        }
    }

    /// The first exchange of a channel: a hello and its answer, or a
    /// connection or a renewal and its proof.
    async fn lets_in(&mut self) -> Result<(), Over> {
        let within = Instant::now() + UNPROVEN_WITHIN;
        loop {
            let (origin, ingress) = (self.at.origin.clone(), self.at.ingress);
            match self.hears_within(within).await? {
                FromDevice::Hello(hello) => {
                    speaks_with(hello.reads)?;
                    let asking = match self.devices().hello(&origin, ingress, *hello) {
                        Ok(asking) => asking,
                        Err(why) => return Err(self.refuses(&why).await),
                    };
                    return self.signs_in(asking).await;
                }
                // An installation that is only joining has no certificate
                // the home would take.
                FromDevice::Connect { .. } | FromDevice::Renew { .. } if self.at.joining => {
                    return Err(Some(Close::Unproven));
                }
                FromDevice::Connect {
                    client_id,
                    certificate,
                    reads,
                } => {
                    speaks_with(reads)?;
                    let (devices, by) = (self.devices(), (&client_id, reads));
                    let asked = devices.connect(&origin, ingress, by, *certificate);
                    return self.proves(asked.await).await;
                }
                FromDevice::Renew {
                    client_id, reads, ..
                } => {
                    speaks_with(reads)?;
                    let (devices, by) = (self.devices(), (&client_id, reads));
                    return self.proves(devices.renew(&origin, ingress, by).await).await;
                }
                // It is answered, and the channel waits on for a proof.
                FromDevice::Intent(intent) => {
                    let answer = FromHome::Answer {
                        id: intent.id,
                        outcome: Err(error_of(&UNPROVEN.into())),
                    };
                    self.says(&answer).await.map_err(|_| None)?;
                }
                FromDevice::SignInAnswer(_)
                | FromDevice::LetIn
                | FromDevice::LetInAnswer(_)
                | FromDevice::Proof(_)
                | FromDevice::Tunnel(_)
                | FromDevice::HasWays(_)
                | FromDevice::Capabilities(_) => return Err(Some(Close::Unproven)),
            }
        }
    }

    /// Asks a device that said hello to sign in, and lets it in with its
    /// person or once they have signed for it.
    async fn signs_in(&mut self, asking: Asking) -> Result<(), Over> {
        let request = FromHome::SignInRequest(Box::new(asking.request().clone()));
        self.says(&request).await.map_err(|_| None)?;
        let within = Instant::now() + SIGNS_WITHIN;
        let audience = &asking.request().audience;
        let FromDevice::SignInAnswer(answer) = self.hears_signed(within, audience).await? else {
            return Err(Some(Close::Unproven));
        };
        let let_in = match self.devices().answer(asking, &answer).await {
            Ok(Greeted::LetIn(let_in)) => *let_in,
            Ok(Greeted::Waits(mut waits)) => {
                self.takes_a_place(&waits).await?;
                self.waits(&mut waits).await?
            }
            Err(why) => return Err(self.refuses(&why).await),
        };
        // It knows the home by this key from here on, or knew it already.
        let home_key = match self.home.sanctum.home_proof().home_key().await {
            Ok(home_key) => home_key,
            Err(why) => return Err(self.refuses(&why).await),
        };
        self.holds(&let_in, true)?;
        let admitted = match let_in.certificate {
            Some(certificate) => FromHome::Admitted {
                client_id: let_in.standing.client_id.clone(),
                certificate,
                standing: let_in.standing,
                home_key,
            },
            None => FromHome::Standing(let_in.standing),
        };
        self.says(&admitted).await.map_err(|_| None)
    }

    /// Has a device that waits by the link take a place among its person's, or
    /// another once they refused it, where there is one.
    async fn takes_a_place(&mut self, waits: &Waits) -> Result<(), Over> {
        let tracked = self.at.tracked.as_ref();
        match tracked.map(|tracked| tracked.waits(waits)) {
            Some(Err(why)) => Err(self.refuses(&why).await),
            Some(Ok(())) | None => Ok(()),
        }
    }

    /// Waits until the person of a device that waits has let it in there, which
    /// is told why it is not. The device asks what they sign and says what they
    /// signed, and nothing else meanwhile. After a while it says hello again: what
    /// it asked for last is good then too.
    async fn waits(&mut self, waits: &mut Waits) -> Result<LetIn, Over> {
        self.says(&FromHome::Waits(waits.message.clone()))
            .await
            .map_err(|_| None)?;
        let mut within = Instant::now() + WAITS_WITHIN;
        let mut changed = self.home.sanctum.store().signal(DEVICES);
        loop {
            // What happens from here on is heard below.
            changed.borrow_and_update();
            match self.home.sanctum.devices().settled(waits).await {
                Ok(Settled::LetIn(let_in)) => return Ok(*let_in),
                Ok(Settled::Waits) => {}
                Ok(Settled::Refused) => {
                    self.takes_a_place(waits).await?;
                    let told = FromHome::Waits(waits.message.clone());
                    self.says(&told).await.map_err(|_| None)?;
                }
                Err(why) => return Err(self.refuses(&why).await),
            }
            match self.changes_within(&mut changed, within).await {
                Ok(None) => {}
                Ok(Some(Incoming::Ping(ping))) => self.pongs(&ping).await?,
                Ok(Some(Incoming::Pong)) => {}
                Ok(Some(Incoming::Close)) => return Err(None),
                Ok(Some(Incoming::Text(text))) => match read(&text) {
                    Some(FromDevice::LetIn) => {
                        self.asks_to_sign(waits).await?;
                        within = within.max(Instant::now() + SIGNS_WITHIN);
                    }
                    Some(FromDevice::LetInAnswer(answer)) => {
                        let devices = self.home.sanctum.devices();
                        if let Err(why) = devices.confirmed(waits, *answer).await {
                            return Err(self.refuses(&why).await);
                        }
                    }
                    // Nothing else is its to say until it is let in.
                    Some(_) => return Err(Some(Close::Unproven)),
                    None => return Err(Some(Close::Malformed)),
                },
                Err(Some(Close::Unproven)) => return Err(Some(Close::TryAgain)),
                Err(ends) => return Err(ends),
            }
        }
    }

    /// Gives a device that waits what its person signs to let it in.
    async fn asks_to_sign(&mut self, waits: &Waits) -> Result<(), Over> {
        match self.home.sanctum.devices().asked(waits).await {
            Ok(request) => {
                let request = FromHome::LetInRequest(Box::new(request));
                self.says(&request).await.map_err(|_| None)
            }
            Err(why) => Err(self.refuses(&why).await),
        }
    }

    /// What a device that waits sends next, or none once a device stands
    /// otherwise than it did.
    async fn changes_within(
        &mut self,
        changed: &mut watch::Receiver<u64>,
        within: Instant,
    ) -> Result<Option<Incoming>, Over> {
        tokio::select! {
            _ = changed.changed() => Ok(None),
            heard = self.heard_within(within) => heard.map(Some),
        }
    }

    /// Gives a device the challenge Sanctum asks it to answer, which it has
    /// only so long for.
    async fn challenges(
        &mut self,
        asked: Result<Proving, Refusal>,
    ) -> Result<(Proving, Instant), Over> {
        let proving = match asked {
            Ok(proving) => proving,
            Err(why) => return Err(Some(self.closes(&why))),
        };
        let challenge = FromHome::Challenge(Box::new(proving.challenge().clone()));
        self.says(&challenge).await.map_err(|_| None)?;
        Ok((proving, Instant::now() + UNPROVEN_WITHIN))
    }

    /// Asks a device that is not let in yet to prove its key, and lets in
    /// one that does. Nothing else is its to say meanwhile.
    async fn proves(&mut self, asked: Result<Proving, Refusal>) -> Result<(), Over> {
        let (proving, within) = self.challenges(asked).await?;
        let home = &proving.challenge().binding().home;
        let FromDevice::Proof(proof) = self.hears_signed(within, home).await? else {
            return Err(Some(Close::Unproven));
        };
        self.proven(proving, &proof).await
    }

    /// Lets in a device that answered its challenge, and tells it how it
    /// stands, after the certificate it was issued if it asked for one.
    async fn proven(&mut self, proving: Proving, proof: &Proof) -> Result<(), Over> {
        let let_in = match self.devices().proven(proving, proof).await {
            Ok(let_in) => let_in,
            Err(why) => return Err(Some(self.closes(&why))),
        };
        self.holds(&let_in, false)?;
        self.stands(let_in.certificate, let_in.standing).await
    }

    /// Takes the proof of a device that is let in and proved its key again.
    /// Its connection goes on as it was, under the certificate it stands
    /// under now: what it asked meanwhile is answered, and what it unlocked
    /// stays.
    async fn proven_again(
        &mut self,
        caller: &PersonCaller,
        proving: Proving,
        proof: &Proof,
    ) -> Result<(), Over> {
        let devices = self.home.sanctum.devices();
        let stands = match devices.proven_again(caller, proving, proof).await {
            Ok(stands) => stands,
            Err(why) => return Err(Some(self.closes(&why))),
        };
        if let Some(within) = &mut self.within {
            within.standing = stands.standing.clone();
            within.greeted = false;
        }
        self.stands(stands.certificate, stands.standing).await
    }

    /// Tells a device how it stands, after the certificate it was issued if
    /// it was issued one.
    async fn stands(
        &mut self,
        certificate: Option<Box<Certificate>>,
        standing: Standing,
    ) -> Result<(), Over> {
        if let Some(certificate) = certificate {
            let issued = FromHome::Certificate(certificate);
            self.says(&issued).await.map_err(|_| None)?;
        }
        let standing = FromHome::Standing(standing);
        self.says(&standing).await.map_err(|_| None)
    }

    /// Answers what a device that is let in asks, until it is let in no
    /// more, its certificate has run out, or either end closes. A device
    /// that asked to prove its key again is answered meanwhile. A challenge
    /// it does not answer in time is forgotten, and it goes on under the
    /// certificate it has.
    async fn serves(&mut self) -> Over {
        let (answers, mut answered) = mpsc::channel::<FromHome>(MAX_INTENTS);
        let calls = Arc::new(Semaphore::new(MAX_INTENTS));
        // One that may take authority away is not refused where so many wait:
        // it waits for the one of its kind before it.
        let takes_away = Arc::new(Semaphore::new(1));
        let closing = self.home.closing();
        let store = self.home.sanctum.store().clone();
        // How the home is reached comes first of all, and each time it changes.
        let mut ways = self.home.sanctum.ways().changed();
        ways.mark_changed();
        let mut last_told = None;
        let mut refresh = Instant::now() + REFRESH_EVERY;
        let mut last_heard = Instant::now();
        let mut proving: Option<(Proving, Instant)> = None;
        // The last moment of whatever this channel says is set as its right is
        // over, and what waits then is not said.
        loop {
            let within = self.within.as_ref()?;
            let (caller, greeted) = (within.caller.clone(), within.greeted);
            let own = within.standing.client_id.clone();
            let ends = within.ends.clone();
            let unproven = proving.as_ref().map(|(_, within)| *within);
            // What ends it comes before what it still has to do, and what it
            // answers before what else it is asked.
            let next = tokio::select! {
                biased;
                () = right::over(&store, &ends) => Next::Ends(why_over(&ends, store.now())),
                () = ended(self.at.tracked.as_mut()) => Next::Ends(Close::StandingEnded),
                () = closing.cancelled() => Next::Ends(Close::Closing),
                () = sleep_until(refresh) => Next::Refresh,
                () = reached_at(unproven) => Next::Unproven,
                Ok(()) = ways.changed() => Next::Ways,
                Some(answer) = answered.recv() => Next::Answer(answer),
                heard = self.inbox.recv() => Next::Heard(heard),
            };
            match next {
                Next::Heard(Some(Ok(Incoming::Text(text)))) => {
                    last_heard = Instant::now();
                    let devices = self.devices();
                    let asked = match read(&text) {
                        Some(FromDevice::Intent(intent)) => {
                            let waits = (&calls, &takes_away);
                            let called = self.calls(&caller, *intent, waits, &answers);
                            if called.await.is_err() {
                                return None;
                            }
                            continue;
                        }
                        // By which installation it would come through the link.
                        Some(FromDevice::Tunnel(key)) => {
                            let listed = devices.tunnel(&caller, key).await;
                            // One that it has left for another is told nothing of
                            // whose that is: it comes again, or has done so.
                            let Ok(is_its) = listed else {
                                return Some(Close::TryAgain);
                            };
                            if self.says(&FromHome::Listed(is_its)).await.is_err() {
                                return None;
                            }
                            continue;
                        }
                        Some(FromDevice::HasWays(at)) => {
                            devices.has_ways(&caller, at);
                            continue;
                        }
                        // What it can do is its own to say, and asks nothing.
                        Some(FromDevice::Capabilities(_)) => continue,
                        Some(FromDevice::Proof(proof)) => {
                            // One that comes after its challenge was
                            // forgotten proves nothing, and ends nothing.
                            let Some((asked, _)) = proving.take() else {
                                continue;
                            };
                            match self.proven_again(&caller, asked, &proof).await {
                                Ok(()) => continue,
                                Err(ends) => return ends,
                            }
                        }
                        // It proves its key again as the device it is here,
                        // and as no other.
                        Some(
                            FromDevice::Renew { client_id, .. }
                            | FromDevice::Connect { client_id, .. },
                        ) if client_id != own => return Some(Close::Unproven),
                        Some(
                            FromDevice::Renew { reads, .. } | FromDevice::Connect { reads, .. },
                        ) if speaks_with(reads).is_err() => return Some(Close::TooOld),
                        Some(FromDevice::Renew { reads, .. }) => {
                            devices.again(&caller, None, reads).await
                        }
                        Some(FromDevice::Connect {
                            certificate, reads, ..
                        }) if greeted => devices.again(&caller, Some(*certificate), reads).await,
                        Some(
                            FromDevice::Hello(_)
                            | FromDevice::SignInAnswer(_)
                            | FromDevice::LetIn
                            | FromDevice::LetInAnswer(_)
                            | FromDevice::Connect { .. },
                        )
                        | None => return Some(Close::Malformed),
                    };
                    // The last challenge it was given is the one it answers.
                    match self.challenges(asked).await {
                        Ok(asked) => proving = Some(asked),
                        Err(ends) => return ends,
                    }
                }
                Next::Heard(Some(Ok(Incoming::Ping(ping)))) => {
                    last_heard = Instant::now();
                    if let Err(ends) = self.pongs(&ping).await {
                        return ends;
                    }
                }
                Next::Heard(Some(Ok(Incoming::Pong))) => last_heard = Instant::now(),
                Next::Heard(Some(Ok(Incoming::Close) | Err(Broken::Cut)) | None) => return None,
                Next::Heard(Some(Err(Broken::Refused(_)))) => return Some(Close::Malformed),
                Next::Answer(answer) => {
                    if self.says(&answer).await.is_err() {
                        return None;
                    }
                }
                Next::Unproven => proving = None,
                Next::Ways => match self.home.sanctum.ways().told().await {
                    Ok(told) if last_told.as_ref() == Some(&told) => {}
                    Ok(told) => {
                        last_told = Some(told.clone());
                        if self.says(&FromHome::Ways(told)).await.is_err() {
                            return None;
                        }
                    }
                    // A device that was told nothing keeps the ways it has, and
                    // hears of them as it comes again.
                    Err(why) => return Some(self.closes(&why)),
                },
                Next::Ends(Close::StandingEnded) => return self.revokes().await,
                Next::Ends(why) => {
                    if why == Close::Renew {
                        self.last.leaves(REVOKED_WITHIN);
                    }
                    return Some(why);
                }
                Next::Refresh => {
                    // A device nothing was heard of for two of these is gone.
                    if last_heard.elapsed() >= 2 * REFRESH_EVERY {
                        return None;
                    }
                    refresh = Instant::now() + REFRESH_EVERY;
                    let devices = self.home.sanctum.devices();
                    let refreshed = devices.refresh(&caller).await;
                    if refreshed.is_err_and(|why| why.class == Class::Unauthenticated) {
                        return self.revokes().await;
                    }
                    if self.pings().await.is_err() {
                        return None;
                    }
                }
            }
        }
    }

    /// Tells a device that it is let in no more, and closes its channel. One
    /// that takes nothing is told nothing more.
    async fn revokes(&mut self) -> Over {
        self.last.leaves(REVOKED_WITHIN);
        if let Some(within) = &self.within {
            let revoked = FromHome::Revoke {
                client_id: within.standing.client_id.clone(),
                grant_id: None,
            };
            self.says(&revoked).await.ok()?;
        }
        Some(Close::StandingEnded)
    }

    /// Makes the call a device asks for, as its person, and answers it by
    /// its id once the Gate has. A device that waits for too many is told
    /// so at once. Fails where the device takes nothing more.
    async fn calls(
        &mut self,
        caller: &PersonCaller,
        intent: Intent,
        (calls, takes_away): (&Arc<Semaphore>, &Arc<Semaphore>),
        answers: &mpsc::Sender<FromHome>,
    ) -> io::Result<()> {
        let Intent {
            id,
            operation,
            args,
            confirmation,
        } = intent;
        let refused = |why: Refusal| FromHome::Answer {
            id: id.clone(),
            outcome: Err(error_of(&why.into())),
        };
        let confirmation = confirmation.map(|card| CardId::parse(card.as_str()));
        let Ok(confirmation) = confirmation.transpose() else {
            return self.says(&refused(NO_CARD)).await;
        };
        if !self.home.is_called_by_a_socket(&operation) {
            return self.says(&refused(NOT_OFFERED)).await;
        }
        let args = RawValue::from_string(json::write(&Value::Object(args)));
        let args = args.unwrap_or_else(|_| RawValue::NULL.to_owned());
        let raw = RawCall {
            confirmation,
            ..RawCall::new(args.into())
        };
        let caller = sanctum::Caller::from(caller.clone());
        let (mut one, mut beyond) = (calls.clone().try_acquire_owned().ok(), None);
        if one.is_none() {
            let gate = self.home.sanctum.gate();
            if !gate.only_takes_away(&caller, &operation, &raw).await {
                return self.says(&refused(BUSY)).await;
            }
            beyond = takes_away.clone().acquire_owned().await.ok();
        }
        let (home, answers) = (self.home.clone(), answers.clone());
        let work = async move {
            let gate = home.sanctum.gate();
            let outcome = match gate.dispatch(&caller, operation, raw).await {
                Ok(answered) => json::read(answered.answer.get().as_bytes())
                    .map_err(|_| error_of(&UNREADABLE.into())),
                Err(why) => Err(error_of(&why)),
            };
            // The next of its kind may be what the channel waits for before it
            // takes this answer.
            drop(beyond.take());
            // A channel that is gone hears of nothing.
            let _ = answers.send(FromHome::Answer { id, outcome }).await;
            drop(one.take());
        };
        self.home.tasks.effect("device.intent", Box::pin(work));
        Ok(())
    }
}

/// The message of a device's that `text` is, or none.
fn read(text: &str) -> Option<FromDevice> {
    FromDevice::read(&json::read(text.as_bytes()).ok()?).ok()
}

/// What a channel of a device that is let in does next.
enum Next {
    Heard(Option<Heard>),
    Answer(FromHome),
    Ends(Close),
    /// The challenge it was given went unanswered for too long.
    Unproven,
    /// How the home is reached is to be told.
    Ways,
    Refresh,
}

/// Why a device whose right has come to `ends` is let in no more.
fn why_over(ends: &Ends, now: WallTime) -> Close {
    match ends.expires_at() {
        Some(at) if now >= at => Close::Renew,
        _ => Close::StandingEnded,
    }
}

/// Has a device take what `write` writes. Once it is let in no more, as `ends`
/// says, `last` is a moment away, for this and all that is still to be said.
async fn takes(
    write: impl Future<Output = io::Result<()>>,
    ends: Option<&Ends>,
    store: &Store,
    last: &Last,
) -> io::Result<()> {
    let ends = async {
        match ends {
            Some(ends) => right::over(store, ends).await,
            None => std::future::pending().await,
        }
        last.leaves(REVOKED_WITHIN);
        std::future::pending().await
    };
    tokio::select! {
        took = right::takes(write, None, last) => took,
        never = ends => never,
    }
}

/// Ready at `at`, and never for none.
async fn reached_at(at: Option<Instant>) {
    match at {
        Some(at) => sleep_until(at).await,
        None => std::future::pending().await,
    }
}

/// Ready once the installation a channel came through may hold it no more,
/// and never for one that came by no installation.
async fn ended(tracked: Option<&mut Tracked>) {
    match tracked {
        Some(tracked) => tracked.ended().await,
        None => std::future::pending().await,
    }
}
