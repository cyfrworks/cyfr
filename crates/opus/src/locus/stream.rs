// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The one stream to the runtime of the home's Locus, as an end of it
//! carries it on (`prima::locus::stream`): what this end asks, what the
//! other asks of it, and what says that both are still there.
//!
//! Every exchange waits by itself. What one sends goes out in turn with what
//! the others do, as far as the other end's credit for it goes, and what
//! comes is given to whoever reads it: one that nobody reads any further
//! holds up no other. Nothing here knows what is asked.

use std::collections::{BTreeMap, VecDeque};
use std::convert::Infallible;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use prima::locus::stream::{
    Answer, Broken, CONNECTION_CREDIT, Control, EXCHANGE_CREDIT, End, Frame, HEAD_BYTES, Head,
    Hello, Ledger, MAX_DATA_BYTES, MAX_EXCHANGES, Open, PING_EVERY_MS, SILENT_FOR_MS, Took,
    Unwelcome, Welcome,
};
use prima::task::{Canceller, Token};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::{Notify, mpsc, oneshot};
use tokio::time::{sleep, timeout};

const PING_EVERY: Duration = Duration::from_millis(PING_EVERY_MS);
const SILENT_FOR: Duration = Duration::from_millis(SILENT_FOR_MS);

/// Why a stream is over.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Over {
    /// Its connection is.
    Lost,
    /// Nothing was heard for too long.
    Silent,
    /// The other end said what has no place here.
    Broken(Broken),
}

impl From<std::io::Error> for Over {
    fn from(_: std::io::Error) -> Self {
        Self::Lost
    }
}

impl From<Broken> for Over {
    fn from(why: Broken) -> Self {
        Self::Broken(why)
    }
}

/// What the other end says in one exchange.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Heard {
    Answer(Answer),
    Bytes(Vec<u8>),
    /// That was all of it.
    Whole,
}

/// What this end still has to send in one exchange.
struct Waits {
    /// None for the end of an answer that declared no length.
    bytes: Option<Vec<u8>>,
    /// How much of them is on its way.
    sent: usize,
    /// Whoever waits until all of it is.
    told: Option<oneshot::Sender<()>>,
}

/// One exchange, while it is open here.
struct Its {
    hears: mpsc::UnboundedSender<Heard>,
    /// Has whoever is at it know that it is over.
    left: Canceller,
    waits: VecDeque<Waits>,
    /// What was read of it, for which the other end has no credit back yet.
    owed: u64,
}

struct State {
    ledger: Ledger,
    /// Frames that wait for no credit, as they cross.
    says: Vec<u8>,
    open: BTreeMap<u32, Its>,
    /// The exchange that sent last.
    last: u32,
    /// What came in all, for which the other end has no credit back yet.
    owed: u64,
    is_over: bool,
}

impl State {
    /// Has `says` go out before anything that waits for credit.
    fn says(&mut self, exchange: u32, says: Control) -> Result<(), Broken> {
        let frame = Frame::Control { exchange, says };
        let written = frame.write()?;
        self.ledger.sends(&frame)?;
        self.says.extend(written);
        Ok(())
    }

    /// Keeps `exchange`, for whoever is at it.
    fn keeps(&mut self, exchange: u32) -> (mpsc::UnboundedReceiver<Heard>, Token) {
        let (hears, heard) = mpsc::unbounded_channel();
        let (left, gone) = Token::new();
        let its = Its {
            hears,
            left,
            waits: VecDeque::new(),
            owed: 0,
        };
        self.open.insert(exchange, its);
        (heard, gone)
    }

    /// The exchange whose turn it is to send, of those that may.
    fn turn(&self) -> Option<u32> {
        let after = self.open.range(self.last.saturating_add(1)..);
        let mut by_turns = after.chain(self.open.range(..=self.last));
        let goes = |exchange: u32, its: &Its| {
            let next = its.waits.front();
            next.is_some_and(|it| it.bytes.is_none() || self.ledger.may_send(exchange) > 0)
        };
        let next = by_turns.find(|(exchange, its)| goes(**exchange, its));
        next.map(|(exchange, _)| *exchange)
    }

    /// The bytes that go out next, and none while all that waits waits for
    /// credit.
    fn next(&mut self) -> Result<Option<Vec<u8>>, Broken> {
        if !self.says.is_empty() {
            return Ok(Some(std::mem::take(&mut self.says)));
        }
        let Some(exchange) = self.turn() else {
            return Ok(None);
        };
        self.last = exchange;
        let may = usize::try_from(self.ledger.may_send(exchange)).unwrap_or(usize::MAX);
        let waits = self.open.get_mut(&exchange).map(|its| &mut its.waits);
        let Some((waits, next)) = waits.and_then(|waits| waits.pop_front().map(|it| (waits, it)))
        else {
            return Ok(None);
        };
        let Waits { bytes, sent, told } = next;
        let frame = match bytes {
            None => Frame::Control {
                exchange,
                says: Control::END,
            },
            Some(bytes) => {
                let end = bytes.len().min(sent + may.min(MAX_DATA_BYTES));
                let part = bytes.get(sent..end).unwrap_or_default().to_vec();
                if end < bytes.len() {
                    waits.push_front(Waits {
                        bytes: Some(bytes),
                        sent: end,
                        told,
                    });
                } else if let Some(told) = told {
                    // Whoever stopped waiting needs no telling.
                    let _ = told.send(());
                }
                Frame::Data {
                    exchange,
                    bytes: part,
                }
            }
        };
        let written = frame.write()?;
        self.ledger.sends(&frame)?;
        if !self.ledger.is_open(exchange) {
            self.open.remove(&exchange);
        }
        Ok(Some(written))
    }

    /// Gives the other end back the credit it is owed of `exchange`, or of
    /// all, once that is worth a frame.
    fn lends(&mut self, exchange: u32) -> Result<(), Broken> {
        let (owed, most) = match exchange {
            0 => (&mut self.owed, CONNECTION_CREDIT),
            exchange => match self.open.get_mut(&exchange) {
                Some(its) => (&mut its.owed, EXCHANGE_CREDIT),
                None => return Ok(()),
            },
        };
        if *owed < most / 2 {
            return Ok(());
        }
        let owed = std::mem::take(owed);
        self.says(exchange, Control::credit(owed))
    }
}

struct Shared {
    own: End,
    state: Mutex<State>,
    /// There may be something to send.
    wakes: Notify,
}

impl Shared {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

/// One end of a stream whose hello was welcomed. Clones are the same end.
#[derive(Clone)]
pub(crate) struct Line(Arc<Shared>);

/// What the other end asks.
pub(crate) struct Asked {
    pub(crate) open: Open,
    pub(crate) exchange: Exchange,
}

/// One exchange, for whoever is at it here. One that is let go of before it
/// is over is cancelled.
pub(crate) struct Exchange {
    line: Line,
    number: u32,
    heard: mpsc::UnboundedReceiver<Heard>,
    /// Cancelled once nothing more is to be done in it: the other end waits
    /// for no answer, or has given all of its own, or the stream is over.
    pub(crate) gone: Token,
}

/// Ends all that is open with the stream.
struct Ends<'l>(&'l Line);

impl Drop for Ends<'_> {
    fn drop(&mut self) {
        let open = {
            let mut state = self.0.0.state();
            state.is_over = true;
            std::mem::take(&mut state.open)
        };
        open.values().for_each(|its| its.left.cancel());
    }
}

impl Line {
    pub(crate) fn new(own: End) -> Self {
        Self(Arc::new(Shared {
            own,
            state: Mutex::new(State {
                ledger: Ledger::new(own),
                says: Vec::new(),
                open: BTreeMap::new(),
                last: 0,
                owed: 0,
                is_over: false,
            }),
            wakes: Notify::new(),
        }))
    }

    /// Asks for `op` with `body`. None where nothing was asked: the stream is
    /// over, or has no room for one more.
    pub(crate) fn opens(&self, op: &str, header: Option<&str>, body: Vec<u8>) -> Option<Exchange> {
        let mut state = self.0.state();
        let number = state.ledger.next().filter(|_| !state.is_over)?;
        (state.ledger.count(self.0.own) < MAX_EXCHANGES).then_some(())?;
        let open = Open {
            op: op.to_owned(),
            bytes: body.len() as u64,
            header: header.map(str::to_owned),
        };
        state.says(number, Control::Open(open)).ok()?;
        let (heard, gone) = state.keeps(number);
        if let Some(its) = state.open.get_mut(&number).filter(|_| !body.is_empty()) {
            its.waits.push_back(Waits {
                bytes: Some(body),
                sent: 0,
                told: None,
            });
        }
        drop(state);
        self.0.wakes.notify_one();
        Some(Exchange {
            line: self.clone(),
            number,
            heard,
            gone,
        })
    }

    /// Carries the stream on over its connection until it is over, and has
    /// `answers` answer what the other end asks. All that is open is lost
    /// with it, however it ends.
    pub(crate) async fn carries<R, W>(
        &self,
        mut from: R,
        mut to: W,
        answers: impl Fn(Asked),
    ) -> Over
    where
        R: AsyncRead + Unpin,
        W: AsyncWrite + Unpin,
    {
        let _ends = Ends(self);
        let over = tokio::select! {
            over = self.reads(&mut from, answers) => over,
            over = self.writes(&mut to) => over,
            over = self.pings() => over,
        };
        match over {
            Err(over) => over,
            Ok(never) => match never {},
        }
    }

    async fn reads(
        &self,
        from: &mut (impl AsyncRead + Unpin),
        answers: impl Fn(Asked),
    ) -> Result<Infallible, Over> {
        loop {
            let frame = read(from).await?;
            if let Some(asked) = self.takes(frame)? {
                answers(asked);
            }
            // It may have brought credit, and may be owed some.
            self.0.wakes.notify_one();
        }
    }

    async fn writes(&self, to: &mut (impl AsyncWrite + Unpin)) -> Result<Infallible, Over> {
        loop {
            let next = self.0.state().next()?;
            match next {
                Some(bytes) => to.write_all(&bytes).await?,
                None => {
                    to.flush().await?;
                    self.0.wakes.notified().await;
                }
            }
        }
    }

    async fn pings(&self) -> Result<Infallible, Over> {
        loop {
            sleep(PING_EVERY).await;
            self.0.state().says(0, Control::PING)?;
            self.0.wakes.notify_one();
        }
    }

    /// Takes a frame of the other end's, and answers what it asks by it.
    fn takes(&self, frame: Frame) -> Result<Option<Asked>, Broken> {
        let mut state = self.0.state();
        let exchange = frame.exchange();
        let took = state.ledger.takes(&frame)?;
        let (mut asked, mut over) = (None, None);
        let heard = match frame {
            Frame::Data { bytes, .. } => {
                state.owed += bytes.len() as u64;
                state.lends(0)?;
                Some(Heard::Bytes(bytes))
            }
            Frame::Control { says, .. } => match says {
                Control::Open(open) => {
                    let (heard, gone) = state.keeps(exchange);
                    let line = self.clone();
                    let exchange = Exchange {
                        line,
                        number: exchange,
                        heard,
                        gone,
                    };
                    asked = Some(Asked { open, exchange });
                    None
                }
                Control::Answer(answer) => Some(Heard::Answer(answer)),
                Control::Cancel(_) => {
                    over = state.open.remove(&exchange);
                    None
                }
                // The first three open a stream, and the ledger has none of
                // them later.
                Control::Hello(_)
                | Control::Welcome(_)
                | Control::Refused(_)
                | Control::Ping(_)
                | Control::Credit(_)
                | Control::End(_) => None,
            },
        };
        let is_open = state.ledger.is_open(exchange);
        if let Some(its) = state.open.get_mut(&exchange) {
            // Whoever is at it may have let go of it, and then hears nothing.
            if let Some(heard) = heard {
                let _ = its.hears.send(heard);
            }
            if took == (Took::Its { is_whole: true }) {
                let _ = its.hears.send(Heard::Whole);
            }
        }
        if !is_open {
            over = over.or_else(|| state.open.remove(&exchange));
        }
        // Whoever is woken by it may ask something of this stream at once.
        drop(state);
        if let Some(its) = over {
            its.left.cancel();
        }
        Ok(asked)
    }
}

impl Exchange {
    /// What the other end says next in it. None once nothing more comes: it
    /// was cancelled, or lost with the stream, unless all of it was heard.
    pub(crate) async fn next(&mut self) -> Option<Heard> {
        let heard = self.heard.recv().await?;
        if let Heard::Bytes(bytes) = &heard {
            let mut state = self.line.0.state();
            if let Some(its) = state.open.get_mut(&self.number) {
                its.owed += bytes.len() as u64;
                // A frame of so little is always one.
                let _ = state.lends(self.number);
            }
            drop(state);
            self.line.0.wakes.notify_one();
        }
        Some(heard)
    }

    /// All the bytes that are still to come. None where they do not all come,
    /// or are more than `most`.
    pub(crate) async fn whole(&mut self, most: usize) -> Option<Vec<u8>> {
        let mut whole = Vec::new();
        loop {
            match self.next().await? {
                Heard::Bytes(bytes) if whole.len() + bytes.len() <= most => whole.extend(bytes),
                Heard::Whole => return Some(whole),
                Heard::Bytes(_) | Heard::Answer(_) => return None,
            }
        }
    }

    /// Answers it at `status`. `bytes` is how long the answer is, and none
    /// for one that goes on until `ends`.
    pub(crate) fn answers(&self, status: u16, bytes: Option<usize>) {
        let bytes = bytes.map(|bytes| bytes as u64);
        let mut state = self.line.0.state();
        if !state.ledger.is_open(self.number) {
            return;
        }
        // Who asked is told nothing, and no more is said, if it could not be.
        let _ = state.says(self.number, Control::Answer(Answer { status, bytes }));
        if !state.ledger.is_open(self.number) {
            state.open.remove(&self.number);
        }
        drop(state);
        self.line.0.wakes.notify_one();
    }

    /// Sends `bytes`, and is ready once they are on their way.
    pub(crate) async fn sends(&self, bytes: Vec<u8>) -> Result<(), Over> {
        if bytes.is_empty() {
            return Ok(());
        }
        self.waits(Some(bytes)).await
    }

    /// Ends an answer that declared no length.
    pub(crate) async fn ends(&self) -> Result<(), Over> {
        self.waits(None).await
    }

    async fn waits(&self, bytes: Option<Vec<u8>>) -> Result<(), Over> {
        let (told, is_sent) = oneshot::channel();
        {
            let mut state = self.line.0.state();
            let its = state.open.get_mut(&self.number).ok_or(Over::Lost)?;
            its.waits.push_back(Waits {
                bytes,
                sent: 0,
                told: Some(told),
            });
        }
        self.line.0.wakes.notify_one();
        is_sent.await.map_err(|_| Over::Lost)
    }
}

impl Drop for Exchange {
    fn drop(&mut self) {
        let its = {
            let mut state = self.line.0.state();
            if state.ledger.is_open(self.number) && !state.is_over {
                // It is said of an exchange that is open, which it may be.
                let _ = state.says(self.number, Control::CANCEL);
            }
            state.open.remove(&self.number)
        };
        drop(its);
        self.line.0.wakes.notify_one();
    }
}

/// Fills `into`, however slowly it comes, as long as it comes.
async fn fills(from: &mut (impl AsyncRead + Unpin), into: &mut [u8]) -> Result<(), Over> {
    let mut at = 0;
    while let Some(rest) = into.get_mut(at..).filter(|rest| !rest.is_empty()) {
        let read = timeout(SILENT_FOR, from.read(rest)).await;
        match read.map_err(|_| Over::Silent)?? {
            0 => return Err(Over::Lost),
            read => at += read,
        }
    }
    Ok(())
}

/// The next frame. How long it is is known, and refused, before there is room
/// for it.
pub(crate) async fn read(from: &mut (impl AsyncRead + Unpin)) -> Result<Frame, Over> {
    let mut head = [0; HEAD_BYTES];
    fills(from, &mut head).await?;
    let head = Head::read(&head)?;
    let mut payload = vec![0; head.bytes];
    fills(from, &mut payload).await?;
    Ok(Frame::read(head, payload)?)
}

/// Why a hello is not welcomed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum NotWelcomed {
    Refused(Unwelcome),
    Over(Over),
}

impl<T: Into<Over>> From<T> for NotWelcomed {
    fn from(why: T) -> Self {
        Self::Over(why.into())
    }
}

/// Says `hello` over a new connection, and reads how it is taken.
pub(crate) async fn greets(
    hello: Hello,
    from: &mut (impl AsyncRead + Unpin),
    to: &mut (impl AsyncWrite + Unpin),
) -> Result<Welcome, NotWelcomed> {
    let hello = Frame::Control {
        exchange: 0,
        says: Control::Hello(hello),
    };
    to.write_all(&hello.write()?).await?;
    to.flush().await?;
    match read(from).await? {
        Frame::Control {
            says: Control::Welcome(welcome),
            ..
        } => Ok(welcome),
        Frame::Control {
            says: Control::Refused(refused),
            ..
        } => Err(NotWelcomed::Refused(refused.why)),
        Frame::Control { .. } | Frame::Data { .. } => Err(Broken::OutOfOrder.into()),
    }
}

#[cfg(test)]
#[path = "stream/tests.rs"]
pub(crate) mod tests;
