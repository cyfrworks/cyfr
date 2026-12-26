// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A device's own channel, `/device/websocket`: one `cyfr-device/v1` message
//! to a text frame (`tests/fixtures/device.json`), and nothing else.
//!
//! The channel reads no cookie and lets nobody in by itself. A device the
//! home has no certificate of says hello, signs the home's sign-in request
//! with its own key, and is let in with its person or waits for them. One
//! that has a certificate connects under it, or asks for another, and
//! proves its key. Sanctum judges every one of these. After that the device
//! calls operations as its person, each through the Gate, for as long as
//! Sanctum lets it in and its certificate lasts.

use std::io;
use std::io::Cursor;
use std::pin::pin;
use std::sync::Arc;
use std::time::Duration;

use hyper::body::Bytes;
use prima::json::{self, Value};
use prima::link::PeerKey;
use prima::{CardId, Class, GateRejection, Ingress, Reason, Refusal};
use sanctum::device::Id;
use sanctum::device::proof::LIFETIME_MS as PROOF_MS;
use sanctum::device::unlock::REFRESH_INTERVAL_MS;
use sanctum::device::wire::{Close, FromDevice, FromHome, Intent, Standing};
use sanctum::{Asking, DEVICES, Greeted, LetIn, PersonCaller, Proving, RawCall, Tracked, Waits};
use serde_json::value::RawValue;
use tokio::io::{AsyncRead, AsyncReadExt as _, AsyncWrite, BufReader};
use tokio::sync::{Semaphore, mpsc, watch};
use tokio::time::{Instant, sleep_until, timeout};

use crate::Home;
use crate::kernel::BUSY;
use crate::router::UNREADABLE;
use crate::socket::{self, Broken, Incoming, Reader};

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
/// How long the other side may take to take one thing that is said.
const WRITE_WITHIN: Duration = Duration::from_secs(20);
/// The most calls a device waits for at once.
const MAX_INTENTS: usize = 16;

const UNPROVEN: Refusal = Refusal::new(
    Class::Unauthenticated,
    Reason::new("device_unproven"),
    "The device has not proven its key on this connection",
);
const NO_CARD: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("confirmation_unreadable"),
    "That is no confirmation.",
);

/// Where a device's channel reached the home, and by what.
pub(crate) struct At {
    /// The home's address there.
    pub(crate) origin: String,
    pub(crate) ingress: Ingress,
    /// The installation it came through the link by.
    pub(crate) peer: Option<PeerKey>,
    /// What ends the channel once that installation may hold it no more.
    pub(crate) tracked: Option<Tracked>,
    /// The installation is joining: it says hello, and connects under no
    /// certificate.
    pub(crate) joining: bool,
}

/// Why a channel ends: what the device is told, or nothing for one that is
/// gone already.
type Ends = Option<Close>;

/// What a device that is let in may do until it is let in no more.
struct In {
    caller: PersonCaller,
    standing: Standing,
}

/// What was heard of the device, or why no more is.
type Heard = Result<Incoming, Broken>;

struct Channel<W> {
    home: Arc<Home>,
    at: At,
    to: W,
    inbox: mpsc::Receiver<Heard>,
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
    };
    let works = async {
        let (let_in, ends) = channel.works().await;
        if let Some(why) = ends {
            let closed = socket::close_with(&mut channel.to, why.code());
            let _ = timeout(WRITE_WITHIN, closed).await;
        }
        if let Some(let_in) = let_in {
            // The sessions it unlocked end with its last channel.
            let _ = channel.home.sanctum.devices().closed(&let_in.caller).await;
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
        match self.at.peer {
            Some(peer) => devices.through(peer),
            None => devices,
        }
    }

    async fn says(&mut self, message: &FromHome) -> io::Result<()> {
        let text = json::write(&message.to_json());
        let said = socket::say(&mut self.to, &text);
        timeout(WRITE_WITHIN, said)
            .await
            .unwrap_or_else(|_| Err(io::ErrorKind::TimedOut.into()))
    }

    /// Sends a device's ping back, or says why the channel is gone.
    async fn pongs(&mut self, ping: &[u8]) -> Result<(), Ends> {
        let ponged = socket::pong(&mut self.to, ping);
        match timeout(WRITE_WITHIN, ponged).await {
            Ok(Ok(())) => Ok(()),
            Ok(Err(_)) | Err(_) => Err(None),
        }
    }

    /// The next thing a device sends, for as long as `within` lasts, the
    /// home takes anything new and the installation the channel came
    /// through may hold it. Whoever stops waiting for it loses nothing.
    async fn heard_within(&mut self, within: Instant) -> Result<Incoming, Ends> {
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
    async fn hears_within(&mut self, within: Instant) -> Result<FromDevice, Ends> {
        loop {
            match self.heard_within(within).await? {
                Incoming::Text(text) => return read(&text).ok_or(Some(Close::Malformed)),
                Incoming::Ping(ping) => self.pongs(&ping).await?,
                Incoming::Pong => {}
                Incoming::Close => return Err(None),
            }
        }
    }

    /// Tells a device that is not let in why, and closes its channel.
    async fn refuses(&mut self, why: &Refusal) -> Ends {
        let refused = FromHome::Refused {
            class: why.class,
            message: why.message.to_string(),
        };
        let _ = self.says(&refused).await;
        Some(closes(why))
    }

    /// The whole of a channel: who was let in over it, if anyone was, and
    /// why it ends.
    async fn works(&mut self) -> (Option<In>, Ends) {
        let let_in = match self.lets_in().await {
            Ok(let_in) => let_in,
            Err(ends) => return (None, ends),
        };
        // The installation it came through is its person's from here on.
        if let Some(tracked) = &self.at.tracked {
            tracked.let_in();
        }
        let mut within = In {
            caller: let_in.caller,
            standing: let_in.standing,
        };
        let ends = self.serves(&mut within).await;
        (Some(within), ends)
    }

    /// The first exchange of a channel: a hello and its answer, or a
    /// connection or a renewal and its proof.
    async fn lets_in(&mut self) -> Result<LetIn, Ends> {
        let within = Instant::now() + UNPROVEN_WITHIN;
        loop {
            let (origin, ingress) = (self.at.origin.clone(), self.at.ingress);
            match self.hears_within(within).await? {
                FromDevice::Hello(hello) => {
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
                } => {
                    let devices = self.devices();
                    let asked = devices.connect(&origin, ingress, &client_id, *certificate);
                    let proving = asked.await.map_err(|why| closes(&why))?;
                    let let_in = self.proves(proving).await?;
                    self.stands(&let_in).await?;
                    return Ok(let_in);
                }
                FromDevice::Renew { client_id, .. } => {
                    let asked = self.devices().renew(&origin, ingress, &client_id).await;
                    let proving = asked.map_err(|why| closes(&why))?;
                    let let_in = self.proves(proving).await?;
                    self.stands(&let_in).await?;
                    return Ok(let_in);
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
                | FromDevice::Proof(_)
                | FromDevice::Capabilities(_) => return Err(Some(Close::Unproven)),
            }
        }
    }

    /// Asks a device that said hello to sign in, and lets it in with its
    /// person or once they have answered for it.
    async fn signs_in(&mut self, asking: Asking) -> Result<LetIn, Ends> {
        let request = FromHome::SignInRequest(Box::new(asking.request().clone()));
        self.says(&request).await.map_err(|_| None)?;
        let within = Instant::now() + SIGNS_WITHIN;
        let FromDevice::SignInAnswer(answer) = self.hears_within(within).await? else {
            return Err(Some(Close::Unproven));
        };
        let let_in = match self.devices().answer(asking, &answer).await {
            Ok(Greeted::LetIn(let_in)) => *let_in,
            Ok(Greeted::Waits(waits)) => self.waits(&waits).await?,
            Err(why) => return Err(self.refuses(&why).await),
        };
        let admitted = match let_in.certificate.clone() {
            Some(certificate) => FromHome::Admitted {
                client_id: let_in.standing.client_id.clone(),
                certificate,
                standing: let_in.standing.clone(),
            },
            None => FromHome::Standing(let_in.standing.clone()),
        };
        self.says(&admitted).await.map_err(|_| None)?;
        Ok(let_in)
    }

    /// Waits until the person of a device that waits has answered for it.
    /// The device says nothing meanwhile, and after a while says hello
    /// again.
    async fn waits(&mut self, waits: &Waits) -> Result<LetIn, Ends> {
        let within = Instant::now() + WAITS_WITHIN;
        let mut changed = self.home.sanctum.store().signal(DEVICES);
        loop {
            // What happens from here on is heard below.
            changed.borrow_and_update();
            match self.home.sanctum.devices().settled(waits).await {
                Ok(Some(let_in)) => return Ok(let_in),
                Ok(None) => {}
                Err(why) => return Err(self.refuses(&why).await),
            }
            match self.changes_within(&mut changed, within).await {
                Ok(None) => {}
                Ok(Some(Incoming::Ping(ping))) => self.pongs(&ping).await?,
                Ok(Some(Incoming::Pong)) => {}
                Ok(Some(Incoming::Close)) => return Err(None),
                // Nothing is its to say until it is answered.
                Ok(Some(Incoming::Text(_))) => return Err(Some(Close::Unproven)),
                Err(Some(Close::Unproven)) => return Err(Some(Close::TryAgain)),
                Err(ends) => return Err(ends),
            }
        }
    }

    /// What a device that waits sends next, or none once a device was
    /// answered for.
    async fn changes_within(
        &mut self,
        changed: &mut watch::Receiver<u64>,
        within: Instant,
    ) -> Result<Option<Incoming>, Ends> {
        tokio::select! {
            _ = changed.changed() => Ok(None),
            heard = self.heard_within(within) => heard.map(Some),
        }
    }

    /// Asks a device to prove its key, and lets in one that does.
    async fn proves(&mut self, proving: Proving) -> Result<LetIn, Ends> {
        let challenge = FromHome::Challenge(Box::new(proving.challenge().clone()));
        self.says(&challenge).await.map_err(|_| None)?;
        let within = Instant::now() + UNPROVEN_WITHIN;
        let FromDevice::Proof(proof) = self.hears_within(within).await? else {
            return Err(Some(Close::Unproven));
        };
        let proven = self.devices().proven(proving, &proof).await;
        proven.map_err(|why| Some(closes(&why)))
    }

    /// Tells a device that proved its key how it stands, after the
    /// certificate it was issued if it asked for one.
    async fn stands(&mut self, let_in: &LetIn) -> Result<(), Ends> {
        if let Some(certificate) = let_in.certificate.clone() {
            let issued = FromHome::Certificate(certificate);
            self.says(&issued).await.map_err(|_| None)?;
        }
        let standing = FromHome::Standing(let_in.standing.clone());
        self.says(&standing).await.map_err(|_| None)
    }

    /// Answers what a device that is let in asks, until it is let in no
    /// more, its certificate has run out, or either end closes.
    async fn serves(&mut self, within: &mut In) -> Ends {
        let (answers, mut answered) = mpsc::channel::<FromHome>(MAX_INTENTS);
        let calls = Arc::new(Semaphore::new(MAX_INTENTS));
        let closing = self.home.closing();
        let store = self.home.sanctum.store().clone();
        let mut refresh = Instant::now() + REFRESH_EVERY;
        let mut last_heard = Instant::now();
        loop {
            let Some(device) = within.caller.device().cloned() else {
                return Some(Close::Unproven);
            };
            let expires = crate::kernel::reached(&store, Some(device.expires_at()));
            let next = tokio::select! {
                heard = self.inbox.recv() => Next::Heard(heard),
                Some(answer) = answered.recv() => Next::Answer(answer),
                () = device.revoked().cancelled() => Next::Ends(Close::StandingEnded),
                () = expires => Next::Ends(Close::Renew),
                () = closing.cancelled() => Next::Ends(Close::Closing),
                () = ended(self.at.tracked.as_mut()) => Next::Ends(Close::StandingEnded),
                () = sleep_until(refresh) => Next::Refresh,
            };
            match next {
                Next::Heard(Some(Ok(Incoming::Text(text)))) => {
                    last_heard = Instant::now();
                    match read(&text) {
                        Some(FromDevice::Intent(intent)) => {
                            self.calls(&within.caller, *intent, &calls, &answers).await;
                        }
                        // What it can do is its own to say, and asks nothing.
                        Some(FromDevice::Capabilities(_)) => {}
                        Some(FromDevice::Renew { client_id, .. }) => {
                            if let Err(ends) = self.renews(within, &client_id).await {
                                return ends;
                            }
                        }
                        Some(
                            FromDevice::Hello(_)
                            | FromDevice::SignInAnswer(_)
                            | FromDevice::Connect { .. }
                            | FromDevice::Proof(_),
                        )
                        | None => return Some(Close::Malformed),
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
                Next::Ends(Close::StandingEnded) => return self.revokes(within).await,
                Next::Ends(why) => return Some(why),
                Next::Refresh => {
                    // A device nothing was heard of for two of these is gone.
                    if last_heard.elapsed() >= 2 * REFRESH_EVERY {
                        return None;
                    }
                    refresh = Instant::now() + REFRESH_EVERY;
                    let devices = self.home.sanctum.devices();
                    let refreshed = devices.refresh(&within.caller).await;
                    if refreshed.is_err_and(|why| why.class == Class::Unauthenticated) {
                        return self.revokes(within).await;
                    }
                    let asked = socket::ping(&mut self.to);
                    if !matches!(timeout(WRITE_WITHIN, asked).await, Ok(Ok(()))) {
                        return None;
                    }
                }
            }
        }
    }

    /// Tells a device that it is let in no more, and closes its channel.
    async fn revokes(&mut self, within: &In) -> Ends {
        let revoked = FromHome::Revoke {
            client_id: within.standing.client_id.clone(),
            grant_id: None,
        };
        let _ = self.says(&revoked).await;
        Some(Close::StandingEnded)
    }

    /// Makes the call a device asks for, as its person, and answers it by
    /// its id once the Gate has. A device that waits for too many is told
    /// so at once.
    async fn calls(
        &mut self,
        caller: &PersonCaller,
        intent: Intent,
        calls: &Arc<Semaphore>,
        answers: &mpsc::Sender<FromHome>,
    ) {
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
            let _ = self.says(&refused(NO_CARD)).await;
            return;
        };
        let Ok(one) = calls.clone().try_acquire_owned() else {
            let _ = self.says(&refused(BUSY)).await;
            return;
        };
        let args = RawValue::from_string(json::write(&Value::Object(args)));
        let args = args.unwrap_or_else(|_| RawValue::NULL.to_owned());
        let raw = RawCall {
            confirmation,
            ..RawCall::new(args.into())
        };
        let (home, caller, answers) = (self.home.clone(), caller.clone(), answers.clone());
        let work = async move {
            let gate = home.sanctum.gate();
            let outcome = match gate.dispatch(&caller.into(), operation, raw).await {
                Ok(answered) => json::read(answered.answer.get().as_bytes())
                    .map_err(|_| error_of(&UNREADABLE.into())),
                Err(why) => Err(error_of(&why)),
            };
            // A channel that is gone hears of nothing.
            let _ = answers.send(FromHome::Answer { id, outcome }).await;
            drop(one);
        };
        self.home.tasks.effect("device.intent", Box::pin(work));
    }

    /// Issues a device that is let in another certificate, once it has
    /// proven its key again, and goes on under that one.
    async fn renews(&mut self, within: &mut In, client: &Id) -> Result<(), Ends> {
        let (origin, ingress) = (self.at.origin.clone(), self.at.ingress);
        let asked = self.devices().renew(&origin, ingress, client).await;
        let proving = asked.map_err(|why| closes(&why))?;
        let let_in = self.proves(proving).await?;
        self.stands(&let_in).await?;
        // The channel it had goes on as this one: what it unlocked stays.
        let before = std::mem::replace(&mut within.caller, let_in.caller);
        within.standing = let_in.standing;
        let _ = self.home.sanctum.devices().closed(&before).await;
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
    Refresh,
}

/// Ready once the installation a channel came through may hold it no more,
/// and never for one that came by no installation.
async fn ended(tracked: Option<&mut Tracked>) {
    match tracked {
        Some(tracked) => tracked.ended().await,
        None => std::future::pending().await,
    }
}
