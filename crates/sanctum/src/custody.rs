// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The teller's one client. What it is asked to do with a credential it
//! takes an `Allowed` for, by value.
//!
//! It is three things, one on the other. A `Courier` carries one job over
//! one connection. `dyn Courier` has a function for each job there is, which
//! takes what that job's frame says and answers what its answer does.
//! `Custody` is what the home asks: it takes an `Allowed`, or has the home's
//! own rows say what a job is of (`Kept`).
//!
//! What crosses the socket is `prima::teller`'s and nothing of this file's:
//! both ends pass every frame through one `Exchange`, which has the order of
//! a job, the end of each body and the credit each side has.

use std::collections::VecDeque;
use std::future::poll_fn;
use std::io::ErrorKind;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::pin::pin;
use std::sync::{Arc, OnceLock};
use std::task::Poll;

use prima::b64;
use prima::device::whose::{HomeKey, Statement};
use prima::digest::Digest;
use prima::locus::instance;
use prima::task::BoxFuture;
use prima::teller::{
    Answer, Binding, Control, Disclosing, End, Envelope, Exchange, FRAME_HEAD_BYTES, Flow, Frame,
    FrameKind, Grant, Held, IntakeKey, Job, MAX_DATA_BYTES, Opening, Owed, RequestHead, Sealed,
    SendLimits, SessionOwner, TellerRefusal, Template, UPGRADED, VERSION,
};
use prima::{Class, EntryId, Generation, HomeId, Mark, Reason, Refusal, RunId, StandingId};
use tokio::io::Interest;
use tokio::net::UnixStream;
use tokio::time::{Duration, Instant, sleep, timeout};

use crate::cards::{Allowed, Attachable};
use crate::source::{Items, Source};
use crate::whose::Vouched;

pub use prima::locus::recipient::Disclosed;
pub use prima::teller::{GrantCode, MacScheme, Recipient};

/// What answers a job: the teller's socket, or a test's script. Either way
/// the job, its body and the answer cross as frames.
pub(crate) trait Courier: Send + Sync {
    /// The job's answer, and what goes on once it is given.
    fn job(&self, job: Job, body: Body) -> BoxFuture<'_, Result<Reply, Refusal>>;
}

/// What goes out behind a job.
pub(crate) enum Body {
    /// Nothing, or what is said to the `Rest` of its answer.
    None,
    /// All of it, and its end: the job is not answered whole without.
    Whole(Vec<u8>),
    /// A piece at a time as there is one, once the teller has said it is
    /// ready.
    Comes(Source<Raw>),
}

pub(crate) struct Reply {
    pub(crate) answer: Answer,
    pub(crate) rest: Box<dyn Rest>,
}

/// What goes on behind an answer, until either end ends it. Dropping it
/// ends it too. Either asking may be dropped before it is answered, and
/// loses nothing by it.
pub(crate) trait Rest: Send {
    /// The next of what the teller sends, or none once that has ended. A
    /// failure comes once, behind all that came before it.
    fn next(&mut self) -> BoxFuture<'_, Option<Result<Vec<u8>, Refusal>>>;

    /// Says one more thing over an open socket, behind all that was said
    /// before, and answers once the teller has been sent it. Nothing else
    /// that goes on takes any.
    fn say(&mut self, said: Said) -> BoxFuture<'_, Result<(), Refusal>>;
}

/// What the home says over an open socket.
pub(crate) enum Said {
    Data(Vec<u8>),
    /// The message with the token goes here.
    Inject,
    End,
}

/// What a `Rest` sends, read as a body and said nothing to.
struct Incoming(Box<dyn Rest>);

impl Items<Result<Vec<u8>, Refusal>> for Incoming {
    fn next(&mut self) -> BoxFuture<'_, Option<Result<Vec<u8>, Refusal>>> {
        self.0.next()
    }
}

fn body_of(rest: Box<dyn Rest>) -> Source<Result<Vec<u8>, Refusal>> {
    Source::new(Incoming(rest))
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
/// the job is given up. One that asks somebody else is given that one's
/// time on top: the teller is as quiet as the other side of the request is.
const QUIET_FOR: Duration = Duration::from_secs(10);

/// How long `job` may go on with nothing crossing the socket either way. A
/// mask and an open socket are held to it until they are answered, and to
/// nothing after (`Connection::ask`).
fn quiet_for(job: &Job) -> Duration {
    match job {
        Job::Hello { .. }
        | Job::Seal { .. }
        | Job::Rewrap { .. }
        | Job::Disclose { .. }
        | Job::Mask { .. }
        | Job::Verify { .. }
        | Job::Vouch { .. } => QUIET_FOR,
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
        | Job::Verify { .. }
        | Job::Vouch { .. } => false,
    }
}

impl Courier for Socket {
    fn job(&self, job: Job, body: Body) -> BoxFuture<'_, Result<Reply, Refusal>> {
        Box::pin(async move {
            let until = Instant::now() + RETRY_FOR;
            let (whole, comes) = match body {
                Body::None => (None, None),
                Body::Whole(bytes) => (Some(Arc::new(bytes)), None),
                Body::Comes(raw) => (None, Some(raw)),
            };
            let (answer, mut connection) = loop {
                let asked = match UnixStream::connect(&self.path).await {
                    Ok(stream) => {
                        let connection = Connection::new(stream, quiet_for(&job), whole.clone());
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
                    asked => break asked?,
                }
            };
            // None of it was asked for before: a job that is asked again
            // has lost nothing.
            if answer == Answer::Masking {
                connection.raw = comes.map(pull);
            }
            let is_over = connection.exchange.done();
            let rest = Box::new(Open((!is_over).then_some(connection)));
            Ok(Reply { answer, rest })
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

/// One thing the teller is still to be sent.
enum Piece {
    /// These bytes, and how many of them have been passed on. A request's
    /// are shared with another asking of its job.
    Data(Arc<Vec<u8>>, usize),
    Flow(Flow),
}

/// The next piece of what is to be masked, on its way, and the source it is
/// of, which is asked for one at a time. It is kept until it is there,
/// however often whoever reads what is masked stops waiting.
type Pull = BoxFuture<'static, (Source<Raw>, Option<Raw>)>;

fn pull(mut raw: Source<Raw>) -> Pull {
    Box::pin(async move {
        let next = raw.next().await;
        (raw, next)
    })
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
    /// What the teller sent that nobody has taken. It is not acknowledged,
    /// so it is never more than one end may have in flight.
    body: VecDeque<Vec<u8>>,
    /// What is owed the teller for what was taken.
    owed: Owed,
    /// What is still to be passed on, in order.
    waiting: VecDeque<Piece>,
    /// Where more of it comes from, for a mask.
    raw: Option<Pull>,
    /// Whether this is a socket the home may still say something over, and
    /// whether its message was asked for.
    is_open: bool,
    is_injected: bool,
    /// What saying something met. Whoever reads is told of it too.
    failed: Option<Refusal>,
    /// How long nothing may cross the socket either way, if there is a
    /// limit to it.
    quiet: Option<Duration>,
}

impl Connection {
    /// One for a job with this body behind it, if it has a whole one.
    fn new(stream: UnixStream, quiet: Duration, body: Option<Arc<Vec<u8>>>) -> Self {
        let whole = body.map(|bytes| [Piece::Data(bytes, 0), Piece::Flow(Flow::End)]);
        Self {
            stream,
            exchange: Exchange::new(),
            coming: Coming::default(),
            going: Vec::new(),
            deaf: false,
            may_have_sent: false,
            answer: None,
            refused: None,
            body: VecDeque::new(),
            owed: Owed::default(),
            waiting: whole.into_iter().flatten().collect(),
            raw: None,
            is_open: false,
            is_injected: false,
            failed: None,
            quiet: Some(quiet),
        }
    }

    /// Asks `job`, with its body behind it, and reads as far as its answer.
    /// The body goes out no faster than the teller takes it. It need not all
    /// have gone when the answer comes: a head is answered at once, and what
    /// is left of the request goes out as its response is read (`chunk`), so
    /// that neither waits for the other.
    async fn ask(mut self, job: Job) -> Result<(Answer, Self), Refusal> {
        let reaches_out = reaches_out(&job);
        let is_socket = matches!(job, Job::Socket { .. });
        self.send(job.into()).await?;
        self.may_have_sent = reaches_out && !self.deaf;
        let answer = loop {
            if let Some((why, sent)) = self.refused {
                break Answer::Refused { why, sent };
            }
            if let Some(answer) = self.answer.take() {
                break answer;
            }
            self.turn().await?;
        };
        self.is_open =
            is_socket && matches!(answer, Answer::Head { status, .. } if status == UPGRADED);
        // From here on they are as quiet as what they carry, which may say
        // nothing for hours: they last until either end ends them, or
        // whoever asked lets go.
        if answer == Answer::Masking || self.is_open {
            self.quiet = None;
        }
        Ok((answer, self))
    }

    /// Passes on as much of what is waiting as the teller has room for and
    /// nothing is going before: a frame at a time, and in order.
    fn feed(&mut self) -> Result<(), Refusal> {
        while self.listening()
            && self.going.is_empty()
            && let Some(next) = self.waiting.front_mut()
        {
            let (frame, is_last) = match next {
                Piece::Flow(flow) => (Some(Frame::from(*flow)), true),
                Piece::Data(bytes, passed) => {
                    let left = &bytes[*passed..];
                    let chunk = &left[..left.len().min(MAX_DATA_BYTES)];
                    if self.exchange.room(End::Home) < chunk.len() {
                        break;
                    }
                    *passed += chunk.len();
                    let is_last = chunk.len() == left.len();
                    // A piece with nothing in it is no frame.
                    let frame = (!chunk.is_empty()).then(|| Frame::Data(chunk.to_vec()));
                    (frame, is_last)
                }
            };
            if is_last {
                self.waiting.pop_front();
            }
            if let Some(frame) = frame {
                self.pass(frame)?;
            }
        }
        Ok(())
    }

    /// Takes the next of what is to be masked, or that there is no more.
    fn pulled(&mut self, raw: Source<Raw>, next: Option<Raw>) {
        let piece = match next {
            Some(Raw::Data(bytes)) => {
                self.raw = Some(pull(raw));
                Piece::Data(Arc::new(bytes), 0)
            }
            Some(Raw::Cut) => Piece::Flow(Flow::Cut),
            None => Piece::Flow(Flow::End),
        };
        self.waiting.push_back(piece);
    }

    /// The next of what the teller sends, or none once that has ended. What
    /// is taken is acknowledged as it is owed.
    async fn chunk(&mut self) -> Result<Option<Vec<u8>>, Refusal> {
        loop {
            if let Some(chunk) = self.body.pop_front() {
                if let Some(ack) = self.owed.take(chunk.len()) {
                    self.pass(ack.into())?;
                    self.write();
                }
                return Ok(Some(chunk));
            }
            if let Some(why) = self.failed.take() {
                return Err(why);
            }
            if let Some((why, sent)) = self.refused {
                return Err(refusal(why, sent));
            }
            if self.exchange.done() {
                return Ok(None);
            }
            self.turn().await?;
        }
    }

    /// Puts what is said over an open socket behind what was said before,
    /// and answers once all of it is written. What comes meanwhile is kept
    /// for whoever reads, and is no more than the teller has credit for.
    async fn say(&mut self, said: Said) -> Result<(), Refusal> {
        if !self.is_open || self.failed.is_some() || self.exchange.done() {
            return Err(SOCKET_OVER);
        }
        // The first that a platform is sent is the message with the token.
        if !self.is_injected && !matches!(said, Said::Inject) {
            return Err(MESSAGE_FIRST);
        }
        self.waiting.push_back(match said {
            Said::Data(bytes) => Piece::Data(Arc::new(bytes), 0),
            Said::Inject if self.is_injected => return Err(MESSAGE_SPENT),
            Said::Inject => {
                self.is_injected = true;
                Piece::Flow(Flow::Inject)
            }
            Said::End => {
                self.is_open = false;
                Piece::Flow(Flow::End)
            }
        });
        loop {
            if let Some((why, sent)) = self.refused {
                return Err(refusal(why, sent));
            }
            if self.exchange.done() {
                return Err(SOCKET_OVER);
            }
            // One that reads no more is heard out: why it does not is the
            // last thing it says.
            if !self.deaf && self.waiting.is_empty() && self.going.is_empty() {
                return Ok(());
            }
            if let Err(why) = self.turn().await {
                self.failed = Some(why.clone());
                return Err(why);
            }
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

    /// Passes on what may go, and waits until something moves. It may be
    /// dropped at any time: what it has moved is kept.
    async fn turn(&mut self) -> Result<(), Refusal> {
        self.feed()?;
        self.step().await
    }

    /// Waits until the socket has a frame's bytes or room for what is
    /// going, and moves what it can, or until there is more to mask where
    /// nothing waits to go before it. It may be dropped at any time: what
    /// it has moved is kept.
    async fn step(&mut self) -> Result<(), Refusal> {
        let interest = if self.going.is_empty() {
            Interest::READABLE
        } else {
            Interest::READABLE | Interest::WRITABLE
        };
        let is_wanted = self.waiting.is_empty() && self.listening();
        let mut raw = self.raw.as_mut().filter(|_| is_wanted);
        let moved = async {
            let mut ready = pin!(self.stream.ready(interest));
            poll_fn(|cx| {
                if let Poll::Ready(ready) = ready.as_mut().poll(cx) {
                    return Poll::Ready(Moved::Ready(ready));
                }
                match raw.as_mut().map(|raw| raw.as_mut().poll(cx)) {
                    Some(Poll::Ready((raw, next))) => Poll::Ready(Moved::Pulled(raw, next)),
                    Some(Poll::Pending) | None => Poll::Pending,
                }
            })
            .await
        };
        // A teller that neither speaks nor listens is waited for no longer
        // than a job may be quiet.
        let moved = match self.quiet {
            Some(quiet) => timeout(quiet, moved).await.map_err(|_| self.lost())?,
            None => moved.await,
        };
        match moved {
            Moved::Pulled(raw, next) => {
                self.raw = None;
                self.pulled(raw, next);
            }
            Moved::Ready(ready) => {
                let ready = ready.map_err(|_| self.lost())?;
                if ready.is_readable() {
                    self.arrived()?;
                }
                if ready.is_writable() {
                    self.write();
                }
            }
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

/// What a step of a connection came to.
enum Moved {
    Ready(std::io::Result<tokio::io::Ready>),
    Pulled(Source<Raw>, Option<Raw>),
}

/// What goes on behind an answer: its connection, until that has ended.
/// Dropping it closes it. Most answers have nothing behind them.
struct Open(Option<Connection>);

impl Rest for Open {
    fn next(&mut self) -> BoxFuture<'_, Option<Result<Vec<u8>, Refusal>>> {
        Box::pin(async move {
            let next = self.0.as_mut()?.chunk().await.transpose();
            if !matches!(next, Some(Ok(_))) {
                self.0 = None;
            }
            next
        })
    }

    fn say(&mut self, said: Said) -> BoxFuture<'_, Result<(), Refusal>> {
        Box::pin(async move {
            let connection = self.0.as_mut().ok_or(SOCKET_OVER)?;
            connection.say(said).await
        })
    }
}

/// A step of a grant that was begun.
pub(crate) struct Begun {
    /// The attempt, which its code is traded with, sealed as the client's.
    pub(crate) attempt: Envelope,
    /// What its person is sent to the provider with (`S256`).
    pub(crate) challenge: String,
}

/// An account's tokens, sealed for keeping.
pub(crate) struct Tokens {
    pub(crate) envelope: Envelope,
    /// When the access token ends, in milliseconds of Unix time, where the
    /// provider says.
    pub(crate) expires_at: Option<u64>,
    /// What was granted, where that is said: else what was asked.
    pub(crate) scopes: Option<Vec<String>>,
}

/// Each job there is: what its frame says in, and what its answer says out.
/// An answer to another job is a teller that broke the wire, and a refusal
/// is what it is to the home.
impl dyn Courier {
    async fn asked(&self, job: Job, body: Body) -> Result<Reply, Refusal> {
        let reply = self.job(job, body).await?;
        match reply.answer {
            Answer::Refused { why, sent } => Err(refusal(why, sent)),
            _ => Ok(reply),
        }
    }

    /// The answer of a job with nothing behind it on either side.
    async fn answered(&self, job: Job) -> Result<Answer, Refusal> {
        Ok(self.asked(job, Body::None).await?.answer)
    }

    pub(crate) async fn hello(
        &self,
        home: HomeId,
        opening: Option<Opening>,
    ) -> Result<Floor, Refusal> {
        let job = Job::Hello {
            v: VERSION.to_owned(),
            home,
            opening,
        };
        match self.answered(job).await? {
            Answer::Hello { v, floor, intake } if v == VERSION => Ok(Floor { floor, intake }),
            _ => Err(NOT_ITS_ANSWER),
        }
    }

    pub(crate) async fn seal(
        &self,
        generation: Generation,
        binding: Binding,
        sealed: Sealed,
    ) -> Result<Envelope, Refusal> {
        let job = Job::Seal {
            generation,
            binding: Box::new(binding),
            sealed,
        };
        match self.answered(job).await? {
            Answer::Sealed { envelope } => Ok(envelope),
            _ => Err(NOT_ITS_ANSWER),
        }
    }

    pub(crate) async fn rewrap(
        &self,
        generation: Generation,
        held: Held,
        narrower: Box<Binding>,
    ) -> Result<Envelope, Refusal> {
        let job = Job::Rewrap {
            generation,
            binding: held.binding,
            envelope: held.envelope,
            narrower,
        };
        match self.answered(job).await? {
            Answer::Sealed { envelope } => Ok(envelope),
            _ => Err(NOT_ITS_ANSWER),
        }
    }

    /// Sends one request, with the field of a bundle it names placed in it,
    /// or the one value of any other kind. One whose body is longer than its
    /// limit is refused here: its job says how long that is.
    pub(crate) async fn send(
        &self,
        generation: Generation,
        held: Held,
        request: Attach,
    ) -> Result<Attached, Refusal> {
        let length = request.body.len() as u64;
        if length > request.limits.request_bytes {
            return Err(refusal(TellerRefusal::TooLarge, false));
        }
        let job = Job::Send {
            generation,
            binding: held.binding,
            envelope: held.envelope,
            head: request.head,
            address: request.address,
            limits: SendLimits {
                request_bytes: length,
                ..request.limits
            },
        };
        let Reply { answer, rest } = self.asked(job, Body::Whole(request.body)).await?;
        match answer {
            Answer::Head { status, headers } => Ok(Attached {
                status,
                headers,
                body: body_of(rest),
            }),
            _ => Err(NOT_ITS_ANSWER),
        }
    }

    /// Draws an attempt at a grant as `client`. Nothing is sent.
    pub(crate) async fn begin(
        &self,
        generation: Generation,
        client: Held,
    ) -> Result<Begun, Refusal> {
        let job = Job::Exchange {
            generation,
            client,
            grant: Grant::Begin,
            timeout_ms: PROVIDER_WITHIN_MS,
        };
        match self.answered(job).await? {
            Answer::Begun { attempt, challenge } => Ok(Begun { attempt, challenge }),
            _ => Err(NOT_ITS_ANSWER),
        }
    }

    /// Trades `code` for the tokens of the account `attempt` is for.
    pub(crate) async fn code(
        &self,
        generation: Generation,
        attempt: Attempt,
        code: GrantCode,
        address: SocketAddr,
    ) -> Result<Tokens, Refusal> {
        let grant = Grant::Code {
            code,
            attempt: attempt.envelope,
            redirect_uri: attempt.redirect_uri,
            account: attempt.account,
            address,
        };
        self.tokens(generation, attempt.client, grant).await
    }

    /// Trades `account`'s refresh token for new ones, sealed under its
    /// binding at the next revision. One that was lost is asked again with
    /// the same envelope: the teller remembers what it came to for as long
    /// as it lives.
    pub(crate) async fn refresh(
        &self,
        generation: Generation,
        client: Held,
        account: Held,
        address: SocketAddr,
    ) -> Result<Tokens, Refusal> {
        let grant = Grant::Refresh { account, address };
        self.tokens(generation, client, grant).await
    }

    async fn tokens(
        &self,
        generation: Generation,
        client: Held,
        grant: Grant,
    ) -> Result<Tokens, Refusal> {
        let job = Job::Exchange {
            generation,
            client,
            grant,
            timeout_ms: PROVIDER_WITHIN_MS,
        };
        match self.answered(job).await? {
            Answer::Granted {
                envelope,
                expires_at,
                scopes,
            } => Ok(Tokens {
                envelope,
                expires_at,
                scopes,
            }),
            _ => Err(NOT_ITS_ANSWER),
        }
    }

    pub(crate) async fn disclose(
        &self,
        generation: Generation,
        values: Vec<Disclosing>,
        to: Recipient,
    ) -> Result<Disclosed, Refusal> {
        let job = Job::Disclose {
            generation,
            values,
            to,
        };
        match self.answered(job).await? {
            Answer::Disclosed(disclosed) => Ok(disclosed),
            _ => Err(NOT_ITS_ANSWER),
        }
    }

    /// Masks `raw` as it comes, of all that was `disclosed`. The first of it
    /// is asked for once the teller is ready.
    pub(crate) async fn mask(
        &self,
        generation: Generation,
        disclosed: Vec<Held>,
        raw: Source<Raw>,
    ) -> Result<Source<Result<Vec<u8>, Refusal>>, Refusal> {
        let job = Job::Mask {
            generation,
            disclosed,
        };
        let Reply { answer, rest } = self.asked(job, Body::Comes(raw)).await?;
        match answer {
            Answer::Masking => Ok(body_of(rest)),
            _ => Err(NOT_ITS_ANSWER),
        }
    }

    /// Whether `given` is the MAC of `body` under the secret `held` is.
    pub(crate) async fn verify(
        &self,
        generation: Generation,
        held: Held,
        scheme: MacScheme,
        body: Vec<u8>,
        given: &PresentedMac,
    ) -> Result<bool, Refusal> {
        let job = Job::Verify {
            generation,
            binding: held.binding,
            envelope: held.envelope,
            scheme,
            signature: b64::encode_url(&given.0),
        };
        match self.asked(job, Body::Whole(body)).await?.answer {
            Answer::Verified { valid } => Ok(valid),
            _ => Err(NOT_ITS_ANSWER),
        }
    }

    /// The teller's word that `key` answers for `home` in this opening.
    pub(crate) async fn vouch(
        &self,
        home: HomeId,
        generation: Generation,
        key: [u8; 32],
    ) -> Result<Vouched, Refusal> {
        let job = Job::Vouch {
            generation,
            home,
            key: b64::encode_url(&key),
        };
        let Answer::Vouched {
            home_key,
            until,
            sig,
        } = self.answered(job).await?
        else {
            return Err(NOT_ITS_ANSWER);
        };
        let sig = b64::decode_url(&sig).and_then(|sig| sig.try_into().ok());
        Ok(Vouched {
            home_key: HomeKey::parse(&home_key).ok_or(NOT_ITS_ANSWER)?,
            statement: Statement::of(key, until, sig.ok_or(NOT_ITS_ANSWER)?),
        })
    }

    pub(crate) async fn socket(
        &self,
        generation: Generation,
        held: Held,
        request: Upgrade,
    ) -> Result<Relayed, Refusal> {
        let job = Job::Socket {
            generation,
            binding: held.binding,
            envelope: held.envelope,
            head: request.head,
            address: request.address,
            message: request.message,
            timeout_ms: request.timeout_ms,
        };
        let Reply { answer, rest } = self.asked(job, Body::None).await?;
        match answer {
            Answer::Head { status, headers } => Ok(Relayed {
                status,
                headers,
                rest,
            }),
            _ => Err(NOT_ITS_ANSWER),
        }
    }
}

/// How long an account's provider may take over one step of its grant, in
/// milliseconds.
const PROVIDER_WITHIN_MS: u64 = 30_000;

/// What only the home's own rows say of a job: which envelopes it is of.
/// Nothing here opens one. A home binds its own once it has its rows
/// (`Custody::keeps`), and each asking reads them again.
///
/// A refusal is answered as it is to whoever asked `Custody`.
pub(crate) trait Kept: Send + Sync {
    /// The opening that asks.
    fn generation(&self) -> Generation;

    /// The secret the standing `of` shares with its sender. Of one that has
    /// none, or acts no more, `NOT_SIGNED`: a sender learns nothing else.
    fn signing(&self, of: StandingId) -> BoxFuture<'_, Result<Held, Refusal>>;

    /// Every credential any field of which `to` was disclosed, each once.
    fn disclosed(&self, to: Reader) -> BoxFuture<'_, Result<Vec<Held>, Refusal>>;

    /// The client `of`, as which a grant is begun.
    fn client(&self, of: EntryId) -> BoxFuture<'_, Result<Held, Refusal>>;

    /// What the account `of` is renewed with, as all of it stands at one
    /// moment, for whoever has leave to use its `revision`. One that is
    /// another account since is refused.
    fn renewal(&self, of: EntryId, revision: u64) -> BoxFuture<'_, Result<Renewal, Refusal>>;
}

/// The tokens an account has, and the client it is authorized as at its
/// provider.
pub(crate) struct Renewal {
    pub(crate) client: Held,
    pub(crate) account: Held,
}

/// An attempt at an account's grant, as it was begun. Whoever holds it spent
/// it.
pub(crate) struct Attempt {
    /// The client it was begun as.
    pub(crate) client: Held,
    /// As `Begun` answered it, under the client's binding.
    pub(crate) envelope: Envelope,
    /// The one its person was sent to the provider with.
    pub(crate) redirect_uri: String,
    /// What the account's tokens are sealed for.
    pub(crate) account: Box<Binding>,
}

/// What a step of a grant came to, for whoever keeps it.
pub(crate) enum Exchanged {
    /// The attempt is to be kept until its code comes, and its person sent
    /// to the provider with the challenge.
    Begun(Begun),
    /// The account's tokens, to be kept before anything is done with them.
    Granted(Granted),
}

impl Tokens {
    /// The same, as those of the account they are sealed for.
    fn of(self, binding: Box<Binding>) -> Granted {
        Granted {
            account: Held {
                binding,
                envelope: self.envelope,
            },
            expires_at: self.expires_at,
            scopes: self.scopes,
        }
    }
}

/// An account's new tokens and what they are sealed for.
pub(crate) struct Granted {
    pub(crate) account: Held,
    pub(crate) expires_at: Option<u64>,
    /// What was granted, where the provider says: else what was asked.
    pub(crate) scopes: Option<Vec<String>>,
}

#[derive(Clone)]
pub struct Custody {
    pub(crate) courier: Arc<dyn Courier>,
    /// The home's own rows, once it has them: the teller is greeted before.
    kept: Arc<OnceLock<Arc<dyn Kept>>>,
}

/// What the teller said when it was greeted.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Floor {
    /// The highest of each number it had been told, or none yet.
    pub floor: Option<Mark>,
    pub intake: IntakeKey,
}

/// One request to send with a credential in the place that is bound to.
#[derive(Clone, PartialEq, Eq)]
pub struct Attach {
    /// The line this request was allowed as: the digest whoever sends it
    /// asked leave under. A leave given for another is not used for it.
    pub line: Digest,
    pub head: RequestHead,
    /// The address the caller pinned for the URL's host.
    pub address: SocketAddr,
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

/// Who was disclosed something, and is masked for as long as they write.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Reader {
    /// One attempt of a run, by its fence.
    Attempt { run: RunId, attempt: Generation },
    /// The programs of one owner version, in one lifetime of their service.
    Session(SessionOwner),
}

impl Reader {
    /// Whoever opens what is sealed to `to`: the attempt whose call it
    /// answers, or the session it is the environment of. None where the call
    /// names no attempt of a run of `home`: Locus is told each run by the
    /// home that it is of.
    fn of(to: &Recipient, home: HomeId) -> Option<Self> {
        Some(match to {
            Recipient::Runner { call, .. } => {
                let (at, run) = instance::decode(&call.attempt.execution_id).ok()?;
                Self::Attempt {
                    run: RunId::parse(run).ok().filter(|_| at == home)?,
                    attempt: Generation::new(call.attempt.fence)?,
                }
            }
            Recipient::Session { owner, .. } => Self::Session(owner.clone()),
        })
    }
}

/// One piece of what a reader writes.
#[derive(Clone, PartialEq, Eq)]
pub enum Raw {
    Data(Vec<u8>),
    /// It stopped short, as a program's output does when the program is
    /// ended, and nothing follows. What could have begun a secret at its
    /// end is masked; at the end of what is whole it is passed on.
    Cut,
}

/// How much was written, and never what.
impl std::fmt::Debug for Raw {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Data(bytes) => write!(f, "{} raw bytes", bytes.len()),
            Self::Cut => f.write_str("cut"),
        }
    }
}

/// What a reader wrote, masked.
pub struct Masked {
    pub masked: Source<Result<Vec<u8>, Refusal>>,
}

/// The signature a sender presented, as it came. Nothing here compares it:
/// the teller, which holds the secret, does.
#[derive(Clone, PartialEq, Eq)]
pub struct PresentedMac(Vec<u8>);

impl PresentedMac {
    pub fn new(presented: Vec<u8>) -> Self {
        Self(presented)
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
    /// What its person is sent to the provider's page with.
    Begin,
    /// New tokens for the ones the account has.
    Refresh {
        /// The revision that whoever asks has leave to use.
        revision: u64,
        /// The address the caller pinned for the host of the provider's
        /// token endpoint.
        address: SocketAddr,
    },
}

/// Which step, and nothing a provider handed over.
impl std::fmt::Debug for GrantStep {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Begin => "begin",
            Self::Refresh { .. } => "refresh",
        })
    }
}

/// A WebSocket to open, and the one message its token goes in.
#[derive(Clone, PartialEq, Eq)]
pub struct Upgrade {
    /// The request that asks for it, which holds no credential.
    pub head: RequestHead,
    /// The address the caller pinned for the URL's host.
    pub address: SocketAddr,
    /// A JSON text with `{}` inside one string value.
    pub message: Template,
    /// How long the platform may take to answer.
    pub timeout_ms: u64,
}

/// What is asked for, and never what it says.
impl std::fmt::Debug for Upgrade {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{:?} for a socket", self.head)
    }
}

/// A connection the teller keeps open and passes through, for as long as
/// neither end ends it. Dropping it closes it.
///
/// One task holds it, and reads while it has nothing to say: either asking
/// may be dropped for the other, and nothing is lost.
pub struct Relayed {
    /// 101 where the platform opened it. After any other nothing comes, and
    /// nothing can be said.
    pub status: u16,
    pub headers: Vec<(String, String)>,
    rest: Box<dyn Rest>,
}

impl Relayed {
    /// The next bytes the platform sent, or none once it has hung up. A
    /// platform that sends the token back is hung up on, since nothing can
    /// be masked out of a WebSocket.
    pub async fn next(&mut self) -> Option<Result<Vec<u8>, Refusal>> {
        self.rest.next().await
    }

    /// Sends `bytes` behind all that was sent before them, and answers once
    /// the teller has them. A platform that takes nothing is waited for: no
    /// more is on its way than one end may have in flight. Dropped before
    /// it answers, the bytes still go out, as the connection is next used.
    pub async fn send(&mut self, bytes: Vec<u8>) -> Result<(), Refusal> {
        self.rest.say(Said::Data(bytes)).await
    }

    /// Has the message with the token in it go out, the first that the
    /// platform is sent: nothing is sent or ended before it. It goes once,
    /// and within 30 seconds of the head (`prima::teller::INJECT_WITHIN_MS`).
    pub async fn inject(&mut self) -> Result<(), Refusal> {
        self.rest.say(Said::Inject).await
    }

    /// Says that nothing more is sent. What the platform still says is read
    /// as before.
    pub async fn end(&mut self) -> Result<(), Refusal> {
        self.rest.say(Said::End).await
    }
}

impl Custody {
    /// The client of the teller that listens at `socket`.
    pub fn new(socket: &Path) -> Self {
        Self::over(Arc::new(Socket {
            path: socket.to_owned(),
        }))
    }

    /// The client of whoever answers what `courier` carries.
    pub(crate) fn over(courier: Arc<dyn Courier>) -> Self {
        Self {
            courier,
            kept: Arc::default(),
        }
    }

    /// Has `kept` say from now on what the home's rows hold, to every copy
    /// of this client. The first that is bound stays. One that holds this
    /// client itself keeps both alive for good.
    pub(crate) fn keeps(&self, kept: Arc<dyn Kept>) {
        let _ = self.kept.set(kept);
    }

    fn kept(&self) -> Result<&dyn Kept, Refusal> {
        Ok(self.kept.get().ok_or(NOTHING_KEPT)?.as_ref())
    }

    /// Greets the teller. With an `opening` it raises the floor, and serves
    /// nothing older again; without one it only answers.
    pub async fn hello(&self, home: HomeId, opening: Option<Opening>) -> Result<Floor, Refusal> {
        self.courier.hello(home, opening).await
    }

    /// The teller's word, by the key the home is known by, that `key` answers
    /// for it for now. An opening has one such key (`Core::vouched`).
    pub(crate) async fn vouch(
        &self,
        home: HomeId,
        generation: Generation,
        key: [u8; 32],
    ) -> Result<Vouched, Refusal> {
        self.courier.vouch(home, generation, key).await
    }

    /// Sends one request with the credential `allowed` names. The leave is
    /// for one line, and is used for no request that was asked under
    /// another.
    pub async fn send(&self, allowed: Allowed, request: Attach) -> Result<Attached, Refusal> {
        if allowed.line != request.line {
            return Err(NOT_THIS_REQUEST);
        }
        let (generation, held) = held(allowed)?;
        self.courier.send(generation, held, request).await
    }

    /// Has fields of credentials sealed for the one attempt or session that
    /// may read them: a runner's one value, or all of a session's
    /// environment. The values come back sealed to `to`, which says itself
    /// whose they are: each leave says its field and names that very reader,
    /// and the row that says so was committed with it. The home is shown
    /// none, and has no key that opens them: the teller seals to one that the
    /// home's Locus signed for.
    pub async fn disclose(
        &self,
        values: Vec<Allowed>,
        to: Recipient,
    ) -> Result<Disclosed, Refusal> {
        let mut oldest = None;
        let mut disclosing = Vec::with_capacity(values.len());
        for allowed in values {
            let leave = allowed.disclosure.ok_or(NOTHING_TO_DISCLOSE)?;
            let reader = Reader::of(&to, leave.home()).ok_or(NOTHING_TO_DISCLOSE)?;
            let (held, field) = leave.take(&reader).ok_or(NOTHING_TO_DISCLOSE)?;
            let generation = held.generation;
            // The teller asks of one opening: the first there was a value of.
            oldest = Some(oldest.map_or(generation, |oldest: Generation| oldest.min(generation)));
            disclosing.push(Disclosing {
                binding: Box::new(held.binding),
                envelope: held.envelope,
                field,
            });
        }
        let generation = oldest.ok_or(NOTHING_TO_DISCLOSE)?;
        self.courier.disclose(generation, disclosing, to).await
    }

    /// Opens the stream that masks what one attempt or session writes: raw
    /// bytes in, the same out with every credential it was disclosed
    /// masked wherever it is. It is as long as `raw` is, however long that
    /// says nothing. `raw` is asked for more as what is masked is read, and
    /// no faster than the teller takes it.
    pub async fn mask(&self, of: Reader, raw: Source<Raw>) -> Result<Masked, Refusal> {
        let kept = self.kept()?;
        let disclosed = kept.disclosed(of).await?;
        if disclosed.is_empty() {
            return Err(NOTHING_DISCLOSED);
        }
        let masked = self.courier.mask(kept.generation(), disclosed, raw).await?;
        Ok(Masked { masked })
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
        let kept = self.kept()?;
        let (held, generation) = (kept.signing(of).await?, kept.generation());
        let verified = self
            .courier
            .verify(generation, held, scheme, body.to_vec(), given);
        if verified.await? {
            Ok(Verified {
                standing: of,
                digest: Digest::of(body),
            })
        } else {
            Err(NOT_SIGNED)
        }
    }

    /// Trades the code a person came back with for the tokens of the account
    /// that `attempt`, which is spent, was for. The provider's token endpoint
    /// is dialed at `address`, which the caller pinned.
    /// The tokens stay with the teller, which answers their envelope, when
    /// they end and what they were granted. Nothing of it is kept here:
    /// whoever asks writes it down before it is used.
    pub(crate) async fn trade(
        &self,
        attempt: Attempt,
        code: GrantCode,
        address: SocketAddr,
    ) -> Result<Granted, Refusal> {
        let generation = self.kept()?.generation();
        let binding = attempt.account.clone();
        let tokens = self.courier.code(generation, attempt, code, address);
        Ok(tokens.await?.of(binding))
    }

    /// Takes one step of an account's grant at its provider: begins it as
    /// the client `entry`, or renews what the account `entry` holds. What
    /// comes of that is as `trade` has it.
    pub(crate) async fn exchange(
        &self,
        entry: EntryId,
        step: GrantStep,
    ) -> Result<Exchanged, Refusal> {
        let kept = self.kept()?;
        let generation = kept.generation();
        match step {
            GrantStep::Begin => {
                let client = kept.client(entry).await?;
                let begun = self.courier.begin(generation, client).await?;
                Ok(Exchanged::Begun(begun))
            }
            GrantStep::Refresh { revision, address } => {
                let Renewal { client, account } = kept.renewal(entry, revision).await?;
                let mut binding = account.binding.clone();
                binding.revision += 1;
                let tokens = self.courier.refresh(generation, client, account, address);
                Ok(Exchanged::Granted(tokens.await?.of(binding)))
            }
        }
    }

    /// Opens a connection a chat platform keeps open, with the bot's token
    /// placed once in the one message that carries it. Everything else is
    /// passed through as it is.
    pub async fn socket(&self, allowed: Allowed, request: Upgrade) -> Result<Relayed, Refusal> {
        let (generation, held) = held(allowed)?;
        self.courier.socket(generation, held, request).await
    }

    /// Seals a secret for keeping, under what the call itself said of it.
    pub(crate) async fn seal(
        &self,
        generation: Generation,
        binding: Binding,
        sealed: Sealed,
    ) -> Result<Envelope, Refusal> {
        self.courier.seal(generation, binding, sealed).await
    }

    /// Seals a stored secret again for no more than it was sealed for.
    pub(crate) async fn rewrap(
        &self,
        generation: Generation,
        held: Held,
        narrower: Binding,
    ) -> Result<Envelope, Refusal> {
        let narrower = Box::new(narrower);
        self.courier.rewrap(generation, held, narrower).await
    }
}

/// The credential `allowed` names as the teller is handed it, and the
/// opening that asks.
fn held(allowed: Allowed) -> Result<(Generation, Held), Refusal> {
    let Attachable {
        generation,
        binding,
        envelope,
        bound: _,
        ends_by: _,
    } = *allowed.credential.ok_or(NOTHING_TO_ATTACH)?;
    let binding = Box::new(binding);
    Ok((generation, Held { binding, envelope }))
}

/// The body is not signed with the standing's secret.
pub(crate) const NOT_SIGNED: Refusal = Refusal::new(
    Class::Unauthenticated,
    Reason::new("signature_refused"),
    "The signature on this doesn't match who it says it is from.",
);
pub(crate) const NOT_ITS_ANSWER: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("teller_answer_unknown"),
    "Credentials can't be used right now. Try again in a moment.",
);
/// The teller is not at its socket, or went away in the middle of a job
/// that does nothing outside it.
pub(crate) const UNAVAILABLE: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("credentials_unavailable"),
    "Credentials can't be used right now. Try again in a moment.",
);
/// The teller went away or fell silent with a job that asks somebody else,
/// before its answer or with a response's body unfinished, or it gave a
/// request up that may have gone out.
const UNCERTAIN: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("send_uncertain"),
    "The request may or may not have been sent. Check before you send it again.",
);
/// The other side answered more than the request's limits let anybody read.
/// What it did with the request is not known. A body that goes past them ends
/// so, by whichever way it came.
pub const ANSWER_TOO_LARGE: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("send_answer_too_large"),
    "The request may have gone through, but the response was too large to read.",
);
/// The other side answered with a part, or compressed, in which no credential
/// would be found: it is not passed on. What it did with the request is not
/// known.
pub const ANSWER_UNMASKABLE: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("send_answer_unmaskable"),
    "The response came in parts or compressed, which CYFR can't check, so it isn't passed on.",
);
/// A leave is used for the request it was given for.
const NOT_THIS_REQUEST: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("allowed_for_another"),
    "This isn't the request that was allowed.",
);
const NOTHING_TO_ATTACH: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("no_credential_allowed"),
    "This request was not allowed a credential.",
);
/// Nothing is disclosed but by a leave to show one field to this reader.
const NOTHING_TO_DISCLOSE: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("no_disclosure_allowed"),
    "This was not allowed to be shown a credential.",
);
/// The home's rows are not bound yet (`Custody::keeps`).
const NOTHING_KEPT: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("credentials_not_kept"),
    "Credentials can't be used right now. Try again in a moment.",
);
/// A mask is asked for whoever was disclosed something, and for no other.
const NOTHING_DISCLOSED: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("nothing_disclosed"),
    "No secret was shown that has to be hidden.",
);
/// Something was said over a socket that never opened, or has ended.
pub(crate) const SOCKET_OVER: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("connection_over"),
    "The connection has ended.",
);
/// A socket takes nothing before its one message.
pub(crate) const MESSAGE_FIRST: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("message_first"),
    "The bot has not signed in on this connection yet.",
);
/// And that once.
pub(crate) const MESSAGE_SPENT: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("message_spent"),
    "The bot has already signed in on this connection.",
);

/// What the teller's refusal is to the call that met it. Once some of the
/// request may have been `sent`, the rule it was given up by says nothing of
/// what the other side did with it, except where that is the other side's
/// own answer: its provider refused the grant. That it answered too much, or
/// in a form that is not passed on, is said, and is no less uncertain: a
/// request is measured before it is sent, so what was too large by then came
/// back.
pub(crate) fn refusal(why: TellerRefusal, sent: bool) -> Refusal {
    use TellerRefusal as Why;
    if sent && why != Why::GrantRefused {
        return match why {
            Why::TooLarge => ANSWER_TOO_LARGE,
            Why::Unmaskable => ANSWER_UNMASKABLE,
            _ => UNCERTAIN,
        };
    }
    let (class, reason, message) = match why {
        // The home asked what this wire has no place for, or of another
        // teller than its own: no caller can do anything about it.
        Why::Malformed => (
            Class::Internal,
            "teller_job_malformed",
            "Credentials can't be used right now. Try again in a moment.",
        ),
        Why::UnknownVersion => (
            Class::Internal,
            "teller_version_unknown",
            "Part of CYFR wasn't updated with the rest. Update CYFR again.",
        ),
        Why::OtherHome => (
            Class::Internal,
            "teller_of_another_home",
            "The credentials stored here belong to another CYFR.",
        ),
        Why::AnotherKey => (
            Class::Internal,
            "home_key_taken",
            "Something else is already running as this CYFR. Restart CYFR.",
        ),
        Why::Internal => (
            Class::Internal,
            "teller_failed",
            "Credentials can't be used right now. Try again in a moment.",
        ),
        Why::StaleGeneration => (
            Class::NotOwner,
            "stale_generation",
            "This CYFR was restarted. Try again.",
        ),
        Why::BindingMismatch => (
            Class::InvalidArgument,
            "binding_mismatch",
            "The secret was sealed for something else. Enter it again.",
        ),
        Why::BindingWidened => (
            Class::Forbidden,
            "binding_widened",
            "A saved credential can only be allowed less. To allow it more, enter it again.",
        ),
        Why::KindRefused => (
            Class::Forbidden,
            "kind_refused",
            "This kind of credential can't be used that way.",
        ),
        Why::NotDisclosable => (
            Class::Forbidden,
            "not_disclosable",
            "This credential can't be read by reagents or programs.",
        ),
        Why::FieldAbsent => (
            Class::InvalidArgument,
            "field_absent",
            "This credential has no such field, or a field has to be named.",
        ),
        Why::RecipientRefused => (
            Class::Forbidden,
            "recipient_refused",
            "What asked for this credential isn't allowed to read it.",
        ),
        Why::TemplateRefused => (
            Class::InvalidArgument,
            "template_refused",
            "The message has the credential in another place than its token.",
        ),
        Why::DestinationMismatch => (
            Class::Forbidden,
            "destination_mismatch",
            "The request goes outside the destination its credential is bound to.",
        ),
        Why::AddressRefused => (
            Class::Forbidden,
            "address_refused",
            "CYFR doesn't send anything to that address.",
        ),
        Why::HeaderRefused => (
            Class::InvalidArgument,
            "header_refused",
            "The request sets something that only its credential may, or a header that isn't \
             allowed.",
        ),
        Why::TooLarge => (
            Class::InvalidArgument,
            "too_large",
            "The request or its response is too large.",
        ),
        Why::Timeout => (
            Class::Timeout,
            "send_timeout",
            "The server stopped answering. Check what happened before you try again.",
        ),
        Why::ConnectFailed => (
            Class::Unavailable,
            "connect_failed",
            "The server couldn't be reached. Check its address, or try again later.",
        ),
        Why::TlsFailed => (
            Class::Unavailable,
            "tls_failed",
            "CYFR couldn't connect to the server securely. Check its address.",
        ),
        Why::Unmaskable => (
            Class::Internal,
            "unmaskable",
            "The response came in a form that could hide a credential, so it isn't passed on.",
        ),
        Why::CredentialEchoed => (
            Class::Internal,
            "credential_echoed",
            "The server sent the credential back, so the connection was closed.",
        ),
        // Its person can do something about the first, and time about the
        // second.
        Why::GrantRefused => (
            Class::SetupRequired,
            "grant_refused",
            "The account no longer allows this. Connect it again.",
        ),
        Why::GrantFailed => (
            Class::Unavailable,
            "grant_failed",
            "The account's provider gave an unexpected response. Try again later.",
        ),
        Why::Busy => (
            Class::RateLimited,
            "teller_busy",
            "Too many connections are open. Try again when one has closed.",
        ),
    };
    Refusal::new(class, Reason::new(reason), message)
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;
    use std::collections::BTreeMap;

    use prima::testkit::{own_vectors, text, unhex};
    use tokio::io::AsyncReadExt;
    use tokio::net::UnixListener;

    use super::*;

    /// The refusal behind `why`, in the order `TellerRefusal` has them: one
    /// that is added there has no place here, and does not compile.
    fn after(why: TellerRefusal) -> Option<TellerRefusal> {
        use TellerRefusal as Why;
        Some(match why {
            Why::Malformed => Why::UnknownVersion,
            Why::UnknownVersion => Why::StaleGeneration,
            Why::StaleGeneration => Why::OtherHome,
            Why::OtherHome => Why::AnotherKey,
            Why::AnotherKey => Why::BindingMismatch,
            Why::BindingMismatch => Why::BindingWidened,
            Why::BindingWidened => Why::KindRefused,
            Why::KindRefused => Why::NotDisclosable,
            Why::NotDisclosable => Why::FieldAbsent,
            Why::FieldAbsent => Why::RecipientRefused,
            Why::RecipientRefused => Why::TemplateRefused,
            Why::TemplateRefused => Why::DestinationMismatch,
            Why::DestinationMismatch => Why::AddressRefused,
            Why::AddressRefused => Why::HeaderRefused,
            Why::HeaderRefused => Why::TooLarge,
            Why::TooLarge => Why::Timeout,
            Why::Timeout => Why::TlsFailed,
            Why::TlsFailed => Why::ConnectFailed,
            Why::ConnectFailed => Why::Unmaskable,
            Why::Unmaskable => Why::CredentialEchoed,
            Why::CredentialEchoed => Why::GrantRefused,
            Why::GrantRefused => Why::GrantFailed,
            Why::GrantFailed => Why::Busy,
            Why::Busy => Why::Internal,
            Why::Internal => return None,
        })
    }

    #[test]
    fn every_refusal_of_the_tellers_has_a_reason_of_its_own_and_plain_words() {
        // What this client says by itself is told from what the teller does.
        let own = [
            NOT_SIGNED,
            NOT_ITS_ANSWER,
            UNAVAILABLE,
            UNCERTAIN,
            ANSWER_TOO_LARGE,
            ANSWER_UNMASKABLE,
            NOT_THIS_REQUEST,
            NOTHING_TO_ATTACH,
            NOTHING_TO_DISCLOSE,
            NOTHING_KEPT,
            NOTHING_DISCLOSED,
            SOCKET_OVER,
            MESSAGE_FIRST,
            MESSAGE_SPENT,
        ];
        let theirs = std::iter::successors(Some(TellerRefusal::Malformed), |why| after(*why));
        let theirs: Vec<_> = theirs.map(|why| refusal(why, false)).collect();
        assert_eq!(theirs.len(), 25);
        let mut said = BTreeMap::new();
        for refusal in own.into_iter().chain(theirs) {
            let (reason, message) = (refusal.reason.as_str(), refusal.message.to_string());
            assert!((10..=90).contains(&message.len()), "{reason}: {message}");
            assert!(message.ends_with('.'), "{reason}: {message}");
            let words = message.to_lowercase();
            for jargon in [
                "teller",
                "envelope",
                "binding",
                "generation",
                "template",
                "tls",
            ] {
                assert!(!words.contains(jargon), "{reason}: {message}");
            }
            assert_eq!(said.insert(reason.to_owned(), message), None, "{reason}");
        }
    }

    #[test]
    fn what_may_be_asked_again_is_told_by_its_class() {
        use TellerRefusal as Why;
        let class = |why| refusal(why, false).class;
        assert_eq!(class(Why::StaleGeneration), Class::NotOwner);
        assert_eq!(class(Why::Timeout), Class::Timeout);
        // Nothing of these went out, or nothing came of it.
        for why in [Why::ConnectFailed, Why::TlsFailed, Why::GrantFailed] {
            assert_eq!(class(why), Class::Unavailable);
        }
        assert_eq!(
            (UNAVAILABLE.class, UNCERTAIN.class),
            (Class::Unavailable, Class::Uncertain)
        );
    }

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
            answered = socket.job(job, Body::None) => answered.map(drop).unwrap_err(),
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
