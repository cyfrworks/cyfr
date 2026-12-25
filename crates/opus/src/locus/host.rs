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

use prima::digest::Digest;
use prima::json::{Members, Value};
use prima::locus::envelope::{AUTH_HEADER, MAX_BODY_BYTES, write_error, write_ok};
use prima::locus::host_api::{
    CallFields, Callback, FRAMES_CONTENT_TYPE, Frame, Frames, Half, MAX_CHUNK_BYTES,
    MAX_FRAME_MESSAGE_BYTES, Standing, read_call,
};
use prima::locus::worker::{AttemptKeys, Dispatch, DispatchKind};
use prima::mac::WINDOW_MS;
use sanctum::Attached;
use tokio::io::{AsyncBufRead, AsyncRead, AsyncWrite, BufReader};

use crate::Opus;
use crate::locus::http::{self, Broken, Chunked, Head};
use crate::locus::{now_ms, random};

/// One call of a runner, its header verified and its body opened.
pub(crate) struct Call {
    pub(crate) fields: CallFields,
    pub(crate) callback: Callback,
    pub(crate) args: Members,
}

/// Why an attached request was not sent, as its guest is told.
pub(crate) struct NotSent {
    pub(crate) kind: &'static str,
    pub(crate) message: String,
}

/// What a call is answered.
pub(crate) enum Answer {
    Ok(Value),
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

/// Answers every call that comes over `connection`, one after another.
pub(crate) async fn serve<C>(opus: &Opus, connection: C)
where
    C: AsyncRead + AsyncWrite + Send + Unpin + 'static,
{
    let (read, mut write) = tokio::io::split(connection);
    let mut read = BufReader::new(read);
    while let Ok(Some(head)) = http::read_head(&mut read).await {
        match one(opus, &head, &mut read, &mut write).await {
            Ok(true) => {}
            Ok(false) | Err(Broken) => return,
        }
    }
}

/// Refuses in the clear and ends the connection: a body may be left
/// unread on it.
async fn refuse<W: AsyncWrite + Unpin>(
    to: &mut W,
    status: u16,
    error: &str,
) -> Result<bool, Broken> {
    let body = write_error(error, &Members::new());
    http::write_answer(to, status, JSON, body.as_bytes(), false).await?;
    Ok(false)
}

/// Answers one call, and says whether the connection takes another.
async fn one<R, W>(opus: &Opus, head: &Head, read: &mut R, write: &mut W) -> Result<bool, Broken>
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
            return refuse(write, 401, "replayed").await;
        }
        let body = http::read_exactly(read, length).await?;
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
        http::write_answer(write, 200, JSON, answer.as_bytes(), head.keeps()).await?;
        return Ok(head.keeps());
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
    let body = http::read_exactly(read, length).await?;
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
            let call = Call {
                fields: fields.clone(),
                callback,
                args,
            };
            opus.host_call(call).await
        }
        Err(why) => Answer::refused(why.name()),
    };
    let plain = match answer {
        Answer::Ok(value) => write_ok(&value),
        Answer::Refused { error, fields } => write_error(error, &fields),
        Answer::Frames { call_id, sent } => {
            frames(write, &keys, &call_id, sent).await?;
            return Ok(true);
        }
    };
    let iv = random().map_err(|_| Broken)?;
    let sealed = fields.seal(&keys.seal, Half::Answer, plain.as_bytes(), &iv);
    let sealed = sealed.map_err(|_| Broken)?;
    http::write_answer(write, 200, "text/plain", sealed.as_bytes(), head.keeps()).await?;
    Ok(head.keeps())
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
) -> Result<(), Broken> {
    let mut frames = Frames::new(&keys.seal, call_id);
    let mut out = Chunked::begin(to, FRAMES_CONTENT_TYPE).await?;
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
        Err(why) => out.piece(&sealed(error(why.kind, &why.message))?).await?,
        Ok(mut response) => {
            let head = Frame::Head {
                status: response.status,
                headers: response.headers,
            };
            out.piece(&sealed(head)?).await?;
            let mut last = Frame::End;
            while let Some(piece) = response.body.next().await {
                match piece {
                    Ok(bytes) => {
                        for chunk in bytes.chunks(MAX_CHUNK_BYTES) {
                            out.piece(&sealed(Frame::Chunk(chunk.to_vec()))?).await?;
                        }
                    }
                    Err(why) => {
                        last = error(BROKE_OFF, &why.message);
                        break;
                    }
                }
            }
            out.piece(&sealed(last)?).await?;
        }
    }
    out.end().await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_nonce_is_fresh_once_for_its_caller_until_two_windows_have_passed() {
        let nonces = Nonces::default();
        assert!(nonces.fresh("one", "n", 1_000));
        assert!(!nonces.fresh("one", "n", 1_001));
        // Another caller's is its own.
        assert!(nonces.fresh("other", "n", 1_001));
        assert!(!nonces.fresh("one", "n", 1_001 + 2 * WINDOW_MS));
        assert!(nonces.fresh("one", "n", 1_002 + 4 * WINDOW_MS));
    }
}
