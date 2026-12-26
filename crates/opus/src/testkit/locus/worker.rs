// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Both ends of a Locus's runtime role as a test plays them: the worker
//! service a home starts a run on, and the runner that calls the home back.
//! Each holds the home to the wire as the shipped one does.

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use prima::Secret;
use prima::digest::Digest;
use prima::json::{self, Members, Value};
use prima::locus::envelope::{self, AUTH_HEADER, Answer};
use prima::locus::host_api::{CallFields, Callback, Frame, Frames, Half};
use prima::locus::worker::{
    Assignment, Attempt, AttemptKeys, Dispatch, DispatchKind, Root, Token, open_attempt_keys,
};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpListener;
use tokio::sync::mpsc;

use crate::Opus;

/// How many runners and reports a test made: no two present one nonce.
static MADE: AtomicU64 = AtomicU64::new(0);

pub const SERVICE: &str = "wrk_test";
pub const BOOT: &str = "boot_test";
const ROOT: [u8; 32] = [7; 32];

pub fn root() -> Root {
    Root::new(Secret::new(ROOT))
}

pub fn now_ms() -> u64 {
    let since = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH);
    since.unwrap().as_millis() as u64
}

/// One HTTP message off `from`: its first line, its headers in lower case
/// and its body, whole or in chunks.
pub async fn message<R: tokio::io::AsyncBufRead + Unpin>(
    from: &mut R,
) -> Option<(String, Vec<(String, String)>, Vec<u8>)> {
    let mut first = String::new();
    if from.read_line(&mut first).await.ok()? == 0 {
        return None;
    }
    let mut headers = Vec::new();
    loop {
        let mut line = String::new();
        from.read_line(&mut line).await.ok()?;
        let Some((name, value)) = line.trim_end().split_once(':') else {
            break;
        };
        headers.push((name.to_ascii_lowercase(), value.trim().to_owned()));
    }
    let header = |name: &str| headers.iter().find(|(given, _)| given == name);
    let mut body = Vec::new();
    if header("transfer-encoding").is_some() {
        loop {
            let mut size = String::new();
            from.read_line(&mut size).await.ok()?;
            let size = usize::from_str_radix(size.trim(), 16).ok()?;
            let mut piece = vec![0; size + 2];
            from.read_exact(&mut piece).await.ok()?;
            if size == 0 {
                break;
            }
            body.extend(&piece[..size]);
        }
    } else if let Some((_, length)) = header("content-length") {
        body = vec![0; length.parse().ok()?];
        from.read_exact(&mut body).await.ok()?;
    }
    Some((first.trim_end().to_owned(), headers, body))
}

/// What a home asked its worker service to start.
pub struct Started {
    pub assignment: Assignment,
    pub token: String,
    pub input: String,
    pub keys: AttemptKeys,
}

/// A worker service as a home meets one: it answers its status and takes
/// each start, verified under the dispatch key as a real one verifies it.
pub struct Worker {
    pub url: String,
    pub started: mpsc::UnboundedReceiver<Started>,
    /// The id of each run it was told to end.
    pub killed: mpsc::UnboundedReceiver<String>,
}

impl Worker {
    #[expect(
        clippy::disallowed_methods,
        reason = "a test starts work of its own, under no home's scope"
    )]
    pub async fn serve() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let (starts, started) = mpsc::unbounded_channel();
        let (kills, killed) = mpsc::unbounded_channel();
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let mut stream = BufReader::new(stream);
                let Some((first, headers, body)) = message(&mut stream).await else {
                    continue;
                };
                let answer = Self::answer(&first, &headers, &body, &starts, &kills);
                let answer = format!(
                    "HTTP/1.1 200 OK\r\ncontent-length: {}\r\n\r\n{answer}",
                    answer.len()
                );
                let _ = stream.write_all(answer.as_bytes()).await;
            }
        });
        Self {
            url,
            started,
            killed,
        }
    }

    fn answer(
        first: &str,
        headers: &[(String, String)],
        body: &[u8],
        starts: &mpsc::UnboundedSender<Started>,
        kills: &mpsc::UnboundedSender<String>,
    ) -> String {
        let worker = root().worker_key(SERVICE).ok().unwrap();
        let header = &headers
            .iter()
            .find(|(name, _)| name == AUTH_HEADER)
            .unwrap()
            .1;
        let key_of = |service: &str| (service == SERVICE).then(|| worker.dispatch());
        let verified = Dispatch::verify(DispatchKind::Request, header, now_ms(), key_of);
        let (_, named) = verified.expect("a home signs what it asks");
        assert_eq!(named, Digest::of(body));
        let (op, args) = envelope::read_request(body).unwrap();
        assert_eq!(first, format!("POST /worker/v1/{op} HTTP/1.1"));
        let text = |name: &str| args.get(name).unwrap().as_text().unwrap().to_owned();
        match op.as_str() {
            "status" => envelope::write_ok(
                &json::read(
                    format!(
                        r#"{{"attempts":[],"boot":"{BOOT}","memory_bytes":null,"refusal":null,
                    "runners":{{"busy":0,"fresh":1,"idle":0,"tainted":0}},"service":"{SERVICE}"}}"#
                    )
                    .as_bytes(),
                )
                .unwrap(),
            ),
            "start" => {
                let token = text("assignment");
                let assignment = Assignment::read(&Token::from_wire(token.clone())).unwrap();
                let sealed = text("sealed_keys");
                let (attempt, keys) = open_attempt_keys(&worker.dispatch_seal(), &sealed)
                    .expect("the keys are sealed for this service");
                assert_eq!(attempt, assignment.attempt);
                let input = text("input");
                assert_eq!(assignment.input_digest, Digest::of(input.as_bytes()));
                let started = Started {
                    assignment,
                    token,
                    input,
                    keys,
                };
                starts.send(started).ok();
                envelope::write_ok(&Value::Bool(true))
            }
            "kill" => {
                kills.send(text("execution_id")).ok();
                envelope::write_ok(&Value::Bool(true))
            }
            _ => envelope::write_ok(&Value::Bool(true)),
        }
    }
}

/// What a call was answered.
#[derive(PartialEq)]
pub enum Reply {
    /// Nothing at all: the connection ended without an answer.
    Nothing,
    /// Refused before its body was opened, in the clear.
    Plain(u16, String),
    Ok(Value),
    Refused(String, Members),
    Frames(Vec<Frame>),
}

/// Which answer it is, with a refusal's name and never a body: a failed
/// assertion prints nothing a response held.
impl std::fmt::Debug for Reply {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Nothing => f.write_str("nothing"),
            Self::Plain(status, _) => write!(f, "a refusal in the clear at status {status}"),
            Self::Ok(_) => f.write_str("ok"),
            Self::Refused(error, _) => write!(f, "refused {error}"),
            Self::Frames(frames) => write!(f, "{} frames", frames.len()),
        }
    }
}

impl Reply {
    /// Which answer it is, and nothing of what it carries.
    pub fn kind(&self) -> &'static str {
        match self {
            Self::Nothing => "nothing",
            Self::Plain(..) => "a refusal in the clear",
            Self::Ok(_) => "ok",
            Self::Refused(..) => "a refusal",
            Self::Frames(_) => "frames",
        }
    }

    pub fn ok(self) -> Value {
        match self {
            Self::Ok(value) => value,
            other => panic!("answered {}", other.kind()),
        }
    }

    /// The name of the refusal, and what it carries beside it as JSON.
    pub fn refused(self) -> (String, String) {
        match self {
            Self::Refused(error, fields) => (error, json::write(&Value::Object(fields))),
            other => panic!("answered {}", other.kind()),
        }
    }
}

/// The JSON `text` spells.
pub fn value(text: &str) -> Value {
    json::read(text.as_bytes()).unwrap()
}

/// A runner as a home meets one: it holds its attempt's keys, and signs
/// and seals each call as the shipped runner does.
pub struct Runner {
    pub attempt: Attempt,
    pub boot: String,
    pub runner: String,
    pub member: String,
    pub keys: AttemptKeys,
    /// The home it calls, each call on a connection of its own.
    opus: Arc<Opus>,
    /// Which of a test's runners it is: no two present one nonce.
    id: u64,
    calls: u64,
}

/// A connection `opus` serves, as the island's network would bring it.
#[expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]
pub fn connection(opus: &Arc<Opus>) -> BufReader<tokio::io::DuplexStream> {
    let (here, there) = tokio::io::duplex(1 << 20);
    let serving = opus.clone();
    tokio::spawn(async move { serving.serve_host(there).await });
    BufReader::new(here)
}

impl Runner {
    /// The runner `started` is given to, on a connection `opus` serves.
    pub fn of(opus: &Arc<Opus>, started: &Started, runner: &str) -> Self {
        let keys = root()
            .attempt_keys(&started.assignment.attempt)
            .ok()
            .unwrap();
        assert!(keys.call.eq_ct(&started.keys.call) && keys.seal.eq_ct(&started.keys.seal));
        Self {
            attempt: started.assignment.attempt.clone(),
            boot: started.assignment.boot.clone(),
            runner: runner.to_owned(),
            member: started.assignment.member.clone(),
            keys,
            opus: opus.clone(),
            id: MADE.fetch_add(1, Ordering::Relaxed),
            calls: 0,
        }
    }

    /// The home it calls.
    pub fn home(&self) -> &Arc<Opus> {
        &self.opus
    }

    /// The runner of the child that `answer`, to an `admit_child` of this
    /// one's, hands over: its attempt's keys open under this one's alone.
    pub fn child(&self, answer: &Value) -> (Assignment, Self) {
        let text = |name: &str| answer.get(name).unwrap().as_text().unwrap().to_owned();
        let assignment = Assignment::read(&Token::from_wire(text("assignment"))).unwrap();
        let sealed = text("attempt_keys");
        let (attempt, keys) = open_attempt_keys(&self.keys.seal, &sealed)
            .expect("the keys are sealed for the attempt that asked");
        assert_eq!(attempt, assignment.attempt);
        let input = text("input");
        assert_eq!(assignment.input_digest, Digest::of(input.as_bytes()));
        let child = Self {
            attempt,
            boot: assignment.boot.clone(),
            runner: self.runner.clone(),
            member: assignment.member.clone(),
            keys,
            opus: self.opus.clone(),
            id: MADE.fetch_add(1, Ordering::Relaxed),
            calls: 0,
        };
        (assignment, child)
    }

    pub fn fields(&mut self) -> CallFields {
        self.calls += 1;
        CallFields {
            attempt: self.attempt.clone(),
            boot: self.boot.clone(),
            runner: self.runner.clone(),
            member: self.member.clone(),
            ts: now_ms(),
            nonce: format!("n_{}_{}", self.id, self.calls),
        }
    }

    /// Posts `callback` with `args`, a JSON object, and reads its answer.
    pub async fn call(&mut self, callback: Callback, args: &str) -> Reply {
        let fields = self.fields();
        self.call_as(callback, args, fields, |_| {}).await
    }

    /// The same under `fields`, with `spoil` at the sealed body once its
    /// header is signed.
    pub async fn call_as(
        &mut self,
        callback: Callback,
        args: &str,
        fields: CallFields,
        spoil: impl FnOnce(&mut String),
    ) -> Reply {
        let args = value(args);
        let body = envelope::write_request(callback.name(), args.as_object().unwrap());
        let mut iv = [0; 12];
        getrandom::fill(&mut iv).unwrap();
        let seal = &self.keys.seal;
        let mut sealed = fields
            .seal(seal, Half::Body, body.as_bytes(), &iv)
            .ok()
            .unwrap();
        let header = fields
            .sign(&self.keys.call, sealed.as_bytes())
            .ok()
            .unwrap();
        spoil(&mut sealed);
        let request = format!(
            "POST {} HTTP/1.1\r\n{AUTH_HEADER}: {header}\r\ncontent-length: {}\r\n\r\n{sealed}",
            callback.route(),
            sealed.len()
        );
        let mut stream = connection(&self.opus);
        let posted = stream.get_mut().write_all(request.as_bytes());
        posted.await.unwrap();
        let Some((first, headers, body)) = message(&mut stream).await else {
            return Reply::Nothing;
        };
        // The home ends the connection with its one answer.
        assert!(message(&mut stream).await.is_none());
        let status: u16 = first.split(' ').nth(1).unwrap().parse().unwrap();
        let framed = headers.iter().any(|(name, value)| {
            name == "content-type" && value == prima::locus::host_api::FRAMES_CONTENT_TYPE
        });
        if framed {
            let call_id = args.get("call_id").and_then(Value::as_text).unwrap();
            let mut frames = Frames::new(&self.keys.seal, call_id);
            let (mut read, mut rest) = (Vec::new(), body.as_slice());
            while let Some((length, after)) = rest.split_first_chunk::<4>() {
                let (frame, after) = after.split_at(u32::from_be_bytes(*length) as usize);
                read.push(frames.read(frame).unwrap());
                rest = after;
            }
            assert!(frames.done() && rest.is_empty());
            return Reply::Frames(read);
        }
        let text = String::from_utf8(body).unwrap();
        let Ok(plain) = fields.open(&self.keys.seal, Half::Answer, &text) else {
            return Reply::Plain(status, text);
        };
        assert_eq!(status, 200);
        match envelope::read_answer(&plain) {
            Answer::Ok(value) => Reply::Ok(value),
            Answer::Refused { error, fields } => Reply::Refused(error, fields),
            Answer::Lost => panic!("an answer of no wire"),
        }
    }

    /// Claims the attempt with the assignment it was started with.
    pub async fn attach(&mut self, started: &Started) -> Reply {
        let args = format!(r#"{{"assignment":"{}"}}"#, started.token);
        self.call(Callback::Attach, &args).await
    }
}

/// A report of a worker service, signed as one signs it, posted to `opus`.
pub async fn report(opus: &Arc<Opus>, callback: Callback, args: &str) -> (u16, String) {
    let (header, body) = signed_report(callback, args);
    posts_report(opus, callback, &header, &body).await
}

/// The header and the body of a report.
pub fn signed_report(callback: Callback, args: &str) -> (String, String) {
    let body = envelope::write_request(callback.name(), value(args).as_object().unwrap());
    let dispatch = Dispatch {
        service: SERVICE.to_owned(),
        boot: BOOT.to_owned(),
        ts: now_ms(),
        nonce: format!("n_report_{}", MADE.fetch_add(1, Ordering::Relaxed)),
    };
    let key = root().worker_key(SERVICE).ok().unwrap().dispatch();
    let header = dispatch
        .sign(DispatchKind::Report, &key, body.as_bytes())
        .ok()
        .unwrap();
    (header, body)
}

/// Posts a signed report where `callback` is answered.
pub async fn posts_report(
    opus: &Arc<Opus>,
    callback: Callback,
    header: &str,
    body: &str,
) -> (u16, String) {
    let request = format!(
        "POST {} HTTP/1.1\r\n{AUTH_HEADER}: {header}\r\ncontent-length: {}\r\n\r\n{body}",
        callback.route(),
        body.len()
    );
    let mut stream = connection(opus);
    stream
        .get_mut()
        .write_all(request.as_bytes())
        .await
        .unwrap();
    let (first, _, body) = message(&mut stream).await.unwrap();
    let status = first.split(' ').nth(1).unwrap().parse().unwrap();
    (status, String::from_utf8(body).unwrap())
}
