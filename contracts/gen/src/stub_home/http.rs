// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The three doors of `contracts/admission.json` over HTTP/1.1: one
//! operation, one MCP message, and the one WebSocket.

use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{Shutdown, TcpStream};
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use serde::Deserialize;
use serde_json::json;
use serde_json::value::RawValue;

use super::session::{Closing, Saying, Session};
use super::sync::{FromHome, Ping};
use super::websocket::{self, Broken, End, Incoming};
use super::{Caller, Made, Rejection, StubHome, not_offered};

/// The most a request's head and its body span.
const MAX_HEAD_BYTES: u64 = 64 * 1024;
const MAX_BODY_BYTES: usize = 1024 * 1024;
/// How long a connection may say nothing.
const IDLE: Duration = Duration::from_secs(60);
/// How long a socket says nothing before its kernel is asked whether it is
/// there, and how often that may go unanswered.
const PING_EVERY: Duration = Duration::from_secs(5);
const MAX_UNANSWERED: u32 = 3;

const CALL: &str = "/api/v2/call/";

struct Request {
    verb: String,
    path: String,
    /// Each by its name in lowercase.
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

struct Answer {
    status: u16,
    headers: Vec<(&'static str, String)>,
    body: String,
}

/// What a request presents to be let in by. A cookie beside a key is not
/// looked at.
enum Presented {
    Key(Caller),
    Cookie,
    Nothing,
}

fn surface(class: &str, reason: &str, message: &str) -> Rejection {
    Rejection::new(class, "surface", reason, message)
}

fn unreadable() -> Rejection {
    surface(
        "invalid_argument",
        "body_unreadable",
        "The body does not read.",
    )
}

impl Request {
    /// The next request of `from`, or none once there is no more.
    fn read(from: &mut impl BufRead) -> io::Result<Option<Self>> {
        let bad = || io::Error::from(io::ErrorKind::InvalidData);
        let mut head = from.by_ref().take(MAX_HEAD_BYTES);
        let mut line = String::new();
        if head.read_line(&mut line)? == 0 {
            return Ok(None);
        }
        let mut words = line.split_whitespace().map(str::to_owned);
        let (verb, path) = words.next().zip(words.next()).ok_or_else(bad)?;
        let mut headers = Vec::new();
        loop {
            let mut line = String::new();
            if head.read_line(&mut line)? == 0 {
                return Err(bad());
            }
            let line = line.trim_end();
            if line.is_empty() {
                break;
            }
            let (name, value) = line.split_once(':').ok_or_else(bad)?;
            headers.push((name.to_ascii_lowercase(), value.trim().to_owned()));
        }
        let mut request = Self {
            verb,
            path,
            headers,
            body: Vec::new(),
        };
        let length = match request.header("content-length") {
            Some(length) => length.parse::<usize>().map_err(|_| bad())?,
            None if request.header("transfer-encoding").is_some() => return Err(bad()),
            None => 0,
        };
        if length > MAX_BODY_BYTES {
            return Err(bad());
        }
        request.body = vec![0; length];
        from.read_exact(&mut request.body)?;
        Ok(Some(request))
    }

    fn header(&self, name: &str) -> Option<&str> {
        let mut headers = self.headers.iter();
        headers
            .find(|(held, _)| held == name)
            .map(|(_, value)| value.as_str())
    }

    fn presented(&self) -> Presented {
        if let Some(value) = self.header("authorization") {
            let key = value.strip_prefix("Bearer ").map(str::trim);
            return Presented::Key(match key {
                Some(key) if !key.is_empty() => Caller::Key,
                _ => Caller::Nobody,
            });
        }
        let cookies = self.header("cookie").unwrap_or_default().split(';');
        let mut names = cookies.filter_map(|pair| pair.trim().split_once('='));
        if names.any(|(name, _)| matches!(name, "cyfr_session" | "__Host-cyfr_session")) {
            Presented::Cookie
        } else {
            Presented::Nothing
        }
    }

    /// Who this is from. A page of the home's own presents a session, and no
    /// page of another's presents anything.
    fn caller(&self) -> Result<Caller, Rejection> {
        let host = self.header("host");
        let own = |origin: &str| origin.split_once("://").map(|(_, host)| host) == host;
        let origin = self.header("origin").map(own);
        let another = || {
            surface(
                "forbidden",
                "another_origin",
                "This was not asked from this CYFR's own page.",
            )
        };
        match (self.presented(), origin) {
            (_, Some(false)) | (Presented::Cookie, None) => Err(another()),
            (Presented::Key(caller), _) => Ok(caller),
            (Presented::Cookie, _) => Ok(Caller::Person),
            (Presented::Nothing, _) => Ok(Caller::Nobody),
        }
    }

    /// The body as text, which is said to be JSON.
    fn json(&self) -> Result<&str, Rejection> {
        let kind = self.header("content-type").unwrap_or_default();
        let kind = kind.split(';').next().unwrap_or_default().trim();
        let text = std::str::from_utf8(&self.body).ok();
        text.filter(|_| kind.eq_ignore_ascii_case("application/json"))
            .ok_or_else(unreadable)
    }
}

impl Answer {
    fn json(status: u16, body: String) -> Self {
        Self {
            status,
            headers: vec![("content-type", "application/json".to_owned())],
            body,
        }
    }

    fn refused(why: &Rejection) -> Self {
        let body = serde_json::to_string(why).unwrap_or_default();
        Self::json(why.status(), body)
    }

    fn with(mut self, name: &'static str, value: impl Into<String>) -> Self {
        self.headers.push((name, value.into()));
        self
    }

    fn write(&self, to: &mut impl Write) -> io::Result<()> {
        let mut text = format!("HTTP/1.1 {} -\r\ncache-control: no-store\r\n", self.status);
        for (name, value) in &self.headers {
            text += &format!("{name}: {value}\r\n");
        }
        if self.status != 101 {
            text += &format!("content-length: {}\r\n", self.body.len());
        }
        text += "\r\n";
        text += &self.body;
        to.write_all(text.as_bytes())?;
        to.flush()
    }
}

/// Answers one connection until either end closes it.
pub(super) fn serve(home: &StubHome, stream: TcpStream) {
    // A connection that breaks is over, and nobody is left to tell.
    let _ = connection(home, &stream);
    let _ = stream.shutdown(Shutdown::Both);
}

fn connection(home: &StubHome, stream: &TcpStream) -> io::Result<()> {
    stream.set_read_timeout(Some(IDLE))?;
    stream.set_nodelay(true)?;
    let mut from = BufReader::new(stream);
    let mut to = stream;
    while let Some(request) = Request::read(&mut from)? {
        let is_upgrade = (request.verb.as_str(), request.path.as_str()) == ("GET", "/sync");
        if is_upgrade {
            match upgrades(&request) {
                Ok((caller, accepted)) => {
                    accepted.write(&mut to)?;
                    return carry(home, caller, &mut from, stream);
                }
                Err(answer) => answer.write(&mut to)?,
            }
        } else {
            answer(home, &request).write(&mut to)?;
        }
        if request.header("connection") == Some("close") {
            break;
        }
    }
    Ok(())
}

fn answer(home: &StubHome, request: &Request) -> Answer {
    let path = request.path.as_str();
    let is_door = path.starts_with(CALL) || path == "/mcp";
    match request.verb.as_str() {
        "POST" if is_door => {
            let answered = match path.strip_prefix(CALL) {
                Some(name) => call(home, request, name),
                None => mcp(home, request),
            };
            answered.unwrap_or_else(|why| Answer::refused(&why))
        }
        _ => {
            let nothing = surface("not_found", "not_found", "There is nothing here.");
            let mut answer = Answer::refused(&nothing);
            if is_door || path == "/sync" {
                answer.status = 405;
                answer = answer.with("allow", if is_door { "POST" } else { "GET" });
            }
            answer
        }
    }
}

/// One operation: its arguments are the body, and what goes beside them its
/// headers.
fn call(home: &StubHome, request: &Request, name: &str) -> Result<Answer, Rejection> {
    let caller = request.caller()?;
    let made = Made {
        name,
        args: request.json()?,
        idem: request.header("idempotency-key"),
        confirmation: request.header("cyfr-confirmation"),
    };
    // What is no JSON at all is no call yet.
    serde_json::from_str::<&RawValue>(made.args).map_err(|_| unreadable())?;
    let answer = home.call(caller, &made)?;
    Ok(Answer::json(200, answer))
}

#[derive(Deserialize)]
struct Message {
    jsonrpc: String,
    id: Option<Box<RawValue>>,
    method: String,
    params: Option<Box<RawValue>>,
}

#[derive(Deserialize)]
struct Tool {
    name: String,
    arguments: Option<Box<RawValue>>,
}

/// One MCP message. Only a key is looked at.
fn mcp(home: &StubHome, request: &Request) -> Result<Answer, Rejection> {
    let caller = match (request.caller()?, request.presented()) {
        (caller, Presented::Key(_)) => caller,
        _ => Caller::Nobody,
    };
    let body = request.json()?;
    let said = |id: Option<&RawValue>, came: Result<serde_json::Value, (i32, Rejection)>| {
        let mut reply = json!({ "jsonrpc": "2.0", "id": id });
        match came {
            Ok(result) => reply["result"] = result,
            Err((code, why)) => {
                reply["error"] = json!({ "code": code, "message": why.message, "data": why });
            }
        }
        Ok(Answer::json(200, reply.to_string()))
    };
    let unread = |code| {
        let message = "This is no message of the protocol.";
        let why = surface("invalid_argument", "message_unreadable", message);
        said(None, Err((code, why)))
    };
    if serde_json::from_str::<&RawValue>(body).is_err() {
        return unread(-32700);
    }
    let message = serde_json::from_str::<Message>(body).ok();
    let Some(message) = message.filter(|message| message.jsonrpc == "2.0") else {
        return unread(-32600);
    };
    let came = match message.method.as_str() {
        "ping" => Ok(json!({})),
        "tools/list" => Ok(json!({ "tools": home.tools })),
        "tools/call" => {
            tool(home, caller, message.params.as_deref()).map_err(|why| (why.mcp_code(), why))
        }
        _ => {
            let message = "There is no such method here.";
            let why = surface("not_found", "method_not_offered", message);
            Err((-32601, why))
        }
    };
    said(message.id.as_deref(), came)
}

fn tool(
    home: &StubHome,
    caller: Caller,
    params: Option<&RawValue>,
) -> Result<serde_json::Value, Rejection> {
    let read = params.and_then(|params| serde_json::from_str::<Tool>(params.get()).ok());
    let Tool { name, arguments } = read.ok_or_else(|| {
        let message = "The call's arguments do not read.";
        surface("invalid_argument", "arguments_malformed", message)
    })?;
    // One that is not offered here is named by nobody here.
    if home.operation(&name).is_some_and(|(_, op)| !op.mcp) {
        return Err(not_offered());
    }
    let made = Made {
        name: &name,
        args: arguments.as_ref().map_or("{}", |arguments| arguments.get()),
        idem: None,
        confirmation: None,
    };
    let answer = home.call(caller, &made)?;
    let structured: Box<RawValue> = super::raw(&answer);
    Ok(json!({
        "content": [{ "type": "text", "text": answer }],
        "structuredContent": structured,
        "isError": false,
    }))
}

/// Whose socket is asked for, and the answer that makes it one. Whether
/// there is a session is said over it, so that a kernel can tell that from a
/// proxy that carries no socket.
fn upgrades(request: &Request) -> Result<(Caller, Answer), Answer> {
    let caller = request.caller().map_err(|why| Answer::refused(&why))?;
    let is_asked = request
        .header("upgrade")
        .is_some_and(|it| it.eq_ignore_ascii_case("websocket"));
    let key = request.header("sec-websocket-key").filter(|_| is_asked);
    let Some(key) = key else {
        let nothing = surface("not_found", "not_found", "There is nothing here.");
        let mut plain = Answer::refused(&nothing);
        plain.status = 426;
        return Err(plain
            .with("connection", "upgrade")
            .with("upgrade", "websocket"));
    };
    let accepted = Answer {
        status: 101,
        headers: vec![("sec-websocket-accept", websocket::accept(key))],
        body: String::new(),
    };
    let accepted = accepted
        .with("connection", "upgrade")
        .with("upgrade", "websocket");
    // A key has no session, and there is no other way to have one.
    let caller = match caller {
        Caller::Person => Caller::Person,
        Caller::Key | Caller::Nobody => Caller::Nobody,
    };
    Ok((caller, accepted))
}

/// Carries a socket until either end closes it.
fn carry(
    home: &StubHome,
    caller: Caller,
    from: &mut impl Read,
    stream: &TcpStream,
) -> io::Result<()> {
    stream.set_read_timeout(None)?;
    let session = Mutex::new(Session::new(home, caller));
    let to = Mutex::new(stream);
    std::thread::scope(|scope| {
        scope.spawn(|| {
            // Whatever ends the writing ends the socket, and the reading.
            let _ = says(home, &session, &to);
            let _ = stream.shutdown(Shutdown::Both);
        });
        loop {
            match websocket::next(from, End::Server) {
                Ok(Incoming::Text(text)) => held(&session).heard(&text),
                Ok(Incoming::Ping(ping)) => {
                    let _ = websocket::pong(&mut *held(&to), End::Server, &ping);
                }
                Ok(Incoming::Pong) => {}
                Ok(Incoming::Close(_)) | Err(Broken::Cut) => {
                    held(&session).close(None, Closing::Done);
                }
                Err(Broken::Refused(why)) => held(&session).close(None, why),
            }
            home.change(|_| ());
            if held(&session).is_over() {
                return;
            }
        }
    });
    Ok(())
}

fn held<T>(lock: &Mutex<T>) -> MutexGuard<'_, T> {
    lock.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Writes what there is to say until the last of it.
fn says(home: &StubHome, session: &Mutex<Session<'_>>, to: &Mutex<&TcpStream>) -> io::Result<()> {
    let mut unanswered = 0;
    loop {
        let seen = home.changes();
        let next = held(session).take();
        match next {
            Some(Saying::Text(text)) => websocket::say(&mut *held(to), End::Server, &text)?,
            Some(Saying::Close(why)) => {
                return websocket::close(&mut *held(to), End::Server, why as u16);
            }
            None if home.changes_after(seen, PING_EVERY) => unanswered = 0,
            None if unanswered == MAX_UNANSWERED => return Ok(()),
            None => {
                unanswered += 1;
                let ping = FromHome::Ping(Ping::of()).write();
                websocket::say(&mut *held(to), End::Server, &ping)?;
            }
        }
    }
}
