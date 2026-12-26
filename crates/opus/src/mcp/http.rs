// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A server at a URL: each message is a request of its own (Streamable
//! HTTP), and its answer is the response's body, as one document or as an
//! event stream.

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
use crate::core::Url;
use crate::core::tools::{SENT_ELSEWHERE, follows};

/// How often a request is sent on by where it was sent.
const MAX_HOPS: usize = 4;
/// The most bytes that are read of why a request was turned away.
const MAX_REASON_BYTES: usize = 64 * 1024;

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
    "The server does not take CYFR's requests at this address.",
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

/// One request before it is known where it goes out and what is attached.
pub(crate) struct Post {
    pub(crate) headers: Vec<(String, String)>,
    pub(crate) body: Vec<u8>,
    /// The most bytes of its answer.
    pub(crate) most: usize,
    pub(crate) until: Instant,
}

/// What lets one request out of the home.
pub(crate) trait Posts: Send + Sync {
    /// Whether a credential goes with every request, which is for the
    /// address its person signed for alone.
    fn is_attached(&self) -> bool;

    /// Decides by itself whether `post` may go to `to`, and sends it there
    /// once. A refusal of class `uncertain` says that it may have left, and
    /// any other that it did not.
    fn post<'a>(&'a self, to: &'a Url, post: Post) -> BoxFuture<'a, Result<Attached, Refusal>>;
}

/// The server at `at`.
pub(crate) struct Http<P> {
    pub(crate) at: Url,
    pub(crate) posts: P,
}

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

/// The answer to the request `id` in a body: the document it is, or the
/// first event that answers it. The stream is let go of there, whether or
/// not its server would go on.
async fn answer(
    mut body: Body,
    id: u64,
    masks: Option<Forms>,
) -> Result<Result<Value, Fault>, Refusal> {
    let read = |bytes: Vec<u8>| {
        let masked = masks.as_ref().map(|masks| masks.whole(&bytes));
        match message::read(&masked.unwrap_or(bytes))? {
            Message::Answer(of, came) => (of == id).then_some(came),
            Message::Other => None,
        }
    };
    if !is_events(&body.of.headers) {
        return read(body.whole().await?).ok_or(NO_ANSWER);
    }
    let mut events = Events::default();
    while let Some(piece) = body.next().await? {
        if let Some(answer) = events.push(&piece).into_iter().find_map(&read) {
            return Ok(answer);
        }
    }
    events.finish().and_then(read).ok_or(NO_ANSWER)
}

impl<P: Posts> Http<P> {
    /// Sends the request where it goes, and on where that sends it, each
    /// time decided anew.
    async fn post(&self, sent: &Sent<'_>) -> Result<Attached, Unanswered> {
        let mut to = self.at.clone();
        for _ in 0..=MAX_HOPS {
            let mut headers = vec![
                ("content-type".to_owned(), "application/json".to_owned()),
                (
                    "accept".to_owned(),
                    "application/json, text/event-stream".to_owned(),
                ),
            ];
            headers.extend(sent.headers.iter().cloned());
            let session = sent.session.map(str::to_owned);
            headers.extend(session.map(|session| (SESSION_HEADER.to_owned(), session)));
            let post = Post {
                headers,
                body: sent.text.clone().into_bytes(),
                most: sent.most,
                until: sent.until,
            };
            let posted = timeout_at(sent.until, self.posts.post(&to, post)).await;
            let answered = match posted {
                Err(_) => return Err(Unanswered::Lost(LATE)),
                Ok(Err(why)) if why.class == Class::Uncertain => {
                    return Err(Unanswered::Lost(TROUBLED));
                }
                Ok(Err(why)) => return Err(Unanswered::Refused(why)),
                Ok(Ok(answered)) => answered,
            };
            // Any other that sends on would have it asked for in another
            // way, which is no message.
            if !matches!(answered.status, 307 | 308) {
                return Ok(answered);
            }
            if self.posts.is_attached() {
                return Err(Unanswered::Refused(SENT_ELSEWHERE));
            }
            let place = header(&answered.headers, "location").unwrap_or_default();
            to = follows(&to, place, sent.session.is_some()).map_err(Unanswered::Refused)?;
        }
        Err(Unanswered::Refused(TURNED_AWAY))
    }

    async fn heard(&self, sent: Sent<'_>) -> Result<Heard, Unanswered> {
        let of = self.post(&sent).await?;
        let status = of.status;
        let session = header(&of.headers, SESSION_HEADER).map(str::to_owned);
        let body = |of, left| Body {
            of,
            left,
            until: sent.until,
        };
        match status {
            200..=299 => {}
            401 | 403 => return Err(Unanswered::Refused(NOT_LET_IN)),
            404 if sent.session.is_some() => return Err(Unanswered::Forgotten),
            429 => return Err(Unanswered::Refused(TOO_OFTEN)),
            // A server that knows nothing of the revision turns away what it
            // cannot read, and one that speaks it says why in its own words.
            400..=499 if sent.revision == Revision::Current => {
                let why = body(of, MAX_REASON_BYTES).whole().await;
                let current = why.is_ok_and(|why| message::is_current(&why));
                return Err(if current {
                    Unanswered::Refused(TURNED_AWAY)
                } else {
                    Unanswered::Older
                });
            }
            300..=499 => return Err(Unanswered::Refused(TURNED_AWAY)),
            _ => return Err(Unanswered::Lost(TROUBLED)),
        }
        let Some(id) = sent.id else {
            return Ok(Heard {
                answer: None,
                session,
            });
        };
        // Whoever has the session's name is taken for this home: it is given
        // to nobody a server says it to.
        let masks = sent.session.map(|name| Forms::of_credentials(&[name]));
        let came = answer(body(of, sent.most), id, masks).await;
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
