// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the home's Locus asks it over their stream: a runner's call, read,
//! verified and answered under its attempt's own keys, and what the runtime
//! says of its runners, which is its own to say.
//!
//! A header is verified before a byte of its body is read, and whatever
//! refuses a call before its body is opened is said in the clear, since
//! nobody yet holds the keys to seal it for.

use std::collections::HashMap;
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
use prima::mac::WINDOW_MS;
use prima::task::Token;
use sanctum::Attached;
use tokio::time::{Instant, timeout};

use crate::Opus;
use crate::locus::stream::{Asked, Exchange, Over};
use crate::locus::{LocusClient, now_ms, random};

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

/// The nonces each caller presented of late. One presented twice within
/// two windows is a call made twice.
#[derive(Default)]
pub(crate) struct Nonces(Mutex<HashMap<(String, String), u64>>);

impl Nonces {
    /// Whether `who` presents `nonce` for the first time, and writes it
    /// down.
    fn fresh(&self, who: &str, nonce: &str, now: u64) -> bool {
        let mut seen = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        seen.retain(|_, at| now.saturating_sub(*at) <= 2 * WINDOW_MS);
        seen.insert((who.to_owned(), nonce.to_owned()), now)
            .is_none()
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
    let (who, nonce) = (&fields.attempt.attempt, &fields.nonce);
    if !opus.nonces.fresh(who, nonce, now) {
        return refuse(exchange, 401, "replayed").await;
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
    let sealed_as = |half: Half, plain: &str| {
        let iv = random().map_err(|_| Untold)?;
        let sealed = fields.seal(&keys.seal, half, plain.as_bytes(), &iv);
        sealed.map_err(|_| Untold)
    };
    let seal = |plain: &str| sealed_as(Half::Answer, plain);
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
                        last = error("timeout", "The other side took too long.");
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
    use prima::locus::stream::{self, Control};

    use super::*;
    use crate::locus::stream::Heard;
    use crate::locus::stream::tests::{Answerers, Raw};
    use crate::testkit::locus::runtime::Pair;

    #[test]
    fn a_nonce_is_fresh_once_for_its_caller_until_two_windows_have_passed() {
        let nonces = Nonces::default();
        let drawn = prima::b64::encode_url(&random::<9>().unwrap());
        let fresh = |who: &str, at: u64| nonces.fresh(who, &drawn, at);
        assert!(fresh("one", 1_000));
        assert!(!fresh("one", 1_001));
        // Another caller's is its own.
        assert!(fresh("other", 1_001));
        assert!(!fresh("one", 1_001 + 2 * WINDOW_MS));
        assert!(fresh("one", 1_002 + 4 * WINDOW_MS));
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
