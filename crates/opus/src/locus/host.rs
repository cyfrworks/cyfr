// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The host API's listener: a runner's call read, verified and answered
//! under its attempt's own keys, and a worker service's report under its
//! dispatch key.
//!
//! A header is verified before a byte of its body is read, and whatever
//! refuses a call before its body is opened is said in the clear, since
//! nobody yet holds the keys to seal it for.

use std::collections::HashMap;
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use prima::digest::Digest;
use prima::json::{Members, Value};
use prima::locus::envelope::{AUTH_HEADER, MAX_BODY_BYTES, write_error, write_ok};
use prima::locus::host_api::{
    CallFields, Callback, FRAMES_CONTENT_TYPE, Frame, Frames, Half, MAX_ANSWER_BYTES,
    MAX_CHUNK_BYTES, MAX_FRAME_MESSAGE_BYTES, Standing, read_call,
};
use prima::locus::worker::{AttemptKeys, Dispatch, DispatchKind};
use prima::mac::WINDOW_MS;
use prima::task::Token;
use sanctum::Attached;
use tokio::io::{AsyncBufRead, AsyncBufReadExt, AsyncRead, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::time::Instant;

use crate::Opus;
use crate::locus::http::{self, Broken, Chunked, Head};
use crate::locus::{now_ms, random};

/// One call of a runner, its header verified and its body opened.
pub(crate) struct Call {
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
    /// What the teller sealed as the answer to this very call, passed on
    /// unopened.
    Sealed(String),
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

const JSON: &str = "application/json";

/// How long the other side has to send a call's head, then its body, and
/// to take each piece of its answer. They bound the wire alone: how long a
/// call may take to decide is its own.
const HEAD_WITHIN: Duration = Duration::from_secs(10);
const BODY_WITHIN: Duration = Duration::from_secs(30);
const WRITE_WITHIN: Duration = Duration::from_secs(30);

/// `io`, or `Broken` when it is not done in time.
async fn within<T>(
    limit: Duration,
    io: impl Future<Output = Result<T, Broken>>,
) -> Result<T, Broken> {
    tokio::time::timeout(limit, io).await.map_err(|_| Broken)?
}

/// Answers the one call that comes over `connection`, and ends it: a
/// runner's calls each come on a connection of their own.
pub(crate) async fn serve<C>(opus: &Opus, connection: C)
where
    C: AsyncRead + AsyncWrite + Send + Unpin + 'static,
{
    let (read, mut write) = tokio::io::split(connection);
    let mut read = BufReader::new(read);
    if let Ok(Some(head)) = within(HEAD_WITHIN, http::read_head(&mut read)).await {
        // Whatever became of it, nothing more is read here.
        let _ = one(opus, &head, &mut read, &mut write).await;
    }
    let _ = within(WRITE_WITHIN, async {
        write.shutdown().await.map_err(|_| Broken)
    })
    .await;
}

/// Refuses in the clear: a body may be left unread behind it.
async fn refuse<W: AsyncWrite + Unpin>(to: &mut W, status: u16, error: &str) -> Result<(), Broken> {
    let body = write_error(error, &Members::new());
    within(
        WRITE_WITHIN,
        http::write_answer(to, status, JSON, body.as_bytes()),
    )
    .await
}

/// Answers one call.
async fn one<R, W>(opus: &Opus, head: &Head, read: &mut R, write: &mut W) -> Result<(), Broken>
where
    R: AsyncBufRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let posted = (head.method == "POST").then(|| Callback::from_route(&head.path));
    let Some(callback) = posted.flatten() else {
        return refuse(write, 404, "not_found").await;
    };
    let Some(header) = head.header(AUTH_HEADER) else {
        return refuse(write, 401, "malformed").await;
    };
    let Some(length) = head.body_bytes() else {
        return refuse(write, 411, "malformed").await;
    };
    if length > MAX_BODY_BYTES {
        return refuse(write, 413, "too_large").await;
    }
    let Ok(endpoint) = opus.locus.endpoint() else {
        return refuse(write, 401, "bad_mac").await;
    };
    let now = now_ms();
    if callback.is_report() {
        let key_of = |service: &str| {
            let known = (service == endpoint.service).then(|| endpoint.root.worker_key(service));
            known.and_then(Result::ok).map(|key| key.dispatch())
        };
        let verified = Dispatch::verify(DispatchKind::Report, header, now, key_of);
        let (dispatch, named) = match verified {
            Ok(verified) => verified,
            Err(why) => return refuse(write, 401, why.name()).await,
        };
        if !opus.nonces.fresh(&dispatch.boot, &dispatch.nonce, now) {
            // A batch of events is never sent again: one that is, is answered
            // as a call whose sender is gone.
            let (status, error) = match callback {
                Callback::ReportEvents => (200, "lost"),
                _ => (401, "replayed"),
            };
            return refuse(write, status, error).await;
        }
        let body = within(BODY_WITHIN, http::read_exactly(read, length)).await?;
        if Digest::of(&body) != named {
            return refuse(write, 401, "bad_mac").await;
        }
        let reported = match read_call(callback, &body) {
            Ok(args) => opus.host_report(callback, &args).await,
            Err(why) => Err(why.name()),
        };
        let answer = match reported {
            Ok(()) => write_ok(&Value::Bool(true)),
            Err(error) => write_error(error, &Members::new()),
        };
        let written = http::write_answer(write, 200, JSON, answer.as_bytes());
        return within(WRITE_WITHIN, written).await;
    }

    let store = opus.sanctum.store();
    let member = store.activation().to_string();
    let standing = Standing {
        generation: store.generation().get(),
        member: &member,
    };
    let keys_of = |attempt: &_| endpoint.root.attempt_keys(attempt);
    let (fields, keys, named) = match CallFields::verify(header, now, standing, keys_of) {
        Ok(verified) => verified,
        Err(why) => return refuse(write, 401, why.name()).await,
    };
    if !opus
        .nonces
        .fresh(&fields.attempt.attempt, &fields.nonce, now)
    {
        return refuse(write, 401, "replayed").await;
    }
    let body = within(BODY_WITHIN, http::read_exactly(read, length)).await?;
    if Digest::of(&body) != named {
        return refuse(write, 401, "bad_mac").await;
    }
    let opened = std::str::from_utf8(&body).ok();
    let opened = opened.and_then(|sealed| fields.open(&keys.seal, Half::Body, sealed).ok());
    let Some(plain) = opened else {
        return refuse(write, 400, "unsealable").await;
    };
    let answer = match read_call(callback, &plain) {
        Ok(args) => {
            let (left, gone) = Token::new();
            let call = Call {
                fields: fields.clone(),
                callback,
                args,
                gone,
            };
            let mut answered = std::pin::pin!(opus.host_call(call));
            tokio::select! {
                answer = &mut answered => answer,
                () = leaves(read) => {
                    // What was asked for the runner is let go of, and the
                    // call writes down what is to be known of that.
                    left.cancel();
                    answered.await;
                    return Err(Broken);
                }
            }
        }
        Err(why) => Answer::refused(why.name()),
    };
    let seal = |plain: &str| {
        let iv = random().map_err(|_| Broken)?;
        let sealed = fields.seal(&keys.seal, Half::Answer, plain.as_bytes(), &iv);
        sealed.map_err(|_| Broken)
    };
    let mut sealed = match answer {
        Answer::Ok(value) => seal(&write_ok(&value))?,
        Answer::Refused { error, fields } => seal(&write_error(error, &fields))?,
        Answer::Sealed(sealed) => sealed,
        Answer::Unsure => return Err(Broken),
        Answer::Frames {
            call_id,
            sent,
            until,
        } => {
            return tokio::select! {
                told = frames(write, &keys, &call_id, sent, until) => told,
                () = leaves(read) => Err(Broken),
            };
        }
    };
    // The keeper reads an answer to a bound, and takes one past it for none:
    // it is told so in an answer it can read.
    if sealed.len() > MAX_ANSWER_BYTES {
        sealed = seal(&write_error("too_large", &Members::new()))?;
    }
    let written = http::write_answer(write, 200, "text/plain", sealed.as_bytes());
    within(WRITE_WITHIN, written).await
}

/// Ready once whoever sent the call holds its connection no more. A runner
/// that was ended, for a turn its person stopped or for any reason, waits
/// for no answer: what it asked for is let go of there and then, however
/// long the other side would have been silent.
async fn leaves<R: AsyncBufRead + Unpin>(read: &mut R) {
    while let Ok(more) = read.fill_buf().await
        && !more.is_empty()
    {
        let unasked = more.len();
        read.consume(unasked);
    }
}

/// What a guest is told of a response that broke off.
const BROKE_OFF: &str = "request_failed";

/// Writes an attached request's answer as it comes: a head, its chunks and
/// an end, or an error in the place of whichever could not be had.
async fn frames<W: AsyncWrite + Unpin>(
    to: &mut W,
    keys: &AttemptKeys,
    call_id: &str,
    sent: Result<Attached, NotSent>,
    until: Instant,
) -> Result<(), Broken> {
    let mut frames = Frames::new(&keys.seal, call_id);
    let mut out = within(WRITE_WITHIN, Chunked::begin(to, FRAMES_CONTENT_TYPE)).await?;
    let mut sealed = |frame: Frame| {
        let iv = random().map_err(|_| Broken)?;
        frames.write(&frame, &iv).map_err(|_| Broken)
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
        Err(why) => {
            within(
                WRITE_WITHIN,
                out.piece(&sealed(error(why.kind, &why.message))?),
            )
            .await?
        }
        Ok(mut response) => {
            let head = Frame::Head {
                status: response.status,
                headers: response.headers,
            };
            within(WRITE_WITHIN, out.piece(&sealed(head)?)).await?;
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
                            within(
                                WRITE_WITHIN,
                                out.piece(&sealed(Frame::Chunk(chunk.to_vec()))?),
                            )
                            .await?;
                        }
                    }
                    Err(why) => {
                        last = error(BROKE_OFF, &why.message);
                        break;
                    }
                }
            }
            within(WRITE_WITHIN, out.piece(&sealed(last)?)).await?;
        }
    }
    within(WRITE_WITHIN, out.end()).await
}

#[cfg(test)]
mod tests {
    use super::*;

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
        let keys = AttemptKeys {
            call: prima::Secret::new(random().unwrap()),
            seal: prima::Secret::new(random().unwrap()),
        };
        let call_id = prima::b64::encode_url(&random::<16>().unwrap());
        let response = Attached {
            status: 200,
            headers: Vec::new(),
            body: sanctum::Source::new(Stalls(Some(b"half".to_vec()))),
        };
        let began = Instant::now();
        let until = began + Duration::from_secs(180);
        let mut written = Vec::new();
        let done = frames(&mut written, &keys, &call_id, Ok(response), until).await;
        assert_eq!(done, Ok(()));
        assert_eq!(began.elapsed().as_secs(), 180);

        // What was written is a head, the piece that came, and the error
        // that says the rest did not.
        let (_, mut chunks) =
            written.split_at(written.windows(4).position(|w| w == b"\r\n\r\n").unwrap() + 4);
        let mut reader = Frames::new(&keys.seal, &call_id);
        let mut read = Vec::new();
        loop {
            let end = chunks.windows(2).position(|w| w == b"\r\n").unwrap();
            let size =
                usize::from_str_radix(std::str::from_utf8(&chunks[..end]).unwrap(), 16).unwrap();
            if size == 0 {
                break;
            }
            let frame = &chunks[end + 2..end + 2 + size];
            read.push(reader.read(&frame[4..]).unwrap());
            chunks = &chunks[end + 2 + size + 2..];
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
}
