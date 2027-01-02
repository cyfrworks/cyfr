// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the home's Locus asks it over their stream: a runner's call, read,
//! verified and answered under its attempt's own keys, and what the runtime
//! says of its runners, which is its own to say.
//!
//! A header is verified before a byte of its body is read, and what is wrong
//! with it, or with the body it names, is said in the clear. Whatever else a
//! call is answered is sealed for the runner that made it.

use std::collections::hash_map::Entry;
use std::collections::{BTreeSet, HashMap, HashSet, VecDeque};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use prima::digest::Digest;
use prima::json::{Members, Value};
use prima::locus::envelope::{MAX_BODY_BYTES, write_error, write_ok};
use prima::locus::host_api::{
    CallFields, Callback, Frame, Frames, Half, MAX_ANSWER_BYTES, MAX_CHUNK_BYTES,
    MAX_FRAME_MESSAGE_BYTES, Standing, admission, read_call,
};
use prima::locus::stream::Open;
use prima::locus::worker::AttemptKeys;
use prima::mac::{Unverified, WINDOW_MS};
use prima::task::Token;
use prima::{Generation, RunId};
use sanctum::Attached;
use tokio::time::{Instant, timeout};

use crate::Opus;
use crate::core::budget::Kind;
use crate::locus::stream::{Asked, Exchange, Over};
use crate::locus::{LocusClient, now_ms, random};
use crate::runs::LEASE_MS;

/// One call of a runner, its header verified and its body opened.
pub(crate) struct Call {
    /// The Locus whose runner makes it.
    pub(crate) locus: Arc<LocusClient>,
    pub(crate) fields: CallFields,
    pub(crate) callback: Callback,
    pub(crate) args: Members,
    /// Cancelled once the runner that made it waits for no answer.
    pub(crate) gone: Token,
}

/// Why an attached request was not sent, or what came of it is not passed
/// on, as its guest is told.
pub(crate) struct NotSent {
    pub(crate) kind: &'static str,
    pub(crate) message: String,
}

/// What a call is answered.
pub(crate) enum Answer {
    Ok(Value),
    /// A child: what admits it, which its Locus's runtime opens, and beside that
    /// what the runner alone does.
    Admitted {
        admits: Value,
        answer: Value,
    },
    /// Nothing at all. What was asked may have been done, and nobody can say:
    /// its runner tells its guest so, where any answer would say that it was
    /// or that it was not.
    Unsure,
    /// A refusal by name, with what it carries beside it.
    Refused {
        error: &'static str,
        fields: Members,
    },
    /// An admitted attached request: its response as frames under the
    /// runner's own id for the call, or the one frame that says why not.
    Frames {
        call_id: String,
        sent: Result<Attached, NotSent>,
        /// When the response's body is waited for no longer.
        until: Instant,
    },
}

impl Answer {
    pub(crate) fn refused(error: &'static str) -> Self {
        Self::Refused {
            error,
            fields: Members::new(),
        }
    }

    /// A refusal the runner hands its guest.
    pub(crate) fn guest(kind: &str, message: &str) -> Self {
        let fields = [
            ("message".to_owned(), Value::from(message)),
            ("type".to_owned(), Value::from(kind)),
        ];
        Self::Refused {
            error: "guest_error",
            fields: fields.into(),
        }
    }

    /// A call that began, or was done, and failed, which its runner tells its
    /// guest as that and as no refusal.
    pub(crate) fn failed(message: &str) -> Self {
        Self::refused("failed").with("message", message.into())
    }

    /// The same answer, naming more beside its refusal.
    pub(crate) fn with(self, name: &str, value: Value) -> Self {
        match self {
            Self::Refused { error, mut fields } => {
                fields.insert(name.to_owned(), value);
                Self::Refused { error, fields }
            }
            other => other,
        }
    }
}

/// The most nonces that are held of what guests ask in one attempt, and in all
/// of the home's: past 500 calls and 4,000 a second for as long as one is held,
/// each of which the home's one writer commits.
const MAX_NONCES: usize = 32_768;
const MAX_HOME_NONCES: usize = 262_144;
/// The most attempts that have a share at once. A share is room for the calls
/// that no guest asks (`Use::most`), and is an attempt's from its claim until its
/// close or the end of its lease, whether or not it is used. So a run is not lost
/// for what it or another asked, and a home without a share to give claims no
/// more.
const MAX_SHARES: usize = 2_048;

/// What a call is made for. Each is counted by itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Use {
    Guest,
    /// Giving back children that were not started.
    GiveBack,
    /// Its attempt's claim, its reagent and its lease.
    Life,
    Close,
}

impl Use {
    const ALL: usize = 4;

    const fn of(callback: Callback) -> Self {
        match callback {
            Callback::ReleaseChild => Self::GiveBack,
            Callback::Attach | Callback::FetchArtifact | Callback::Renew => Self::Life,
            Callback::Complete | Callback::Fail => Self::Close,
            _ => Self::Guest,
        }
    }

    /// How many are held of one attempt. A runner makes each call twice at the
    /// most.
    const fn most(self) -> usize {
        match self {
            Self::Guest => MAX_NONCES,
            Self::GiveBack => 2 * Kind::Children.most().spent as usize,
            Self::Life | Self::Close => 16,
        }
    }
}

/// How long a nonce is held: past it no header that was heard by then verifies.
const HELD_MS: u64 = 2 * WINDOW_MS;

/// How long an attempt has its share from each call of its life: past what its
/// lease can be renewed until by that call, however late that is answered.
const SHARE_MS: u64 = LEASE_MS + HELD_MS;

/// Who presents a nonce: a run's attempt.
pub(crate) type Presenter = (RunId, Generation);

/// Why a call is not heard, as its nonce says.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Unheard {
    /// Its header verifies no more.
    Late,
    /// It was presented before.
    Again,
    /// No more are held just now. Nothing is written down of it.
    Full,
}

/// The nonces each open attempt presented of late. One that is presented twice
/// is a call made twice.
#[derive(Default)]
pub(crate) struct Nonces(Mutex<Presented>);

#[derive(Default)]
struct Presented {
    /// The latest time that anything here was looked at.
    latest: u64,
    of: HashMap<Presenter, Its>,
    /// All of them as they came.
    in_turn: VecDeque<One>,
    /// How many of them guests asked for.
    asked: usize,
    /// Until when each share is whose.
    shares: BTreeSet<(u64, Presenter)>,
}

/// What is held of one attempt.
#[derive(Default)]
struct Its {
    /// Each by its digest, so that a long one takes no more than another.
    all: HashSet<Digest>,
    /// How many of them are for each use.
    of: [usize; Use::ALL],
    /// Until when it has a share.
    share: Option<u64>,
}

struct One {
    at: u64,
    who: Presenter,
    nonce: Digest,
    of: Use,
}

/// A nonce as a runner draws one.
#[cfg(any(test, feature = "testkit"))]
fn drawn() -> String {
    prima::b64::encode_url(&random::<9>().expect("the machine gives random bytes"))
}

impl Nonces {
    /// Writes down that `who` presents `nonce` for the first time, in a header of
    /// the time `ts`. What is let go of, and whether the header verifies still,
    /// are of one time (`Presented::now`).
    fn presents(
        &self,
        who: Presenter,
        nonce: &str,
        ts: u64,
        of: Use,
        clock: impl FnOnce() -> u64,
    ) -> Result<(), Unheard> {
        let mut held = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let now = held.now(clock);
        if ts.abs_diff(now) > WINDOW_MS {
            return Err(Unheard::Late);
        }
        let nonce = Digest::of(nonce.as_bytes());
        let its = held.of.get(&who);
        if its.is_some_and(|its| its.all.contains(&nonce)) {
            return Err(Unheard::Again);
        }
        let has_room = its.map_or(0, |its| its.of[of as usize]) < of.most()
            && match of {
                Use::Guest => held.asked < MAX_HOME_NONCES,
                Use::GiveBack | Use::Life => held.sets_aside(who, now + SHARE_MS),
                Use::Close => held.sets_aside(who, now + HELD_MS),
            };
        if !has_room {
            return Err(Unheard::Full);
        }
        let its = held.of.entry(who).or_default();
        its.all.insert(nonce);
        its.of[of as usize] += 1;
        held.asked += usize::from(of == Use::Guest);
        held.in_turn.push_back(One {
            at: now,
            who,
            nonce,
            of,
        });
        Ok(())
    }

    /// Sets a share aside for `who`, which is claimed now. False where there is
    /// none to give.
    pub(crate) fn sets_aside(&self, who: Presenter) -> bool {
        let mut held = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let now = held.now(now_ms);
        held.sets_aside(who, now + SHARE_MS)
    }

    /// The guest of `who` asks as often as is held of one attempt.
    #[cfg(any(test, feature = "testkit"))]
    pub(crate) fn fills(&self, who: Presenter) {
        for _ in 0..MAX_NONCES {
            let _ = self.presents(who, &drawn(), now_ms(), Use::Guest, now_ms);
        }
    }

    /// Every share that is left goes to an attempt that nobody makes.
    #[cfg(any(test, feature = "testkit"))]
    pub(crate) fn has_no_share_left(&self) {
        for n in 0..MAX_SHARES as u64 {
            self.sets_aside((RunId::mint(n, [0; 10]), Generation::FIRST));
        }
    }

    /// How many are held of all of the home's.
    #[cfg(any(test, feature = "testkit"))]
    pub(crate) fn held(&self) -> usize {
        let held = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        held.in_turn.len()
    }
}

impl Presented {
    /// The time by `clock`, with what is over by then let go of. It never goes
    /// back, though the clock may be set back: a header that nothing is held of
    /// any more would verify once again.
    fn now(&mut self, clock: impl FnOnce() -> u64) -> u64 {
        self.latest = self.latest.max(clock());
        self.lets_go(self.latest);
        self.latest
    }

    /// `who` has a share until `until`, if it has one or there is one left.
    fn sets_aside(&mut self, who: Presenter, until: u64) -> bool {
        let had = self.of.get(&who).and_then(|its| its.share);
        if had.is_none() && self.shares.len() >= MAX_SHARES {
            return false;
        }
        if let Some(had) = had {
            self.shares.remove(&(had, who));
        }
        self.shares.insert((until, who));
        self.of.entry(who).or_default().share = Some(until);
        true
    }

    /// Lets go of what is over at `now`, and looks at nothing else.
    fn lets_go(&mut self, now: u64) {
        let is_over = |one: &mut One| now.saturating_sub(one.at) > HELD_MS;
        while let Some(one) = self.in_turn.pop_front_if(is_over) {
            self.asked -= usize::from(one.of == Use::Guest);
            self.changes(one.who, |its| {
                its.all.remove(&one.nonce);
                its.of[one.of as usize] -= 1;
            });
        }
        while let Some(&(until, who)) = self.shares.first()
            && until < now
        {
            self.shares.pop_first();
            self.changes(who, |its| its.share = None);
        }
    }

    /// Changes what is held of `who`, which is nothing once that is all gone.
    fn changes(&mut self, who: Presenter, change: impl FnOnce(&mut Its)) {
        if let Entry::Occupied(mut its) = self.of.entry(who) {
            change(its.get_mut());
            if its.get().all.is_empty() && its.get().share.is_none() {
                its.remove();
            }
        }
    }
}

/// How long the other side has to send a call's body, and to take each piece
/// of its answer. They bound the wire alone: how long a call may take to
/// decide is its own.
const BODY_WITHIN: Duration = Duration::from_secs(30);
const WRITE_WITHIN: Duration = Duration::from_secs(30);
/// How long a call that asks nobody else has to be through once its runner
/// waits for it no more.
const LEFT_WITHIN: Duration = Duration::from_secs(1);

/// Why a call is answered nothing, or only a part of its answer: it is
/// cancelled where it is, which says that nobody can say.
struct Untold;

impl From<Over> for Untold {
    fn from(_: Over) -> Self {
        Self
    }
}

/// Sends a piece of an answer, for whoever takes it in time.
async fn sends(to: &Exchange, bytes: Vec<u8>) -> Result<(), Untold> {
    let sent = timeout(WRITE_WITHIN, to.sends(bytes)).await;
    Ok(sent.map_err(|_| Untold)??)
}

/// Answers `body` whole.
async fn answer(to: &Exchange, status: u16, body: String) -> Result<(), Untold> {
    to.answers(status, Some(body.len()));
    sends(to, body.into_bytes()).await
}

/// Refuses in the clear: a body may be left unread behind it.
async fn refuse(to: &Exchange, status: u16, error: &str) -> Result<(), Untold> {
    answer(to, status, write_error(error, &Members::new())).await
}

/// Answers what `locus` asks. What cannot be is cancelled.
pub(crate) async fn answers(opus: Arc<Opus>, locus: Arc<LocusClient>, asked: Asked) {
    let Asked { open, mut exchange } = asked;
    let _ = one(&opus, &locus, &open, &mut exchange).await;
}

async fn one(
    opus: &Opus,
    locus: &Arc<LocusClient>,
    open: &Open,
    exchange: &mut Exchange,
) -> Result<(), Untold> {
    let Some(callback) = Callback::from_name(&open.op) else {
        return refuse(exchange, 404, "not_found").await;
    };
    // A runner's call is made under keys of its attempt's, and what the
    // runtime says itself under none.
    let header = open.header.as_deref();
    if callback.is_report() == header.is_some() {
        return refuse(exchange, 401, "malformed").await;
    }
    if usize::try_from(open.bytes).map_or(true, |bytes| bytes > MAX_BODY_BYTES) {
        return refuse(exchange, 413, "too_large").await;
    }
    match header {
        None => report(opus, locus, callback, exchange).await,
        Some(header) => call(opus, locus, callback, header, exchange).await,
    }
}

/// The body of what is asked, once all of it came.
async fn body(exchange: &mut Exchange) -> Result<Vec<u8>, Untold> {
    let body = timeout(BODY_WITHIN, exchange.whole(MAX_BODY_BYTES)).await;
    body.ok().flatten().ok_or(Untold)
}

/// Answers what the runtime says of its runners.
async fn report(
    opus: &Opus,
    locus: &Arc<LocusClient>,
    callback: Callback,
    exchange: &mut Exchange,
) -> Result<(), Untold> {
    let body = body(exchange).await?;
    let reported = match read_call(callback, &body) {
        Ok(args) => opus.host_report(locus, callback, &args).await,
        Err(why) => Err(why.name()),
    };
    let told = match reported {
        Ok(()) => write_ok(&Value::Bool(true)),
        Err(error) => write_error(error, &Members::new()),
    };
    answer(exchange, 200, told).await
}

/// Answers one call of a runner.
async fn call(
    opus: &Opus,
    locus: &Arc<LocusClient>,
    callback: Callback,
    header: &str,
    exchange: &mut Exchange,
) -> Result<(), Untold> {
    let Ok(endpoint) = locus.endpoint() else {
        return refuse(exchange, 401, "bad_mac").await;
    };
    let now = now_ms();
    let store = opus.sanctum.store();
    let member = store.activation().to_string();
    let standing = Standing {
        generation: store.generation().get(),
        member: &member,
    };
    let keys_of = |attempt: &_| endpoint.root.attempt_keys(attempt);
    let (fields, keys, named) = match CallFields::verify(header, now, standing, keys_of) {
        Ok(verified) => verified,
        Err(why) => return refuse(exchange, 401, why.name()).await,
    };
    let sealed_as = |half: Half, plain: &str| {
        let iv = random().map_err(|_| Untold)?;
        let sealed = fields.seal(&keys.seal, half, plain.as_bytes(), &iv);
        sealed.map_err(|_| Untold)
    };
    let seal = |plain: &str| sealed_as(Half::Answer, plain);
    let unheard = |error| seal(&write_error(error, &Members::new()));
    match opus.presenter(locus, &fields).await {
        Ok(Some(who)) => {
            let (nonce, of) = (&fields.nonce, Use::of(callback));
            match opus.nonces.presents(who, nonce, fields.ts, of, now_ms) {
                Ok(()) => {}
                Err(Unheard::Late) => {
                    return refuse(exchange, 401, Unverified::OutsideWindow.name()).await;
                }
                Err(Unheard::Again) => return refuse(exchange, 401, "replayed").await,
                // Nothing was done for it, and its runner is told so.
                Err(Unheard::Full) => return answer(exchange, 200, unheard("unavailable")?).await,
            }
        }
        // A call of an attempt that is over changes nothing, however often it
        // is made.
        Ok(None) => {}
        Err(error) => return answer(exchange, 200, unheard(error)?).await,
    }
    let body = body(exchange).await?;
    if Digest::of(&body) != named {
        return refuse(exchange, 401, "bad_mac").await;
    }
    let opened = std::str::from_utf8(&body).ok();
    let opened = opened.and_then(|sealed| fields.open(&keys.seal, Half::Body, sealed).ok());
    let Some(plain) = opened else {
        return refuse(exchange, 400, "unsealable").await;
    };
    let told = match read_call(callback, &plain) {
        Ok(args) => {
            let gone = exchange.gone.clone();
            let call = Call {
                locus: locus.clone(),
                fields: fields.clone(),
                callback,
                args,
                gone: gone.clone(),
            };
            let mut answered = std::pin::pin!(opus.host_call(call));
            tokio::select! {
                answer = &mut answered => answer,
                () = gone.cancelled() => {
                    match callback {
                        // What was asked for the runner is let go of, and the
                        // call writes down what is to be known of that.
                        Callback::AttachedFetch | Callback::ToolCall => drop(answered.await),
                        _ => drop(timeout(LEFT_WITHIN, answered).await),
                    }
                    return Err(Untold);
                }
            }
        }
        Err(why) => Answer::refused(why.name()),
    };
    let mut sealed = match told {
        Answer::Ok(value) => seal(&write_ok(&value))?,
        Answer::Admitted { admits, answer } => admission(
            &sealed_as(Half::Admits, &write_ok(&admits))?,
            &seal(&write_ok(&answer))?,
        ),
        Answer::Refused { error, fields } => seal(&write_error(error, &fields))?,
        Answer::Unsure => return Err(Untold),
        Answer::Frames {
            call_id,
            sent,
            until,
        } => {
            let gone = exchange.gone.clone();
            return tokio::select! {
                told = frames(exchange, &keys, &call_id, sent, until) => told,
                () = gone.cancelled() => Err(Untold),
            };
        }
    };
    // The keeper reads an answer to a bound, and takes one past it for none:
    // it is told so in an answer it can read.
    if sealed.len() > MAX_ANSWER_BYTES {
        sealed = seal(&write_error("too_large", &Members::new()))?;
    }
    answer(exchange, 200, sealed).await
}

/// What a guest is told of a response that broke off.
const BROKE_OFF: &str = "request_failed";

/// Sends an attached request's answer as it comes: a head, its chunks and an
/// end, or an error in the place of whichever could not be had.
async fn frames(
    to: &Exchange,
    keys: &AttemptKeys,
    call_id: &str,
    sent: Result<Attached, NotSent>,
    until: Instant,
) -> Result<(), Untold> {
    let mut frames = Frames::new(&keys.seal, call_id);
    to.answers(200, None);
    let mut sealed = |frame: Frame| {
        let iv = random().map_err(|_| Untold)?;
        frames.write(&frame, &iv).map_err(|_| Untold)
    };
    let error = |kind: &str, message: &str| {
        // A sentence is cut where a character ends.
        let mut end = message.len().min(MAX_FRAME_MESSAGE_BYTES);
        while !message.is_char_boundary(end) {
            end -= 1;
        }
        Frame::Error {
            kind: kind.to_owned(),
            message: message[..end].to_owned(),
        }
    };
    match sent {
        Err(why) => sends(to, sealed(error(why.kind, &why.message))?).await?,
        Ok(mut response) => {
            let head = Frame::Head {
                status: response.status,
                headers: response.headers,
            };
            sends(to, sealed(head)?).await?;
            let mut last = Frame::End;
            loop {
                let next = tokio::time::timeout_at(until, response.body.next());
                let piece = match next.await {
                    Ok(Some(piece)) => piece,
                    Ok(None) => break,
                    // A response that stalls is ended here, and said so.
                    Err(_) => {
                        last = error(
                            "timeout",
                            "The server stopped answering. Check what happened before you try again.",
                        );
                        break;
                    }
                };
                match piece {
                    Ok(bytes) => {
                        for chunk in bytes.chunks(MAX_CHUNK_BYTES) {
                            sends(to, sealed(Frame::Chunk(chunk.to_vec()))?).await?;
                        }
                    }
                    Err(why) => {
                        last = error(BROKE_OFF, &why.message);
                        break;
                    }
                }
            }
            sends(to, sealed(last)?).await?;
        }
    }
    let ended = timeout(WRITE_WITHIN, to.ends()).await;
    Ok(ended.map_err(|_| Untold)??)
}

#[cfg(test)]
mod tests {
    use std::sync::LazyLock;

    use prima::locus::stream::{self, Control};

    use super::*;
    use crate::locus::stream::Heard;
    use crate::locus::stream::tests::{Answerers, Raw};
    use crate::testkit::locus::runtime::Pair;

    fn attempt(run: usize, of: u64) -> Presenter {
        (
            RunId::mint(run as u64, [1; 10]),
            Generation::new(of).unwrap(),
        )
    }

    /// The most of one use that a test presents.
    const DRAWN: usize = MAX_NONCES + 10;

    /// The `n`th nonce for `of`, which is another for each and the same whenever
    /// it is asked for.
    fn nonce(of: Use, n: usize) -> &'static str {
        static ALL: LazyLock<Vec<String>> =
            LazyLock::new(|| (0..Use::ALL * DRAWN).map(|_| drawn()).collect());
        assert!(n < DRAWN);
        &ALL[of as usize * DRAWN + n]
    }

    impl Nonces {
        /// `who` presents its nonce `n`, in a header made at the time `at` that it
        /// is heard.
        fn hears(&self, who: Presenter, of: Use, n: usize, at: u64) -> Result<(), Unheard> {
            self.presents(who, nonce(of, n), at, of, || at)
        }
    }

    #[test]
    fn a_nonce_is_fresh_once_for_its_attempt_for_as_long_as_its_header_verifies() {
        let nonces = Nonces::default();
        let drawn = drawn();
        // Its runner's clock goes before the home's as far as it may.
        let ts = 1_000 + WINDOW_MS;
        let presents = |who, at: u64| nonces.presents(who, &drawn, ts, Use::Guest, || at);
        let (one, other) = (attempt(1, 1), attempt(2, 1));
        assert_eq!(presents(one, 1_000), Ok(()));
        assert_eq!(presents(one, 1_001), Err(Unheard::Again));
        // Another's is its own, and so is that of the run's next attempt.
        assert_eq!(presents(other, 1_001), Ok(()));
        assert_eq!(presents(attempt(1, 2), 1_001), Ok(()));
        assert_eq!(presents(one, 1_000 + 2 * WINDOW_MS), Err(Unheard::Again));
        assert_eq!(presents(one, 1_001 + 2 * WINDOW_MS), Err(Unheard::Late));
        assert_eq!(presents(other, 1_002 + 2 * WINDOW_MS), Err(Unheard::Late));
        assert_eq!(held(&nonces), 0);
    }

    /// A copy of a call can verify, wait for its attempt's row, and come to be
    /// written down only after another call had the first let go of.
    #[test]
    fn a_copy_that_was_held_up_does_not_follow_a_nonce_that_was_let_go_of() {
        let nonces = Nonces::default();
        let (busy, other) = (attempt(1, 1), attempt(2, 1));
        let ts = WINDOW_MS;
        let copy = drawn();
        let copied = |clock: &dyn Fn() -> u64| nonces.presents(busy, &copy, ts, Use::Guest, clock);
        assert_eq!(copied(&|| 0), Ok(()));
        for n in 1..MAX_NONCES {
            assert_eq!(nonces.hears(busy, Use::Guest, n, 0), Ok(()));
        }
        // It verifies to the last, and the other is a moment later.
        assert_eq!(copied(&|| HELD_MS), Err(Unheard::Again));
        let later = HELD_MS + 1;
        assert_eq!(nonces.hears(other, Use::Guest, 0, later), Ok(()));
        assert_eq!(held(&nonces), 1);
        // The time is none that was read before the others were written down.
        let clock = || {
            assert!(nonces.0.try_lock().is_err());
            later
        };
        assert_eq!(copied(&clock), Err(Unheard::Late));
        assert_eq!(held(&nonces), 1);
        // The home's clock is set back to where it verified.
        assert_eq!(copied(&|| HELD_MS), Err(Unheard::Late));
        assert_eq!(held(&nonces), 1);
        // What is called from then on is heard, and is let go of no later.
        let (back, on) = (drawn(), drawn());
        let is_heard = |n: &str, ts, at: u64| nonces.presents(other, n, ts, Use::Guest, || at);
        assert_eq!(is_heard(&back, HELD_MS, HELD_MS), Ok(()));
        assert_eq!(is_heard(&back, HELD_MS, HELD_MS), Err(Unheard::Again));
        assert_eq!(is_heard(&on, later + HELD_MS, later + HELD_MS + 1), Ok(()));
        assert_eq!(held(&nonces), 1);
    }

    /// A child's claim has what is over let go of as well.
    #[test]
    fn a_share_that_is_set_aside_makes_no_old_header_good_again() {
        let nonces = Nonces::default();
        let at = now_ms() - HELD_MS - 1;
        let ts = at + WINDOW_MS;
        let old = drawn();
        let presents = |at| nonces.presents(attempt(1, 1), &old, ts, Use::Guest, || at);
        assert_eq!(presents(at), Ok(()));
        assert!(nonces.sets_aside(attempt(2, 1)));
        assert_eq!(held(&nonces), 0);
        assert_eq!(presents(at + HELD_MS), Err(Unheard::Late));
    }

    /// How many are held, once each way of counting them came to the same.
    fn held(nonces: &Nonces) -> usize {
        let of = nonces.0.lock().unwrap();
        let all: usize = of.of.values().map(|its| its.all.len()).sum();
        let of_each = of.of.values().flat_map(|its| its.of).sum::<usize>();
        let asked: usize = of.of.values().map(|its| its.of[Use::Guest as usize]).sum();
        let shares = of.of.values().filter(|its| its.share.is_some()).count();
        assert_eq!((all, asked, shares), (of_each, of.asked, of.shares.len()));
        assert_eq!(all, of.in_turn.len());
        all
    }

    #[test]
    fn an_attempt_that_calls_without_end_is_held_up_alone_until_its_first_calls_are_old() {
        let nonces = Nonces::default();
        let (busy, other) = (attempt(1, 1), attempt(2, 1));
        let presents = |who, n: usize, at| nonces.hears(who, Use::Guest, n, at);
        assert_eq!(presents(busy, 0, 0), Ok(()));
        for n in 1..MAX_NONCES {
            assert_eq!(presents(busy, n, 1), Ok(()));
        }
        for n in MAX_NONCES..MAX_NONCES + 10 {
            assert_eq!(presents(busy, n, 1), Err(Unheard::Full));
        }
        // What is refused takes no place, and what was heard is still known.
        assert_eq!(held(&nonces), MAX_NONCES);
        assert_eq!(presents(busy, 0, 1), Err(Unheard::Again));
        assert_eq!(presents(other, 0, 1), Ok(()));
        // One of its calls is old, which makes room for one.
        let later = HELD_MS + 1;
        assert_eq!(presents(busy, MAX_NONCES, later), Ok(()));
        assert_eq!(presents(busy, MAX_NONCES + 1, later), Err(Unheard::Full));
        // Nothing stays of whoever calls no more.
        assert_eq!(presents(other, 1, 2 * later), Ok(()));
        assert_eq!(held(&nonces), 1);
        assert_eq!(nonces.0.lock().unwrap().of.len(), 1);
    }

    #[test]
    fn a_home_holds_no_more_than_so_many_however_many_attempts_call() {
        let nonces = Nonces::default();
        let presents = |who, n: usize, at| nonces.hears(attempt(who, 1), Use::Guest, n, at);
        for n in 0..MAX_HOME_NONCES {
            assert_eq!(presents(n / MAX_NONCES, n % MAX_NONCES, 0), Ok(()));
        }
        let next = MAX_HOME_NONCES / MAX_NONCES;
        assert_eq!(presents(next, 0, 0), Err(Unheard::Full));
        // Whoever has asked as much, and whoever has asked nothing, still says
        // what no guest asks. None of that is without end, or takes another's.
        let uses = [Use::GiveBack, Use::Life, Use::Close];
        for who in [attempt(0, 1), attempt(next, 1)] {
            for of in uses {
                for n in 0..of.most() {
                    assert_eq!(nonces.hears(who, of, n, 0), Ok(()));
                }
                assert_eq!(nonces.hears(who, of, of.most(), 0), Err(Unheard::Full));
                assert_eq!(nonces.hears(who, of, 0, 0), Err(Unheard::Again));
            }
        }
        let share: usize = uses.into_iter().map(Use::most).sum();
        assert_eq!(held(&nonces), MAX_HOME_NONCES + 2 * share);
        assert_eq!(presents(next, 0, HELD_MS + 1), Ok(()));
        assert_eq!(held(&nonces), 1);
    }

    /// Runs that end as soon as they began leave no room for more of them, and
    /// take none of what one that goes on needs, whether or not it called of
    /// late.
    #[test]
    fn a_run_that_goes_on_has_its_share_however_many_others_begin_and_end() {
        let nonces = Nonces::default();
        let goes_on = attempt(0, 1);
        assert_eq!(nonces.hears(goes_on, Use::Life, 0, 0), Ok(()));
        let mut began = 1;
        let claims = |who, at| nonces.hears(attempt(who, 1), Use::Life, 0, at);
        // Those that ended give theirs back once nothing is held of them.
        for at in [0, HELD_MS + 1, 2 * (HELD_MS + 1)] {
            for _ in 1..MAX_SHARES {
                assert_eq!(claims(began, at), Ok(()));
                let close = nonces.hears(attempt(began, 1), Use::Close, 0, at);
                assert_eq!(close, Ok(()));
                began += 1;
            }
            assert_eq!(claims(began, at), Err(Unheard::Full));
            assert_eq!(nonces.0.lock().unwrap().shares.len(), MAX_SHARES);
        }
        // It called nothing for as long as its lease lasts.
        assert_eq!(claims(began, LEASE_MS), Err(Unheard::Full));
        for of in [Use::Life, Use::GiveBack, Use::Close] {
            assert_eq!(nonces.hears(goes_on, of, 1, LEASE_MS), Ok(()));
        }
        // One whose lease ended and that said nothing more leaves its own.
        let nonces = Nonces::default();
        for who in 0..MAX_SHARES {
            assert_eq!(nonces.hears(attempt(who, 1), Use::Life, 0, 0), Ok(()));
        }
        let next = attempt(MAX_SHARES, 1);
        assert_eq!(
            nonces.hears(next, Use::Life, 0, SHARE_MS),
            Err(Unheard::Full)
        );
        assert_eq!(nonces.hears(next, Use::Life, 0, SHARE_MS + 1), Ok(()));
        assert_eq!(held(&nonces), 1);
        assert_eq!(nonces.0.lock().unwrap().of.len(), 1);
    }

    /// A body that gives one piece and then never another.
    struct Stalls(Option<Vec<u8>>);

    impl sanctum::Items<Result<Vec<u8>, prima::Refusal>> for Stalls {
        fn next(&mut self) -> prima::task::BoxFuture<'_, Option<Result<Vec<u8>, prima::Refusal>>> {
            let piece = self.0.take();
            Box::pin(async move {
                match piece {
                    Some(piece) => Some(Ok(piece)),
                    None => std::future::pending().await,
                }
            })
        }
    }

    #[tokio::test(start_paused = true)]
    async fn a_response_that_stalls_is_ended_as_a_timeout_at_its_deadline() {
        let keys = Arc::new(AttemptKeys {
            call: prima::Secret::new(random().unwrap()),
            seal: prima::Secret::new(random().unwrap()),
        });
        let call_id = prima::b64::encode_url(&random::<16>().unwrap());
        let began = Instant::now();
        let until = began + Duration::from_secs(180);
        let (its_keys, its_id) = (keys.clone(), call_id.clone());
        let answers = Answerers::default();
        let sends = move |asked: Asked| {
            let (keys, call_id) = (its_keys.clone(), its_id.clone());
            async move {
                let response = Attached {
                    status: 200,
                    headers: Vec::new(),
                    body: sanctum::Source::new(Stalls(Some(b"half".to_vec()))),
                };
                let told = frames(&asked.exchange, &keys, &call_id, Ok(response), until);
                assert!(told.await.is_ok());
            }
        };
        let pair = Pair::new(answers.by(sends), drop);
        let asked = pair.locus.opens("attached_fetch", None, Vec::new());
        let mut asked = asked.unwrap();
        let answer = asked.next().await;
        let expected = prima::locus::stream::Answer {
            status: 200,
            bytes: None,
        };
        assert_eq!(answer, Some(Heard::Answer(expected)));
        let sent = asked.whole(usize::MAX).await.unwrap();
        assert_eq!(began.elapsed().as_secs(), 180);
        answers.are_through().await;

        // What was sent is a head, the piece that came, and the error that
        // says the rest did not.
        let mut reader = Frames::new(&keys.seal, &call_id);
        let (mut read, mut rest) = (Vec::new(), sent.as_slice());
        while let Some((length, after)) = rest.split_first_chunk::<4>() {
            let (frame, after) = after.split_at(u32::from_be_bytes(*length) as usize);
            read.push(reader.read(frame).unwrap());
            rest = after;
        }
        let [
            Frame::Head { status: 200, .. },
            Frame::Chunk(piece),
            Frame::Error { kind, .. },
        ] = read.as_slice()
        else {
            panic!("a head, a chunk and an error: {} frames", read.len())
        };
        assert_eq!((piece.as_slice(), kind.as_str()), (&b"half"[..], "timeout"));
        assert!(reader.done());
    }

    #[tokio::test(start_paused = true)]
    async fn a_body_that_does_not_come_is_waited_for_so_long_and_no_longer() {
        let answers = Answerers::default();
        let mut raw = Raw::new(answers.by(|asked| async move {
            let mut exchange = asked.exchange;
            assert!(body(&mut exchange).await.is_err());
        }));
        let began = Instant::now();
        raw.opens(2, 10).await;
        raw.sends(2, 9).await;
        let cancelled = stream::Frame::Control {
            exchange: 2,
            says: Control::CANCEL,
        };
        // The other end is there all along, and says no more than that.
        let heard = loop {
            raw.says(0, Control::PING).await;
            let heard = tokio::time::timeout(Duration::from_secs(4), raw.hears());
            if let Ok(heard) = heard.await {
                break heard;
            }
        };
        assert_eq!(heard, cancelled);
        assert_eq!(began.elapsed(), BODY_WITHIN);
        answers.are_through().await;
    }
}
