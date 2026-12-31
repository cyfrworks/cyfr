// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The one stream to the runtime of the home's Locus, as an end of it
//! carries it on (`prima::locus::stream`): what this end asks, what the
//! other asks of it, and what says that both are still there.
//!
//! Every exchange waits by itself. What one sends goes out in turn with what
//! the others do, as far as the other end's credit for it goes. What comes is
//! kept for whoever is at it, who is lent more for what they take of it and
//! for nothing else: so there is never more here than the connection's credit
//! that nobody took, and an exchange that nobody reads holds up no other.
//! Nothing here knows what is asked.

use std::collections::{BTreeMap, VecDeque};
use std::convert::Infallible;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use prima::locus::stream::{
    Answer, Broken, CONNECTION_OWED, Control, ENDS_AFTER_MS, EXCHANGE_CREDIT, EXCHANGE_FIRST, End,
    Frame, HEAD_BYTES, Head, Hello, Ledger, MAX_DATA_BYTES, MAX_EXCHANGES, Open, PING_EVERY_MS,
    SILENT_FOR_MS, SPARE, Took, Unwelcome, Welcome,
};
use prima::locus::worker::Callback;
use prima::task::{Canceller, Token};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::{Notify, oneshot};
use tokio::time::{sleep, timeout};

const PING_EVERY: Duration = Duration::from_millis(PING_EVERY_MS);
const SILENT_FOR: Duration = Duration::from_millis(SILENT_FOR_MS);
/// How long the other end may take to take what is written at once: it is as
/// good as silent then.
const WRITTEN_WITHIN: Duration = Duration::from_millis(ENDS_AFTER_MS);
/// The most bytes of frames that wait for no credit and are not on their way:
/// more than all exchanges there may be need at once.
const MAX_SAID: usize = 1024 * 1024;

/// The home's exchanges that are kept for its kills, so that one is asked
/// however much else it asks.
const KEPT_FOR_KILLS: usize = 16;

/// Why a stream is over.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Over {
    /// Its connection is.
    Lost,
    /// No frame was heard whole for too long.
    Silent,
    /// The other end does not take what it is sent.
    Behind,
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

/// How far what the other end says in one exchange has come.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Came {
    /// There may be more.
    Some,
    /// That is all of it, which its reader is still to be told.
    Whole,
    /// Its reader was told so, or nobody can say.
    Over,
}

/// One exchange, from its opening until whoever is at it here lets go of it.
struct Its {
    /// What the other end asks, until somebody is found to answer it.
    asks: Option<Open>,
    answer: Option<Answer>,
    /// What came and was not taken, however many frames it came in.
    bytes: Vec<u8>,
    came: Came,
    /// Something of the above changed.
    news: Arc<Notify>,
    /// Has whoever is at it know that it is over, by the token.
    left: Canceller,
    gone: Token,
    waits: VecDeque<Waits>,
    /// How much the other end may have sent at the most that was not taken,
    /// and what was taken for which it has no credit back yet.
    window: u64,
    owed: u64,
}

impl Its {
    fn new(asks: Option<Open>) -> Self {
        let (left, gone) = Token::new();
        Self {
            asks,
            answer: None,
            bytes: Vec::new(),
            came: Came::Some,
            news: Arc::new(Notify::new()),
            left,
            gone,
            waits: VecDeque::new(),
            window: EXCHANGE_FIRST,
            owed: 0,
        }
    }
}

struct State {
    own: End,
    ledger: Ledger,
    /// Frames that wait for no credit, as they cross.
    says: Vec<u8>,
    its: BTreeMap<u32, Its>,
    /// How many of the other end's somebody is at.
    served: usize,
    /// The exchange that sent last.
    last: u32,
    /// What may still be lent to exchanges beyond their first.
    spare: u64,
    /// What was taken in all, for which the other end has no credit back yet.
    owed: u64,
    is_over: bool,
    /// More waits to be said than ever may.
    behind: Arc<Notify>,
}

impl State {
    /// Whether the other end opened `exchange`.
    const fn is_asked(&self, exchange: u32) -> bool {
        exchange % 2 != self.own.first() % 2
    }

    /// Has `says` go out before anything that waits for credit.
    fn says(&mut self, exchange: u32, says: Control) -> Result<(), Broken> {
        let frame = Frame::Control { exchange, says };
        let written = frame.write()?;
        self.ledger.sends(&frame)?;
        if self.says.len() + written.len() > MAX_SAID {
            // The stream ends without it.
            self.behind.notify_one();
            return Ok(());
        }
        self.says.extend(written);
        Ok(())
    }

    /// The exchange whose turn it is to send, of those that may.
    fn turn(&self) -> Option<u32> {
        let after = self.its.range(self.last.saturating_add(1)..);
        let mut by_turns = after.chain(self.its.range(..=self.last));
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
        let waits = self.its.get_mut(&exchange).map(|its| &mut its.waits);
        let Some((waits, next)) = waits.and_then(|waits| waits.pop_front().map(|it| (waits, it)))
        else {
            return Ok(None);
        };
        let Waits { bytes, sent, told } = next;
        let mut done = told;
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
                        told: done.take(),
                    });
                }
                Frame::Data {
                    exchange,
                    bytes: part,
                }
            }
        };
        let written = frame.write()?;
        self.ledger.sends(&frame)?;
        if let Some(told) = done {
            // Whoever stopped waiting needs no telling.
            let _ = told.send(());
        }
        self.settles(exchange);
        Ok(Some(written))
    }

    /// Has whoever is at `exchange` know, once it is over.
    fn settles(&mut self, exchange: u32) {
        if self.ledger.is_open(exchange) {
            return;
        }
        if let Some(its) = self.its.get_mut(&exchange) {
            its.waits.clear();
            its.left.cancel();
        }
    }

    /// `bytes` of `exchange` were taken, or never will be: the other end has
    /// the credit for them back once it is worth a frame. One that keeps on
    /// being read is lent more each time, while there is any to spare.
    fn took(&mut self, exchange: u32, bytes: usize) -> Result<(), Broken> {
        if self.is_over {
            return Ok(());
        }
        self.owed += bytes as u64;
        if let Some(its) = self.its.get_mut(&exchange)
            && its.came == Came::Some
            && self.ledger.is_open(exchange)
        {
            its.owed += bytes as u64;
            if its.owed >= its.window / 2 {
                let more = its.window.min(EXCHANGE_CREDIT - its.window).min(self.spare);
                its.window += more;
                self.spare -= more;
                let owed = std::mem::take(&mut its.owed) + more;
                self.says(exchange, Control::credit(owed))?;
            }
        }
        if self.owed >= CONNECTION_OWED {
            let owed = std::mem::take(&mut self.owed);
            self.says(0, Control::credit(owed))?;
        }
        Ok(())
    }

    /// Nothing that came in `exchange` is taken any more, and nobody can say
    /// what is still to.
    fn empties(&mut self, exchange: u32) -> Result<(), Broken> {
        let Some(its) = self.its.get_mut(&exchange) else {
            return Ok(());
        };
        its.came = Came::Over;
        its.waits.clear();
        let unread = std::mem::take(&mut its.bytes).len();
        self.spare += its.window - EXCHANGE_FIRST;
        its.window = EXCHANGE_FIRST;
        its.news.notify_one();
        self.took(exchange, unread)
    }

    /// What the other end asks that waits longest for somebody to answer it,
    /// while no more are at that than may be.
    fn unserved(&mut self) -> Option<(u32, Open)> {
        if self.served >= MAX_EXCHANGES {
            return None;
        }
        let mut waits = self.its.iter_mut();
        let next = waits.find_map(|(exchange, its)| Some((*exchange, its.asks.take()?)))?;
        self.served += 1;
        Some(next)
    }
}

struct Shared {
    state: Mutex<State>,
    /// There may be something to send.
    wakes: Notify,
    /// There may be somebody free to answer what the other end asks.
    asks: Notify,
    behind: Arc<Notify>,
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
    news: Arc<Notify>,
    /// Cancelled once nothing more is to be done in it: the other end waits
    /// for no answer, or has given all of its own, or the stream is over.
    pub(crate) gone: Token,
}

/// Ends all that is open with the stream. What came whole is still there for
/// whoever waits for it.
struct Ends<'l>(&'l Line);

impl Drop for Ends<'_> {
    fn drop(&mut self) {
        let mut state = self.0.0.state();
        state.is_over = true;
        // Nobody will answer what nobody was found for.
        state.its.retain(|_, its| its.asks.is_none());
        for its in state.its.values_mut() {
            if its.came == Came::Some {
                its.came = Came::Over;
                its.bytes.clear();
            }
            its.waits.clear();
            its.news.notify_one();
            its.left.cancel();
        }
    }
}

impl Line {
    pub(crate) fn new(own: End) -> Self {
        let behind = Arc::new(Notify::new());
        Self(Arc::new(Shared {
            state: Mutex::new(State {
                own,
                ledger: Ledger::new(own),
                says: Vec::new(),
                its: BTreeMap::new(),
                served: 0,
                last: 0,
                spare: SPARE,
                owed: 0,
                is_over: false,
                behind: behind.clone(),
            }),
            wakes: Notify::new(),
            asks: Notify::new(),
            behind,
        }))
    }

    /// Asks for `op` with `body`. None where nothing was asked: the stream is
    /// over, or has no room for one more, of which the last few of a home's
    /// are for its kills. One whose answer is still read has its room.
    pub(crate) fn opens(&self, op: &str, header: Option<&str>, body: Vec<u8>) -> Option<Exchange> {
        let mut state = self.0.state();
        let number = state.ledger.next().filter(|_| !state.is_over)?;
        let own = state.its.keys().filter(|it| !state.is_asked(**it));
        let kept = state.own == End::Home && op != Callback::Kill.name();
        let most = MAX_EXCHANGES - if kept { KEPT_FOR_KILLS } else { 0 };
        (own.count() < most).then_some(())?;
        let open = Open {
            op: op.to_owned(),
            bytes: body.len() as u64,
            header: header.map(str::to_owned),
        };
        state.says(number, Control::Open(open)).ok()?;
        let mut its = Its::new(None);
        if !body.is_empty() {
            its.waits.push_back(Waits {
                bytes: Some(body),
                sent: 0,
                told: None,
            });
        }
        let (news, gone) = (its.news.clone(), its.gone.clone());
        state.its.insert(number, its);
        drop(state);
        self.0.wakes.notify_one();
        Some(Exchange {
            line: self.clone(),
            number,
            news,
            gone,
        })
    }

    /// Carries the stream on over its connection until it is over, and has
    /// `answers` answer what the other end asks, no more at once than may be
    /// open. All that is open is lost with it, however it ends.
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
            over = self.reads(&mut from) => over,
            over = self.writes(&mut to) => over,
            over = self.pings() => over,
            never = self.serves(answers) => match never {},
            () = self.0.behind.notified() => Err(Over::Behind),
        };
        match over {
            Err(over) => over,
            Ok(never) => match never {},
        }
    }

    async fn reads(&self, from: &mut (impl AsyncRead + Unpin)) -> Result<Infallible, Over> {
        loop {
            let frame = read(from).await?;
            self.takes(frame)?;
            // It may have brought credit, and may be owed some.
            self.0.wakes.notify_one();
        }
    }

    async fn writes(&self, to: &mut (impl AsyncWrite + Unpin)) -> Result<Infallible, Over> {
        loop {
            let next = self.0.state().next()?;
            let is_all = next.is_none();
            let writes = async {
                match next {
                    Some(bytes) => to.write_all(&bytes).await,
                    None => to.flush().await,
                }
            };
            let written = timeout(WRITTEN_WITHIN, writes).await;
            written.map_err(|_| Over::Behind)??;
            if is_all {
                self.0.wakes.notified().await;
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

    /// Has `answers` answer each thing the other end asks, in its turn.
    async fn serves(&self, answers: impl Fn(Asked)) -> Infallible {
        loop {
            while let Some(asked) = self.asked() {
                answers(asked);
            }
            self.0.asks.notified().await;
        }
    }

    fn asked(&self) -> Option<Asked> {
        let mut state = self.0.state();
        let (number, open) = state.unserved()?;
        let its = state.its.get(&number)?;
        let exchange = Exchange {
            line: self.clone(),
            number,
            news: its.news.clone(),
            gone: its.gone.clone(),
        };
        Some(Asked { open, exchange })
    }

    /// Takes a frame of the other end's.
    fn takes(&self, frame: Frame) -> Result<(), Broken> {
        let mut state = self.0.state();
        let state = &mut *state;
        let exchange = frame.exchange();
        let took = state.ledger.takes(&frame)?;
        if took == Took::Late {
            // Its exchange is over here, whatever is still read of it, and
            // nobody is left to take what comes of it.
            return match frame {
                Frame::Data { bytes, .. } => state.took(exchange, bytes.len()),
                Frame::Control { .. } => Ok(()),
            };
        }
        let its = state.its.get_mut(&exchange);
        match frame {
            Frame::Data { bytes, .. } => match its.filter(|its| its.came == Came::Some) {
                Some(its) => its.bytes.extend(bytes),
                // Nobody is left to take it.
                None => state.took(exchange, bytes.len())?,
            },
            Frame::Control { says, .. } => match says {
                Control::Open(open) => {
                    state.its.insert(exchange, Its::new(Some(open)));
                    self.0.asks.notify_one();
                }
                Control::Answer(answer) => {
                    if let Some(its) = its {
                        its.answer = Some(answer);
                    }
                }
                Control::Cancel(_) => {
                    let is_unserved = its.is_some_and(|its| its.asks.is_some());
                    state.empties(exchange)?;
                    if is_unserved {
                        state.its.remove(&exchange);
                    }
                }
                // The first three open a stream, and the ledger has none of
                // them later.
                Control::Hello(_)
                | Control::Welcome(_)
                | Control::Refused(_)
                | Control::Ping(_)
                | Control::Credit(_)
                | Control::End(_) => {}
            },
        }
        if let Some(its) = state.its.get_mut(&exchange) {
            if took == (Took::Its { is_whole: true }) && its.came == Came::Some {
                its.came = Came::Whole;
            }
            its.news.notify_one();
        }
        state.settles(exchange);
        Ok(())
    }
}

impl Exchange {
    /// What the other end says next in it, all that came of it at once. None
    /// once nothing more comes: it was cancelled, or lost with the stream,
    /// unless all of it was heard.
    pub(crate) async fn next(&mut self) -> Option<Heard> {
        loop {
            {
                let mut state = self.line.0.state();
                let its = state.its.get_mut(&self.number)?;
                if let Some(answer) = its.answer.take() {
                    return Some(Heard::Answer(answer));
                }
                if !its.bytes.is_empty() {
                    let bytes = std::mem::take(&mut its.bytes);
                    // A frame of so little is always one.
                    let _ = state.took(self.number, bytes.len());
                    drop(state);
                    self.line.0.wakes.notify_one();
                    return Some(Heard::Bytes(bytes));
                }
                match its.came {
                    Came::Some => {}
                    Came::Whole => {
                        its.came = Came::Over;
                        return Some(Heard::Whole);
                    }
                    Came::Over => return None,
                }
            }
            self.news.notified().await;
        }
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
        state.settles(self.number);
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

    /// Ends an answer that declared no length, and is ready once that is said.
    pub(crate) async fn ends(&self) -> Result<(), Over> {
        self.waits(None).await
    }

    async fn waits(&self, bytes: Option<Vec<u8>>) -> Result<(), Over> {
        let (told, is_sent) = oneshot::channel();
        {
            let mut state = self.line.0.state();
            let is_open = state.ledger.is_open(self.number) && !state.is_over;
            let its = state.its.get_mut(&self.number).filter(|_| is_open);
            its.ok_or(Over::Lost)?.waits.push_back(Waits {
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
            let _ = state.empties(self.number);
            if state.is_asked(self.number) {
                state.served -= 1;
            }
            state.its.remove(&self.number)
        };
        if let Some(its) = its {
            its.left.cancel();
        }
        self.line.0.wakes.notify_one();
        self.line.0.asks.notify_one();
    }
}

/// The next frame, all of which is here in time, however slowly it comes. How
/// long it is is known, and refused, before there is room for it.
pub(crate) async fn read(from: &mut (impl AsyncRead + Unpin)) -> Result<Frame, Over> {
    let reads = async {
        let mut head = [0; HEAD_BYTES];
        from.read_exact(&mut head).await?;
        let head = Head::read(&head)?;
        let mut payload = vec![0; head.bytes];
        from.read_exact(&mut payload).await?;
        Ok::<_, Over>(Frame::read(head, payload)?)
    };
    let read = timeout(SILENT_FOR, reads).await;
    read.map_err(|_| Over::Silent)?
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
