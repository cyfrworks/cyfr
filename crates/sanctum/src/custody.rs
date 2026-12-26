// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The teller's one client. What it is asked to do with a credential it
//! takes an `Allowed` for, by value.
//!
//! What crosses the socket is `prima::teller`'s and nothing of this file's:
//! both ends pass every frame through one `Exchange`, which has the order of
//! a job, the end of each body and the credit each side has.

use std::collections::VecDeque;
use std::io::ErrorKind;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use prima::digest::Digest;
use prima::secret::Secret;
use prima::task::BoxFuture;
use prima::teller::{
    Answer, Binding, Control, End, Envelope, Exchange, FRAME_HEAD_BYTES, Flow, Frame, FrameKind,
    Grant, IntakeKey, Job, MAX_FRAME_BYTES, Opening, Owed, Placement, RequestHead, Sealed,
    SendLimits, TellerRefusal, VERSION,
};
use prima::{Class, EntryId, Generation, HomeId, Reason, Refusal, RunId, StandingId};
use tokio::io::Interest;
use tokio::net::UnixStream;
use tokio::time::{Duration, Instant, sleep, timeout};

use crate::cards::{Allowed, Attachable};
use crate::source::{Items, Source};

/// What answers a job: the teller's socket, or a test's script. Either way
/// the job, its body and the answer cross as frames.
pub(crate) trait Courier: Send + Sync {
    /// The job's answer, and the body that follows a head.
    fn job(&self, job: Job, body: Vec<u8>) -> BoxFuture<'_, Result<Reply, Refusal>>;

    /// Whether `given` is the signature of `body` under the secret the
    /// standing `of` shares with its sender.
    fn verify<'a>(
        &'a self,
        of: StandingId,
        scheme: MacScheme,
        body: &'a [u8],
        given: &'a PresentedMac,
    ) -> BoxFuture<'a, Result<bool, Refusal>>;
}

pub(crate) struct Reply {
    pub(crate) answer: Answer,
    pub(crate) body: Source<Result<Vec<u8>, Refusal>>,
}

/// The teller at the other end of its socket.
struct Socket {
    path: PathBuf,
}

/// How long a job is asked again while the teller is not there. It exits
/// when it has been idle and is started again at once, so a job can find
/// its socket gone for a moment.
const RETRY_FOR: Duration = Duration::from_secs(5);
const RETRY_EVERY: Duration = Duration::from_millis(50);

/// How long the teller may neither say anything nor take anything before
/// the job is given up. A `send` is given its own time on top: the teller
/// is as quiet as the other side of the request is.
const QUIET_FOR: Duration = Duration::from_secs(10);

/// How long `job` may go on with nothing crossing the socket either way.
fn quiet_for(job: &Job) -> Duration {
    match job {
        Job::Hello { .. }
        | Job::Seal { .. }
        | Job::Rewrap { .. }
        | Job::Disclose { .. }
        | Job::Mask { .. }
        | Job::Verify { .. } => QUIET_FOR,
        Job::Send { limits, .. } => QUIET_FOR + Duration::from_millis(limits.timeout_ms),
        Job::Exchange { timeout_ms, .. } | Job::Socket { timeout_ms, .. } => {
            QUIET_FOR + Duration::from_millis(*timeout_ms)
        }
    }
}

/// Whether the teller asks somebody else for `job`. What became of one that
/// was lost is not known, and it is not asked again.
fn reaches_out(job: &Job) -> bool {
    match job {
        Job::Send { .. }
        | Job::Socket { .. }
        | Job::Exchange {
            grant: Grant::Code { .. } | Grant::Refresh { .. },
            ..
        } => true,
        Job::Hello { .. }
        | Job::Seal { .. }
        | Job::Rewrap { .. }
        | Job::Exchange {
            grant: Grant::Begin,
            ..
        }
        | Job::Disclose { .. }
        | Job::Mask { .. }
        | Job::Verify { .. } => false,
    }
}

impl Courier for Socket {
    fn verify<'a>(
        &'a self,
        of: StandingId,
        scheme: MacScheme,
        body: &'a [u8],
        given: &'a PresentedMac,
    ) -> BoxFuture<'a, Result<bool, Refusal>> {
        todo!()
    }

    fn job(&self, job: Job, body: Vec<u8>) -> BoxFuture<'_, Result<Reply, Refusal>> {
        Box::pin(async move {
            let until = Instant::now() + RETRY_FOR;
            let (body, quiet) = (Arc::new(body), quiet_for(&job));
            loop {
                let asked = match UnixStream::connect(&self.path).await {
                    Ok(stream) => {
                        let connection = Connection::new(stream, body.clone(), quiet);
                        connection.ask(job.clone()).await
                    }
                    Err(_) => Err(UNAVAILABLE),
                };
                // Asked again only where nothing can have come of the first
                // asking: the teller was not there, or went away before it
                // had a job that does anything outside it.
                match asked {
                    Err(why) if why == UNAVAILABLE && Instant::now() < until => {
                        sleep(RETRY_EVERY).await;
                    }
                    asked => return asked,
                }
            }
        })
    }
}

/// The frame that is coming, as far as it has come.
#[derive(Default)]
struct Coming {
    head: [u8; FRAME_HEAD_BYTES],
    /// The kind the head named, and room for the payload it named.
    payload: Option<(FrameKind, Vec<u8>)>,
    /// How many bytes have come: of the payload once there is room for one,
    /// and of the head until then.
    filled: usize,
}

/// One connection to the teller, and the one job it carries.
struct Connection {
    stream: UnixStream,
    exchange: Exchange,
    coming: Coming,
    /// The bytes of frames this end has passed and not yet written.
    going: Vec<u8>,
    /// Whether a write failed: the teller reads no more. What it said
    /// before is still to be read.
    deaf: bool,
    /// Whether the teller has a job that asks somebody else: from then on
    /// the request may have gone out, whatever becomes of the connection.
    may_have_sent: bool,
    /// What the teller answered, a refusal apart.
    answer: Option<Answer>,
    /// Its refusal, which is the last thing it says, and whether some of the
    /// request may have gone out by then.
    refused: Option<(TellerRefusal, bool)>,
    /// The response's body that has come and nobody has taken. It is not
    /// acknowledged, so it is never more than one end may have in flight.
    body: VecDeque<Vec<u8>>,
    /// The request's body, how much of it has been passed on, and whether
    /// its end has been.
    request: Arc<Vec<u8>>,
    passed: usize,
    ended: bool,
    /// How long nothing may cross the socket either way.
    quiet: Duration,
}

impl Connection {
    fn new(stream: UnixStream, request: Arc<Vec<u8>>, quiet: Duration) -> Self {
        Self {
            request,
            passed: 0,
            ended: false,
            quiet,
            stream,
            exchange: Exchange::new(),
            coming: Coming::default(),
            going: Vec::new(),
            deaf: false,
            may_have_sent: false,
            answer: None,
            refused: None,
            body: VecDeque::new(),
        }
    }

    /// Asks `job`, with the request's body behind a `send`, and reads as
    /// far as its answer. The body goes out no faster than the teller takes
    /// it. It need not all have gone when the answer comes: a head is
    /// answered at once, and what is left of the request goes out as its
    /// response is read (`chunk`), so that neither waits for the other.
    async fn ask(mut self, job: Job) -> Result<Reply, Refusal> {
        let has_body = matches!(job, Job::Send { .. });
        let reaches_out = reaches_out(&job);
        self.send(job.into()).await?;
        self.may_have_sent = reaches_out && !self.deaf;
        self.ended = !has_body;
        let answer = loop {
            if let Some((why, sent)) = self.refused {
                break Answer::Refused { why, sent };
            }
            if let Some(answer) = self.answer.take() {
                break answer;
            }
            self.feed()?;
            self.step().await?;
        };
        let body = match answer {
            Answer::Head { .. } => Response {
                connection: Some(self),
                owed: Owed::default(),
            },
            Answer::Hello { .. }
            | Answer::Sealed { .. }
            | Answer::Begun { .. }
            | Answer::Granted { .. }
            | Answer::Disclosed { .. }
            | Answer::Masking
            | Answer::Verified { .. }
            | Answer::Refused { .. } => Response::default(),
        };
        Ok(Reply {
            answer,
            body: Source::new(body),
        })
    }

    /// Passes on as much of the request's body as the teller has room for
    /// and nothing is going before: a frame at a time, and its end behind
    /// the last.
    fn feed(&mut self) -> Result<(), Refusal> {
        while self.listening() && self.going.is_empty() && !self.ended {
            let request = self.request.clone();
            let left = request.get(self.passed..).unwrap_or_default();
            if left.is_empty() {
                self.ended = true;
                self.pass(Flow::End.into())?;
                break;
            }
            let chunk = &left[..left.len().min(MAX_FRAME_BYTES)];
            if self.exchange.room(End::Home) < chunk.len() {
                break;
            }
            self.passed += chunk.len();
            self.pass(Frame::Data(chunk.to_vec()))?;
        }
        Ok(())
    }

    /// The next of the response's body, or none once it has ended. What is
    /// taken is acknowledged as it is owed.
    async fn chunk(&mut self, owed: &mut Owed) -> Result<Option<Vec<u8>>, Refusal> {
        loop {
            if let Some(chunk) = self.body.pop_front() {
                if let Some(ack) = owed.take(chunk.len()) {
                    self.pass(ack.into())?;
                    self.write();
                }
                return Ok(Some(chunk));
            }
            if let Some((why, sent)) = self.refused {
                return Err(refusal(why, sent));
            }
            if self.exchange.done() {
                return Ok(None);
            }
            self.feed()?;
            self.step().await?;
        }
    }

    /// What a job is answered when its connection goes away under it, or
    /// stays and is quiet for too long.
    fn lost(&self) -> Refusal {
        if self.may_have_sent {
            UNCERTAIN
        } else {
            UNAVAILABLE
        }
    }

    /// Whether the teller still reads what this end sends.
    fn listening(&self) -> bool {
        !self.deaf && !self.exchange.done()
    }

    /// Passes `frame` and puts it behind what is going. A teller that
    /// reads no more is sent nothing.
    fn pass(&mut self, frame: Frame) -> Result<(), Refusal> {
        if self.listening() {
            self.exchange
                .pass(End::Home, &frame)
                .map_err(|_| NOT_ITS_ANSWER)?;
            self.going
                .extend(frame.write().map_err(|_| NOT_ITS_ANSWER)?);
        }
        Ok(())
    }

    /// Sends `frame` whole, and takes what the teller says meanwhile.
    async fn send(&mut self, frame: Frame) -> Result<(), Refusal> {
        self.pass(frame)?;
        while self.listening() && !self.going.is_empty() {
            self.step().await?;
        }
        Ok(())
    }

    /// Waits until the socket has a frame's bytes or room for what is
    /// going, and moves what it can. It may be dropped at any time: what it
    /// has moved is kept.
    async fn step(&mut self) -> Result<(), Refusal> {
        let interest = if self.going.is_empty() {
            Interest::READABLE
        } else {
            Interest::READABLE | Interest::WRITABLE
        };
        // A teller that neither speaks nor listens is waited for no longer
        // than a job may be quiet.
        let ready = timeout(self.quiet, self.stream.ready(interest)).await;
        let ready = ready.map_err(|_| self.lost())?;
        let ready = ready.map_err(|_| self.lost())?;
        if ready.is_readable() {
            self.arrived()?;
        }
        if ready.is_writable() {
            self.write();
        }
        Ok(())
    }

    /// Writes as much of what is going as the socket takes now. A teller
    /// that reads no more is heard out and sent nothing.
    fn write(&mut self) {
        if self.listening() && !self.going.is_empty() {
            match self.stream.try_write(&self.going) {
                Ok(written) if written > 0 => {
                    self.going.drain(..written);
                }
                Err(error) if error.kind() == ErrorKind::WouldBlock => {}
                Ok(_) | Err(_) => self.deaf = true,
            }
        }
        if !self.listening() {
            self.going.clear();
        }
    }

    /// Takes the teller's next frame if all of it has come, and says
    /// whether one was taken. It waits for nothing, and makes room for no
    /// more than the frame's head named.
    fn arrived(&mut self) -> Result<bool, Refusal> {
        loop {
            let room = match &mut self.coming.payload {
                None => self.coming.head.as_mut_slice(),
                Some((_, payload)) => payload.as_mut_slice(),
            };
            if let Some(room) = room.get_mut(self.coming.filled..)
                && !room.is_empty()
            {
                match self.stream.try_read(room) {
                    // The teller went away with its answer unfinished.
                    Ok(0) => return Err(self.lost()),
                    Ok(read) => self.coming.filled += read,
                    Err(error) if error.kind() == ErrorKind::WouldBlock => return Ok(false),
                    Err(_) => return Err(self.lost()),
                }
                continue;
            }
            self.coming.filled = 0;
            match self.coming.payload.take() {
                None => {
                    let named = FrameKind::read(self.coming.head);
                    let (kind, length) = named.map_err(|_| NOT_ITS_ANSWER)?;
                    self.coming.payload = Some((kind, vec![0; length]));
                }
                Some((kind, payload)) => {
                    let frame = Frame::read(kind, payload).map_err(|_| NOT_ITS_ANSWER)?;
                    self.exchange
                        .pass(End::Teller, &frame)
                        .map_err(|_| NOT_ITS_ANSWER)?;
                    self.heard(frame);
                    return Ok(true);
                }
            }
        }
    }

    /// Keeps what a frame of the teller's said. Its place and its credit
    /// are the exchange's already.
    fn heard(&mut self, frame: Frame) {
        match frame {
            Frame::Data(bytes) => self.body.push_back(bytes),
            Frame::Control(control) => match *control {
                Control::Answer(Answer::Refused { why, sent }) => self.refused = Some((why, sent)),
                Control::Answer(answer) => self.answer = Some(answer),
                Control::Job(_) | Control::Flow(_) => {}
            },
        }
    }
}

/// The body behind a head, read from the socket as it is asked for. Any
/// other answer has none.
#[derive(Default)]
struct Response {
    /// The connection, until the body has ended. Dropping it closes it.
    connection: Option<Connection>,
    owed: Owed,
}

impl Items<Result<Vec<u8>, Refusal>> for Response {
    fn next(&mut self) -> BoxFuture<'_, Option<Result<Vec<u8>, Refusal>>> {
        Box::pin(async move {
            let connection = self.connection.as_mut()?;
            let next = connection.chunk(&mut self.owed).await.transpose();
            if !matches!(next, Some(Ok(_))) {
                self.connection = None;
            }
            next
        })
    }
}

#[derive(Clone)]
pub struct Custody {
    pub(crate) courier: Arc<dyn Courier>,
}

/// What the teller said when it was greeted.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Floor {
    /// The highest generation it had served, or none yet.
    pub floor: Option<Generation>,
    pub intake: IntakeKey,
}

/// One request to send with a credential placed in it.
#[derive(Clone, PartialEq, Eq)]
pub struct Attach {
    pub head: RequestHead,
    /// The address the caller pinned for the URL's host.
    pub address: SocketAddr,
    pub placement: Placement,
    pub limits: SendLimits,
    pub body: Vec<u8>,
}

/// What is sent, and never what it says.
impl std::fmt::Debug for Attach {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{:?} and a body of {} bytes", self.head, self.body.len())
    }
}

/// The response, with the credential masked wherever it was.
pub struct Attached {
    pub status: u16,
    pub headers: Vec<(String, String)>,
    pub body: Source<Result<Vec<u8>, Refusal>>,
}

/// Who may read a disclosed value: one attempt of a run, with its fence.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Recipient {
    pub run: RunId,
    pub attempt: Generation,
}

/// A value sealed for its recipient, which alone opens it.
#[derive(Clone, PartialEq, Eq)]
pub struct Disclosed {
    pub sealed: Vec<u8>,
}

/// How many bytes are sealed, and never which.
impl std::fmt::Debug for Disclosed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "a disclosed value of {} sealed bytes", self.sealed.len())
    }
}

/// What a recipient wrote, masked.
pub struct Masked {
    pub masked: Source<Result<Vec<u8>, Refusal>>,
}

/// How a sender signs a body with the secret it shares with a standing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MacScheme {
    /// HMAC-SHA-256 over the body as it came.
    HmacSha256,
}

/// The signature a sender presented, as it came. Nothing here compares it:
/// the teller, which holds the secret, does.
#[derive(Clone, PartialEq, Eq)]
pub struct PresentedMac(Vec<u8>);

impl PresentedMac {
    pub fn new(presented: Vec<u8>) -> Self {
        Self(presented)
    }

    pub(crate) fn bytes(&self) -> &[u8] {
        &self.0
    }
}

impl std::fmt::Debug for PresentedMac {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "a signature of {} bytes", self.0.len())
    }
}

/// A body that its standing's shared secret signed. Whoever records the
/// delivery holds it to the standing that is live in their transaction.
/// Only the teller's answer makes one, and it is not copied.
#[derive(Debug)]
#[must_use]
pub struct Verified {
    standing: StandingId,
    digest: Digest,
}

impl Verified {
    /// The standing whose secret signed it.
    pub fn standing(&self) -> StandingId {
        self.standing
    }

    /// Of the body that was signed.
    pub fn digest(&self) -> Digest {
        self.digest
    }
}

/// One step of an account's grant at its provider.
pub enum GrantStep {
    /// The page its person is sent to, for these scopes.
    Begin {
        scopes: Vec<String>,
    },
    /// What they came back with.
    Code {
        code: Secret<String>,
        state: String,
    },
    Refresh,
}

/// Which step, and nothing a provider handed over.
impl std::fmt::Debug for GrantStep {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Begin { .. } => "begin",
            Self::Code { .. } => "code",
            Self::Refresh => "refresh",
        })
    }
}

/// What a step of a grant came to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Granted {
    /// Where its person goes to allow it.
    Begun { url: String, expires_at: u64 },
    /// The account is connected: its tokens are sealed and kept, good
    /// until `expires_at` for these scopes.
    Kept {
        expires_at: Option<u64>,
        scopes: Vec<String>,
    },
}

/// A connection the teller keeps open and passes through.
pub struct Relayed {
    pub status: u16,
    pub headers: Vec<(String, String)>,
    /// What the platform sends, with the token masked wherever it is.
    pub incoming: Source<Result<Vec<u8>, Refusal>>,
}

impl Custody {
    /// The client of the teller that listens at `socket`.
    pub fn new(socket: &Path) -> Self {
        Self {
            courier: Arc::new(Socket {
                path: socket.to_owned(),
            }),
        }
    }

    /// Greets the teller. With an `opening` it raises the floor, and serves
    /// nothing older again; without one it only answers.
    pub async fn hello(&self, home: HomeId, opening: Option<Opening>) -> Result<Floor, Refusal> {
        let job = Job::Hello {
            v: VERSION.to_owned(),
            home,
            opening,
        };
        match self.ask(job, Vec::new()).await?.answer {
            Answer::Hello { v, floor, intake } if v == VERSION => Ok(Floor { floor, intake }),
            _ => Err(NOT_ITS_ANSWER),
        }
    }

    /// Sends one request with the credential `allowed` names.
    pub async fn send(&self, allowed: Allowed, request: Attach) -> Result<Attached, Refusal> {
        let Attachable {
            generation,
            binding,
            envelope,
        } = *allowed.credential.ok_or(NOTHING_TO_ATTACH)?;
        let Attach {
            head,
            address,
            placement,
            limits,
            body,
        } = request;
        let binding = Box::new(binding);
        let job = Job::Send {
            generation,
            binding,
            envelope,
            head,
            address,
            placement,
            field: None,
            limits,
        };
        let Reply { answer, body } = self.ask(job, body).await?;
        match answer {
            Answer::Head { status, headers } => Ok(Attached {
                status,
                headers,
                body,
            }),
            _ => Err(NOT_ITS_ANSWER),
        }
    }

    /// Has a field of a credential sealed for the one attempt or session
    /// that may read it. The row that says so was committed first, and the
    /// value comes back sealed to its reader: the home is shown none of it.
    pub async fn disclose(&self, allowed: Allowed, to: Recipient) -> Result<Disclosed, Refusal> {
        todo!()
    }

    /// Opens the stream that masks what one attempt or session writes: raw
    /// bytes in, the same out with every credential it was disclosed
    /// masked wherever it is.
    pub async fn mask(&self, of: Recipient, raw: Source<Vec<u8>>) -> Result<Masked, Refusal> {
        todo!()
    }

    /// Is this body signed with this standing's shared secret? Asked
    /// before any transaction. A signature that is not the secret's is
    /// `unauthenticated`, and a teller that cannot be asked is
    /// `unavailable`, so that the sender tries again.
    pub async fn verify(
        &self,
        of: StandingId,
        scheme: MacScheme,
        body: &[u8],
        given: &PresentedMac,
    ) -> Result<Verified, Refusal> {
        if self.courier.verify(of, scheme, body, given).await? {
            Ok(Verified {
                standing: of,
                digest: Digest::of(body),
            })
        } else {
            Err(NOT_SIGNED)
        }
    }

    /// Takes one step of an account's grant at its provider: begins it,
    /// trades the code its person came back with, or renews what it holds.
    /// The tokens stay with the teller, which answers their envelope, when
    /// they end and what they were granted.
    pub async fn exchange(&self, entry: EntryId, step: GrantStep) -> Result<Granted, Refusal> {
        todo!()
    }

    /// Opens a connection a chat platform keeps open, with the bot's token
    /// placed once in the one message that carries it. Everything else is
    /// passed through as it is.
    pub async fn socket(&self, allowed: Allowed, request: Attach) -> Result<Relayed, Refusal> {
        todo!()
    }

    /// Seals a secret for keeping, under what the call itself said of it.
    pub(crate) async fn seal(
        &self,
        generation: Generation,
        binding: Binding,
        sealed: Sealed,
    ) -> Result<Envelope, Refusal> {
        match self
            .ask(
                Job::Seal {
                    generation,
                    binding,
                    sealed,
                },
                Vec::new(),
            )
            .await?
            .answer
        {
            Answer::Sealed { envelope } => Ok(envelope),
            _ => Err(NOT_ITS_ANSWER),
        }
    }

    async fn ask(&self, job: Job, body: Vec<u8>) -> Result<Reply, Refusal> {
        let reply = self.courier.job(job, body).await?;
        match reply.answer {
            Answer::Refused { why, sent } => Err(refusal(why, sent)),
            _ => Ok(reply),
        }
    }
}

/// The body is not signed with the standing's secret.
const NOT_SIGNED: Refusal = Refusal::new(
    Class::Unauthenticated,
    Reason::new("signature_refused"),
    "This was not signed by whoever it says it is from.",
);
pub(crate) const NOT_ITS_ANSWER: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("teller_answer_unknown"),
    "Credentials cannot be used just now.",
);
/// The teller is not at its socket, or went away in the middle of a job
/// that does nothing outside it.
const UNAVAILABLE: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("credentials_unavailable"),
    "Credentials cannot be used just now.",
);
/// The teller went away or fell silent with a job that asks somebody else,
/// before its answer or with a response's body unfinished, or it gave a
/// request up that may have gone out.
const UNCERTAIN: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("send_uncertain"),
    "The request may or may not have been sent.",
);
const NOTHING_TO_ATTACH: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("no_credential_allowed"),
    "This request was not allowed a credential.",
);

/// What the teller's refusal is to the call that met it. Once some of the
/// request may have been `sent`, the rule it was given up by says nothing of
/// what the other side did with it, except where that is the other side's
/// own answer: its provider refused the grant.
fn refusal(why: TellerRefusal, sent: bool) -> Refusal {
    use TellerRefusal as Why;
    if sent && why != Why::GrantRefused {
        return UNCERTAIN;
    }
    let (class, reason, message) = match why {
        Why::BindingMismatch => (
            Class::InvalidArgument,
            "binding_mismatch",
            "The secret was sealed for something else. Enter it again.",
        ),
        Why::DestinationMismatch => (
            Class::Forbidden,
            "destination_mismatch",
            "The request goes outside the destination its credential is bound to.",
        ),
        Why::AddressRefused => (
            Class::Forbidden,
            "address_refused",
            "That address is not one CYFR sends to.",
        ),
        Why::HeaderRefused => (
            Class::InvalidArgument,
            "header_refused",
            "The request sets a header it may not set.",
        ),
        Why::KindRefused => (
            Class::Forbidden,
            "kind_refused",
            "This kind of credential is not used that way.",
        ),
        Why::TooLarge => (
            Class::InvalidArgument,
            "too_large",
            "The request or its answer is too large.",
        ),
        Why::Timeout => (
            Class::Timeout,
            "send_timeout",
            "The other side took too long.",
        ),
        Why::TlsFailed | Why::ConnectFailed => (
            Class::Unavailable,
            "connect_failed",
            "The other side could not be reached.",
        ),
        Why::Unmaskable => (
            Class::Internal,
            "unmaskable",
            "The answer came back in a form a credential could hide in.",
        ),
        Why::StaleGeneration => (
            Class::NotOwner,
            "stale_generation",
            "This home was opened again. Try once more.",
        ),
        // The rest are of jobs nothing asks here.
        Why::Malformed
        | Why::UnknownVersion
        | Why::OtherHome
        | Why::Internal
        | Why::BindingWidened
        | Why::NotDisclosable
        | Why::FieldAbsent
        | Why::RecipientRefused
        | Why::TemplateRefused
        | Why::CredentialEchoed
        | Why::GrantRefused
        | Why::GrantFailed
        | Why::Busy => (
            Class::Internal,
            "teller_refused",
            "Credentials cannot be used just now.",
        ),
    };
    Refusal::new(class, Reason::new(reason), message)
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;

    use prima::testkit::{own_vectors, text, unhex};
    use tokio::io::AsyncReadExt;
    use tokio::net::UnixListener;

    use super::*;

    /// The job of `teller_wire.json`'s frame that is there for `why`.
    fn job(why: &str) -> Job {
        let vectors = own_vectors("teller_wire");
        let mut frames = vectors.cases("frames").iter();
        let case = frames.find(|case| text(&case["why"]) == why).unwrap();
        let wire = unhex(&case["frame_hex"]);
        let (head, payload) = wire.split_first_chunk().unwrap();
        let (kind, _) = FrameKind::read(*head).unwrap();
        match Frame::read(kind, payload.to_vec()).unwrap() {
            Frame::Control(control) => match *control {
                Control::Job(job) => job,
                other => panic!("{other:?}"),
            },
            Frame::Data(_) => panic!("a job"),
        }
    }

    /// What `job` comes to where the teller goes away each time it has read
    /// it whole, and how often it was asked.
    async fn lost(job: Job) -> (Refusal, usize) {
        static BOUND: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
        let nth = BOUND.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let name = format!("cyfr-courier-{}-{nth}", std::process::id());
        let path = std::env::temp_dir().join(name);
        let teller = UnixListener::bind(&path).unwrap();
        let asked = Cell::new(0);
        let goes_away = async {
            loop {
                let (mut stream, _) = teller.accept().await.unwrap();
                let mut head = [0; FRAME_HEAD_BYTES];
                stream.read_exact(&mut head).await.unwrap();
                let (_, length) = FrameKind::read(head).unwrap();
                stream.read_exact(&mut vec![0; length]).await.unwrap();
                asked.set(asked.get() + 1);
            }
        };
        let socket = Socket { path: path.clone() };
        let refused = tokio::select! {
            answered = socket.job(job, Vec::new()) => answered.map(drop).unwrap_err(),
            () = goes_away => unreachable!(),
        };
        std::fs::remove_file(&path).unwrap();
        (refused, asked.get())
    }

    /// A code is good once, a refresh token may be, and a socket that is
    /// opened twice is two: the other side may have had each already.
    #[tokio::test(start_paused = true)]
    async fn a_job_that_asks_somebody_else_is_not_asked_again_once_it_is_read() {
        for why in [
            "a grant's code traded for tokens",
            "an account's tokens renewed",
            "a socket to open",
        ] {
            assert_eq!(lost(job(why)).await, (UNCERTAIN, 1), "{why}");
        }
        // One that asks nobody is.
        let (refused, asked) = lost(job("a grant begun")).await;
        assert_eq!(refused, UNAVAILABLE);
        assert!(asked > 1);
    }
}
