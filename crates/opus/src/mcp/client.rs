// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a server is asked, and in which order: how it is spoken to, what it
//! offers, and one of its tools.

use std::sync::atomic::{AtomicU64, Ordering};

use prima::json::{self, Members, Value, object};
use prima::{Class, Reason, Refusal};
use tokio::time::Instant;

use super::message::{
    self, Fault, INVALID_PARAMS, METHOD_NOT_FOUND, NO_ANSWER, Revision, TOO_LARGE,
};
use super::{Greeting, Sent, Transport, Unanswered, marks};
use crate::core::tools::cut;

/// The most pages of a list that are read, and the most bytes of them all.
const MAX_PAGES: usize = 20;
const MAX_LIST_BYTES: usize = 8 * 1024 * 1024;
/// The most bytes that are read of an answer to anything else.
const MAX_ANSWER_BYTES: usize = 8 * 1024 * 1024;
/// The most bytes of what a tool answered that its caller is given.
const MAX_CONTENT_BYTES: usize = 128 * 1024;
/// The characters a session's name has at least, so that it can be told from
/// any other text it is masked out of, and at most, so that a header holds
/// it.
const SESSION_CHARS: std::ops::RangeInclusive<usize> = 8..=1_024;

const NOT_SPOKEN: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_not_spoken"),
    "The server uses a version of the MCP protocol that CYFR doesn't support.",
);
const NOT_GREETED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_not_greeted"),
    "The server doesn't say what it offers.",
);
const SESSION_UNKNOWN: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_session_unknown"),
    "The server started a session with a name CYFR can't send back.",
);
const NO_LIST: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_not_listed"),
    "The server doesn't list its tools.",
);
const LIST_TOO_LONG: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_list_too_long"),
    "The server's list of tools is too long for CYFR.",
);
const ASKED_BACK: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("tool_server_asked_back"),
    "The server asked for more input before it would answer. CYFR doesn't allow that.",
);

/// How a server is spoken to since it was greeted. It is good for as long as
/// its server says so, and for nobody else.
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct Greeted {
    pub(crate) revision: Revision,
    /// What it named the session, if it opened one: whoever has it is taken
    /// for whoever greeted the server.
    session: Option<String>,
}

#[cfg(test)]
impl Greeted {
    /// One that named the session so.
    pub(crate) fn within(session: &str) -> Self {
        Self {
            revision: Revision::Current,
            session: Some(session.to_owned()),
        }
    }
}

/// The revision, and that there is a session, but not its name.
impl std::fmt::Debug for Greeted {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let session = self.session.is_some();
        write!(f, "greeted as {:?}, session: {session}", self.revision)
    }
}

/// One use of a tool.
pub(crate) struct Use<'a> {
    pub(crate) tool: &'a str,
    /// The tool's schema and the arguments it is called with, both objects.
    pub(crate) schema: &'a Value,
    pub(crate) arguments: &'a Value,
}

/// What came of one.
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct Used {
    /// What the tool answered, as JSON, as far as it is `cut`.
    pub(crate) content: String,
    /// The tool, or its server, says that it did not do it.
    pub(crate) failed: bool,
    pub(crate) cut: bool,
    /// Whether the server says so in a way that may mean that the tool is
    /// not as it was listed.
    pub(crate) unlike: bool,
}

/// How much was answered, and never what.
impl std::fmt::Debug for Used {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let (bytes, failed) = (self.content.len(), self.failed);
        write!(f, "{bytes} bytes, failed: {failed}, cut: {}", self.cut)
    }
}

/// The one method that has a server do something.
const USE: &str = "tools/call";

/// The client of the server at the other end of `transport`.
pub(crate) struct Client<'c> {
    pub(crate) transport: &'c dyn Transport,
    /// The last number a request was given. No two of one session have the
    /// same.
    pub(crate) numbers: &'c AtomicU64,
}

/// The result, if it is a finished one.
fn finished(result: Value) -> Result<Value, Unanswered> {
    match result.get("resultType") {
        None => Ok(result),
        Some(kind) if kind.as_text() == Some("complete") => Ok(result),
        // It would have a person or a model asked something in its name.
        Some(_) => Err(Unanswered::Refused(ASKED_BACK)),
    }
}

/// What is kept of what a server answers its greeting: whether it declares
/// tools, in the same form.
pub(crate) fn offer(greeting: &Value) -> Value {
    let tools = has_tools(greeting).then(|| ("tools".to_owned(), object([])));
    object([("capabilities", Value::Object(tools.into_iter().collect()))])
}

/// Whether what a server answers its greeting declares tools.
fn has_tools(greeting: &Value) -> bool {
    let capabilities = greeting.get("capabilities");
    capabilities.is_some_and(|held| held.get("tools").is_some())
}

impl Client<'_> {
    /// Asks `method` with `params`, and answers what the server says and the
    /// session it names beside it.
    async fn ask(
        &self,
        as_greeted: &Greeted,
        (method, params): (&str, Members),
        mirrored: Vec<(String, String)>,
        most: usize,
        until: Instant,
    ) -> Result<(Result<Value, Fault>, Option<String>), Unanswered> {
        let Greeted { revision, session } = as_greeted;
        let id = self.numbers.fetch_add(1, Ordering::Relaxed) + 1;
        let mut headers = message::headers(method, &params, *revision);
        headers.extend(mirrored);
        let heard = self.transport.ask(Sent {
            text: message::request(id, method, params, *revision),
            id: Some(id),
            revision: *revision,
            headers,
            session: session.as_deref(),
            most,
            until,
            is_use: method == USE,
        });
        let heard = heard.await?;
        let answer = heard.answer.ok_or(Unanswered::Lost(NO_ANSWER))?;
        Ok((answer, heard.session))
    }

    /// Finds how the server is spoken to, and whether it offers tools. It is
    /// asked in the current revision first, and greeted by the older one
    /// where it answers as a server that knows nothing of it: here alone is
    /// that concluded, of a question that does nothing.
    pub(crate) async fn greets(&self, until: Instant) -> Result<(Greeted, bool), Unanswered> {
        let current = Greeted {
            revision: Revision::Current,
            session: None,
        };
        if self.transport.greeting() == Greeting::Either {
            let discover = ("server/discover", Members::new());
            let asked = self.ask(&current, discover, Vec::new(), MAX_ANSWER_BYTES, until);
            match asked.await {
                Ok((Ok(result), _)) => return Ok((current, has_tools(&finished(result)?))),
                Ok((Err(fault), _)) if fault.is_current() => {
                    return Err(Unanswered::Refused(NOT_GREETED));
                }
                Ok((Err(_), _)) => {}
                Err(Unanswered::Unread(_)) => {}
                Err(why) => return Err(why),
            }
        }
        self.shakes_hands(until).await
    }

    /// Greets the server by the handshake of the older revision, which opens
    /// a session where the server has any.
    pub(crate) async fn shakes_hands(&self, until: Instant) -> Result<(Greeted, bool), Unanswered> {
        let nobody = Greeted {
            revision: Revision::Older,
            session: None,
        };
        let introduced = ("initialize", message::introduction());
        let asked = self.ask(&nobody, introduced, Vec::new(), MAX_ANSWER_BYTES, until);
        let (result, session) = match asked.await {
            Ok((Ok(result), session)) => (result, session),
            Ok((Err(_), _)) => return Err(Unanswered::Refused(NOT_GREETED)),
            Err(Unanswered::Unread(_) | Unanswered::Forgotten) => {
                return Err(Unanswered::Refused(NOT_SPOKEN));
            }
            Err(why) => return Err(why),
        };
        // It is sent back in a header, and masked out of what the server
        // says.
        let kept = |name: &String| {
            SESSION_CHARS.contains(&name.len()) && name.bytes().all(|b| b.is_ascii_graphic())
        };
        if !session.iter().all(kept) {
            return Err(Unanswered::Refused(SESSION_UNKNOWN));
        }
        let greeted = Greeted { session, ..nobody };
        let ready = self.transport.ask(Sent {
            text: message::ready(),
            id: None,
            revision: greeted.revision,
            headers: Vec::new(),
            session: greeted.session.as_deref(),
            most: MAX_ANSWER_BYTES,
            until,
            is_use: false,
        });
        ready.await?;
        Ok((greeted, has_tools(&result)))
    }

    /// Has `takes` have every tool the server lists, each as it wrote it. No
    /// page is kept once its tools were taken. One that its server marks as
    /// the protocol does not let it is not among them.
    pub(crate) async fn tools(
        &self,
        greeted: &Greeted,
        until: Instant,
        takes: &mut (dyn FnMut(&Value) -> Result<(), Refusal> + Send),
    ) -> Result<(), Unanswered> {
        let is_marked_so = |tool: &&Value| {
            let schema = schema_of(tool).filter(|_| greeted.revision == Revision::Current);
            schema.is_none_or(|it| marks::mirrored(it, &Value::Null).is_some())
        };
        let mut cursor = None;
        let mut left = MAX_LIST_BYTES;
        for _ in 0..MAX_PAGES {
            let after = cursor.take().map(|cursor| ("cursor".to_owned(), cursor));
            let page = ("tools/list", after.into_iter().collect());
            let asked = self.ask(greeted, page, Vec::new(), left, until);
            let page = match asked.await {
                Ok((Ok(page), _)) => page,
                Ok((Err(_), _)) => return Err(Unanswered::Refused(NO_LIST)),
                // What is left of the bound is all of it that a page may take. One
                // that is nested too deep is not too long.
                Err(Unanswered::Lost(why)) if why == TOO_LARGE => {
                    return Err(Unanswered::Refused(LIST_TOO_LONG));
                }
                Err(why) => return Err(why),
            };
            let page = finished(page)?;
            left = left.saturating_sub(json::write(&page).len());
            match page.get("tools") {
                Some(Value::List(listed)) => {
                    let mut listed = listed.iter().filter(is_marked_so);
                    listed
                        .try_for_each(&mut *takes)
                        .map_err(Unanswered::Refused)?;
                }
                None if page.as_object().is_some() => {}
                _ => return Err(Unanswered::Refused(NO_LIST)),
            }
            let next = page.get("nextCursor").filter(|cursor| {
                let cursor = cursor.as_text();
                cursor.is_some_and(|cursor| !cursor.is_empty())
            });
            cursor = next.cloned();
            if cursor.is_none() {
                return Ok(());
            }
            if left == 0 {
                break;
            }
        }
        Err(Unanswered::Refused(LIST_TOO_LONG))
    }

    /// Uses a tool once. What it answers is given as it is, and so is why
    /// its server did not do it: both are a stranger's words.
    pub(crate) async fn uses(
        &self,
        greeted: &Greeted,
        what: &Use<'_>,
        until: Instant,
    ) -> Result<Used, Unanswered> {
        let mirrored = match greeted.revision {
            Revision::Current => marks::mirrored(what.schema, what.arguments),
            Revision::Older => None,
        };
        let params = [
            ("name".to_owned(), what.tool.into()),
            ("arguments".to_owned(), what.arguments.clone()),
        ];
        let call = (USE, params.into());
        let mirrored = mirrored.unwrap_or_default();
        let asked = self.ask(greeted, call, mirrored, MAX_ANSWER_BYTES, until);
        let (came, failed, unlike) = match asked.await?.0 {
            Ok(result) => {
                let mut result = finished(result)?;
                let failed = result.get("isError").and_then(Value::as_bool);
                if let Value::Object(members) = &mut result {
                    // How it is answered, and not what.
                    for about in ["_meta", "isError", "resultType"] {
                        members.remove(about);
                    }
                }
                (result, failed.unwrap_or_default(), false)
            }
            Err(fault) => {
                let unlike = matches!(fault.code, METHOD_NOT_FOUND | INVALID_PARAMS);
                let error = object([("error", fault.message.as_str().into())]);
                (error, true, unlike)
            }
        };
        let (content, cut) = cut(json::write(&came), MAX_CONTENT_BYTES);
        Ok(Used {
            content,
            failed,
            cut,
            unlike,
        })
    }
}

/// The schema of a tool as its server wrote it: under the protocol's name
/// for it, or under the one some servers give it.
pub(crate) fn schema_of(tool: &Value) -> Option<&Value> {
    let given = |name| tool.get(name).filter(|schema| **schema != Value::Null);
    given("inputSchema").or_else(|| given("parameters"))
}
