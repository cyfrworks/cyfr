// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A server at a URL: each message is a request of its own (Streamable
//! HTTP), and its answer is the response's body, as one document or as an
//! event stream.
//!
//! A request is sent once. It carries a credential, which goes to the one
//! address its person signed for, so none is sent on to where a server says.
//! What a status says of the request is said in one place (`said_by`): that
//! nothing was done, or nothing at all.

use std::time::Duration;

use prima::json::Value;
use prima::mask::Forms;
use prima::task::BoxFuture;
use prima::{Class, Reason, Refusal};
use sanctum::Attached;
use tokio::time::{Instant, timeout_at};

use super::client::NO_ANSWER;
use super::events::Events;
use super::message::{self, Fault, Message, Revision, SESSION_HEADER};
use super::{Greeting, Heard, Sent, Transport, Unanswered};

/// The most bytes that are read of why a request was turned away, and how
/// long they are waited for.
const MAX_REASON_BYTES: usize = 64 * 1024;
const REASON_WITHIN: Duration = Duration::from_secs(5);

const LATE: Refusal = Refusal::new(
    Class::Timeout,
    Reason::new("tool_server_late"),
    "The server did not answer in time.",
);
const TOO_LONG: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_answer_too_long"),
    "The server answered more than CYFR reads.",
);
const BROKEN_OFF: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_answer_broken_off"),
    "The server's answer broke off.",
);
const TROUBLED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_troubled"),
    "The server could not answer.",
);
const TURNED_AWAY: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_turned_away"),
    "The server turned CYFR's request away.",
);
const SENT_ELSEWHERE: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("tool_server_sends_elsewhere"),
    "The server sends whoever asks it to another address. If it is one you trust, connect \
     that address.",
);
const TOO_OFTEN: Refusal = Refusal::new(
    Class::RateLimited,
    Reason::new("tool_server_asked_too_often"),
    "The server was asked too often. Try again later.",
);
const NOT_LET_IN: Refusal = Refusal::new(
    Class::SetupRequired,
    Reason::new("tool_server_not_let_in"),
    "The server does not take the credential it is sent.",
);

/// One request to a server, before a credential is attached.
pub(crate) struct Post {
    pub(crate) headers: Vec<(String, String)>,
    pub(crate) body: Vec<u8>,
    /// The most bytes of its answer.
    pub(crate) most: usize,
    /// When it is waited for no longer.
    pub(crate) until: Instant,
    /// Whether it uses a tool.
    pub(crate) is_use: bool,
}

/// What lets the requests to one server out of the home.
pub(crate) trait Posts: Send + Sync {
    /// Decides by itself whether `post` may go to its server, and sends it
    /// there once, by the time it says. A refusal of class `uncertain` says
    /// that it may have left, and any other that it did not.
    fn post(&self, post: Post) -> BoxFuture<'_, Result<Attached, Refusal>>;
}

/// The server that `0` lets requests out to.
pub(crate) struct Http<P>(pub(crate) P);

fn header<'h>(headers: &'h [(String, String)], name: &str) -> Option<&'h str> {
    let named = headers.iter().find(|(it, _)| it.eq_ignore_ascii_case(name));
    named.map(|(_, value)| value.as_str())
}

/// Whether what follows is an event stream, whatever is said beside it.
fn is_events(headers: &[(String, String)]) -> bool {
    let kind = header(headers, "content-type").unwrap_or_default();
    let kind = kind.split(';').next().unwrap_or_default().trim();
    kind.eq_ignore_ascii_case("text/event-stream")
}

/// The next piece of a body, within `most` bytes of it and by `until`.
struct Body {
    of: Attached,
    left: usize,
    until: Instant,
}

impl Body {
    async fn next(&mut self) -> Result<Option<Vec<u8>>, Refusal> {
        let next = timeout_at(self.until, self.of.body.next()).await;
        let Some(piece) = next.map_err(|_| LATE)? else {
            return Ok(None);
        };
        let piece = piece.map_err(|_| BROKEN_OFF)?;
        self.left = self.left.checked_sub(piece.len()).ok_or(TOO_LONG)?;
        Ok(Some(piece))
    }

    async fn whole(mut self) -> Result<Vec<u8>, Refusal> {
        let mut whole = Vec::new();
        while let Some(piece) = self.next().await? {
            whole.extend(piece);
        }
        Ok(whole)
    }
}

/// The most of an answer that is masked in one go. A server names its
/// session and says what it is to be found in, so what its answer costs to
/// look through is the server's to choose.
const MASKED_AT_ONCE: usize = 64 * 1024;

/// `bytes` without the session's name: every byte that a form of the name
/// covers is masked. Where two forms of it overlap, as its own text and its
/// hexadecimal may, they are one mask, and no piece of either stands beside
/// it. Others are given way to between slices of a long answer, so that no
/// server holds a thread for as long as all of its answer takes.
async fn masked(masks: &Forms, bytes: &[u8]) -> Vec<u8> {
    let mut lagging = masks.lagging();
    let mut masked = Vec::with_capacity(bytes.len());
    for slice in bytes.chunks(MASKED_AT_ONCE) {
        masked.extend(lagging.push(slice));
        tokio::task::yield_now().await;
    }
    masked.extend(lagging.finish());
    masked
}

/// What `bytes` answer the request `id`, if they answer it, read without the
/// session's name.
async fn read(bytes: Vec<u8>, id: u64, masks: Option<&Forms>) -> Option<Result<Value, Fault>> {
    let bytes = match masks {
        Some(masks) => masked(masks, &bytes).await,
        None => bytes,
    };
    match message::read(&bytes)? {
        Message::Answer(of, came) => (of == id).then_some(came),
        Message::Other => None,
    }
}

/// The answer to the request `id` in a body: the document it is, or the
/// first event that answers it. The stream is let go of there, whether or
/// not its server would go on.
async fn answer(
    mut body: Body,
    id: u64,
    masks: Option<Forms>,
) -> Result<Result<Value, Fault>, Refusal> {
    let masks = masks.as_ref();
    if !is_events(&body.of.headers) {
        let whole = body.whole().await?;
        return read(whole, id, masks).await.ok_or(NO_ANSWER);
    }
    let mut events = Events::default();
    while let Some(piece) = body.next().await? {
        for event in events.push(&piece) {
            if let Some(answer) = read(event, id, masks).await {
                return Ok(answer);
            }
        }
    }
    match events.finish() {
        Some(last) => read(last, id, masks).await.ok_or(NO_ANSWER),
        None => Err(NO_ANSWER),
    }
}

/// What a status alone says of the request it answers, or none where the body
/// is its answer. `in_session` is whether the request named a session.
fn said_by(status: u16, in_session: bool) -> Option<Unanswered> {
    use Unanswered::{Forgotten, Lost, Refused, Unread};
    Some(match status {
        200..=299 => return None,
        // It is to be asked for somewhere else, and was not done here.
        301 | 302 | 307 | 308 => Refused(SENT_ELSEWHERE),
        401 | 403 => Refused(NOT_LET_IN),
        // A server says so of a session it ended, and of nothing else that
        // names one (MCP 2025-03-26, Transports, Session Management, 3).
        404 if in_session => Forgotten,
        // Whoever answers waited no longer, for the request or for what its
        // server made of it, and does not say how far that was.
        408 | 499 => Lost(TROUBLED),
        429 => Refused(TOO_OFTEN),
        400..=499 => Unread(TURNED_AWAY),
        // It met trouble, or was done and is told of somewhere else.
        _ => Lost(TROUBLED),
    })
}

impl<P: Posts> Http<P> {
    async fn heard(&self, sent: Sent<'_>) -> Result<Heard, Unanswered> {
        let mut headers = vec![
            ("content-type".to_owned(), "application/json".to_owned()),
            (
                "accept".to_owned(),
                "application/json, text/event-stream".to_owned(),
            ),
        ];
        headers.extend(sent.headers);
        let session = sent.session.map(str::to_owned);
        headers.extend(session.map(|session| (SESSION_HEADER.to_owned(), session)));
        let posted = self.0.post(Post {
            headers,
            body: sent.text.into_bytes(),
            most: sent.most,
            until: sent.until,
            is_use: sent.is_use,
        });
        let of = posted.await.map_err(|why| match why.class {
            Class::Uncertain => Unanswered::Lost(TROUBLED),
            _ => Unanswered::Refused(why),
        })?;
        let mut body = Body {
            of,
            left: sent.most,
            until: sent.until,
        };
        match said_by(body.of.status, sent.session.is_some()) {
            None => {}
            // One that speaks the current revision says why in its own words
            // (MCP 2026-07-28, Streamable HTTP, Backward Compatibility).
            Some(Unanswered::Unread(why)) => {
                body.left = MAX_REASON_BYTES;
                body.until = body.until.min(Instant::now() + REASON_WITHIN);
                let unread = sent.revision == Revision::Current
                    && !body
                        .whole()
                        .await
                        .is_ok_and(|why| message::is_current(&why));
                return Err(if unread {
                    Unanswered::Unread(why)
                } else {
                    Unanswered::Refused(why)
                });
            }
            Some(why) => return Err(why),
        }
        let session = header(&body.of.headers, SESSION_HEADER).map(str::to_owned);
        let Some(id) = sent.id else {
            return Ok(Heard {
                answer: None,
                session,
            });
        };
        // Whoever has the session's name is taken for this home: it is given
        // to nobody a server says it to.
        let masks = sent.session.map(|name| Forms::of_credentials(&[name]));
        let came = answer(body, id, masks).await;
        Ok(Heard {
            answer: Some(came.map_err(Unanswered::Lost)?),
            session,
        })
    }
}

impl<P: Posts> Transport for Http<P> {
    fn greeting(&self) -> Greeting {
        Greeting::Either
    }

    fn ask<'a>(&'a self, sent: Sent<'a>) -> BoxFuture<'a, Result<Heard, Unanswered>> {
        Box::pin(self.heard(sent))
    }
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;

    use super::*;

    /// Whatever else is to be done goes on between the slices of a long
    /// answer, and what comes of the answer is what comes of it in one go.
    #[tokio::test]
    async fn a_long_answer_is_masked_in_slices_that_give_way_to_others() {
        let masks = Forms::of_credentials(&["session-0001"]);
        let said = b"it is session-0001, and no more. ".repeat(4 * MASKED_AT_ONCE / 33);
        let (turns, is_masked) = (Cell::new(0), Cell::new(false));
        let other = async {
            while !is_masked.get() {
                turns.set(turns.get() + 1);
                tokio::task::yield_now().await;
            }
        };
        let masks_it = async {
            let masked = masked(&masks, &said).await;
            is_masked.set(true);
            masked
        };
        let (masked, ()) = tokio::join!(masks_it, other);
        let slices = said.len().div_ceil(MASKED_AT_ONCE);
        assert!(turns.get() >= slices, "{} turns", turns.get());
        let whole = b"it is [REDACTED], and no more. ".repeat(4 * MASKED_AT_ONCE / 33);
        assert_eq!(masked, whole);
    }
}
