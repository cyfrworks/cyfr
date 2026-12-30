// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A Locus's runtime as a test plays it: the service a home starts a run on,
//! and the runner that calls the home back. Each holds the home to the wire
//! as the shipped one does.

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use prima::digest::Digest;
use prima::json::{self, Members, Value, object};
use prima::locus::envelope::{self, Answer};
use prima::locus::host_api::{CallFields, Callback, Frame, Frames, Half, admission_parts};
use prima::locus::recipient::{Disclosed, runner_context, runner_statement};
use prima::locus::worker::{Assignment, Attempt, AttemptKeys, Root, Token, open_attempt_keys};
use prima::{Generation, Secret};
use sanctum::testing::recipient::{Locus, RUNNER, Reads};
use tokio::sync::mpsc;

use super::homes::{Homes, Shared};
use super::pool::Pool;
use super::runtime::{Pair, Question, Runtime, Told};
use crate::Opus;
use crate::locus::read_attempt_id;
use crate::locus::stream::Heard;

/// How many runners a test made: no two present one nonce.
static MADE: AtomicU64 = AtomicU64::new(0);

pub const SERVICE: &str = "wrk_test";
pub const BOOT: &str = "boot_test";
/// What the usual home and its Locus share.
pub const ROOT: Shared = [7; 32];

/// What the usual home makes of it.
pub fn root() -> Root {
    Root::new(Secret::new(ROOT))
}

pub fn now_ms() -> u64 {
    let since = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH);
    since.unwrap().as_millis() as u64
}

/// What a home asked its worker service to start.
pub struct Started {
    pub assignment: Assignment,
    pub token: String,
    pub input: String,
    pub keys: AttemptKeys,
    /// What its home and its Locus share.
    root: Root,
}

/// A worker service as a home meets one: it takes each start, whose keys it
/// opens as a real one opens them.
pub struct Worker {
    pub runtime: Runtime,
    /// What it counted of its runs.
    pub pool: Pool,
    pub started: mpsc::UnboundedReceiver<Started>,
    /// The id of each run it was told to end.
    pub killed: mpsc::UnboundedReceiver<String>,
}

impl Worker {
    pub fn serve() -> Self {
        Self::of(Homes::default())
    }

    /// One that has these homes.
    pub fn of(homes: Homes) -> Self {
        let (starts, started) = mpsc::unbounded_channel();
        let (kills, killed) = mpsc::unbounded_channel();
        let pool = Pool::runtime(homes.clone());
        let (known, counted) = (homes.clone(), pool.clone());
        let runtime = Runtime::of(homes, move |asked| {
            let told = Self::answer(&known, &counted, &asked, &starts, &kills);
            async move { told }
        });
        Self {
            runtime,
            pool,
            started,
            killed,
        }
    }

    fn answer(
        homes: &Homes,
        pool: &Pool,
        asked: &Question,
        starts: &mpsc::UnboundedSender<Started>,
        kills: &mpsc::UnboundedSender<String>,
    ) -> Told {
        let text = |name: &str| asked.args.get(name).unwrap().as_text().unwrap().to_owned();
        match asked.op.as_str() {
            "start" => {
                let token = text("assignment");
                let assignment = Assignment::read(&Token::from_wire(token.clone())).unwrap();
                let root = homes.root(asked.home);
                let worker = root.worker_key(SERVICE).ok().unwrap();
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
                    root,
                };
                starts.send(started).ok();
            }
            "kill" => drop(kills.send(text("execution_id"))),
            "pool" => return Some(pool.tells(asked.home, &asked.body)),
            _ => return Some((503, envelope::write_error("unavailable", &Members::new()))),
        }
        Some((200, envelope::write_ok(&Value::Bool(true))))
    }
}

/// What a call was answered.
#[derive(PartialEq)]
pub enum Reply {
    /// Nothing at all: nobody can say what became of it.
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
/// and seals each call as the shipped runner does. What it is shown of a
/// credential is sealed to a key of its own, which its Locus signed for.
pub struct Runner {
    pub attempt: Attempt,
    pub boot: String,
    pub runner: String,
    pub member: String,
    pub keys: AttemptKeys,
    reads: Reads,
    /// The home it calls, each call on a stream of its own.
    opus: Arc<Opus>,
    /// Which of a test's runners it is: no two present one nonce.
    id: u64,
    calls: u64,
}

/// Asks `opus` for `op` on a stream of its own, and answers what that is
/// answered: its status and all its bytes, and whether how many was said
/// first. None where nobody can say.
pub async fn asks(
    opus: &Arc<Opus>,
    op: &str,
    header: Option<&str>,
    body: &[u8],
) -> Option<(u16, Vec<u8>, bool)> {
    let pair = Pair::of(opus);
    let mut asked = pair.locus.opens(op, header, body.to_vec()).unwrap();
    let Heard::Answer(answer) = asked.next().await? else {
        panic!("an answer begins with its status")
    };
    let bytes = asked.whole(usize::MAX).await?;
    Some((answer.status, bytes, answer.bytes.is_some()))
}

impl Runner {
    /// The runner `started` is given to, which calls `opus`.
    pub fn of(opus: &Arc<Opus>, started: &Started, runner: &str) -> Self {
        let keys = started.root.attempt_keys(&started.assignment.attempt);
        let keys = keys.ok().unwrap();
        assert!(keys.call.eq_ct(&started.keys.call) && keys.seal.eq_ct(&started.keys.seal));
        Self {
            attempt: started.assignment.attempt.clone(),
            boot: started.assignment.boot.clone(),
            runner: runner.to_owned(),
            member: started.assignment.member.clone(),
            keys,
            reads: Reads::new(),
            opus: opus.clone(),
            id: MADE.fetch_add(1, Ordering::Relaxed),
            calls: 0,
        }
    }

    /// The home it calls.
    pub fn home(&self) -> &Arc<Opus> {
        &self.opus
    }

    /// Its attempt called just now as often as its home keeps in mind of one.
    pub fn has_called_without_end(&self) {
        let home = self.opus.sanctum.store().home();
        let (run, fence) = read_attempt_id(home, &self.attempt.attempt).unwrap();
        let fence = Generation::new(fence).unwrap();
        self.opus.nonces.fills((run, fence));
    }

    /// Its home has as many runs as it keeps the calls of.
    pub fn is_among_all_the_home_can_have(&self) {
        self.opus.nonces.has_no_share_left();
    }

    /// How many calls its home keeps in mind, of every attempt's.
    pub fn calls_kept(&self) -> usize {
        self.opus.nonces.held()
    }

    /// The runner of the child that `answer`, to an `admit_child` of this
    /// one's, hands over, what admits it and what is beside that as one: its
    /// attempt's keys open under this one's alone.
    pub fn child(&self, answer: &Value) -> (Assignment, Self) {
        let text = |name: &str| answer.get(name).unwrap().as_text().unwrap().to_owned();
        let assignment = Assignment::read(&Token::from_wire(text("assignment"))).unwrap();
        let sealed = text("attempt_keys");
        let (attempt, keys) = open_attempt_keys(&self.keys.seal, &sealed)
            .expect("the keys are sealed for the attempt that asked");
        assert_eq!(attempt, assignment.attempt);
        assert_eq!(text("attempt"), attempt.attempt);
        let input = text("input");
        assert_eq!(assignment.input_digest, Digest::of(input.as_bytes()));
        let child = Self {
            attempt,
            boot: assignment.boot.clone(),
            runner: self.runner.clone(),
            member: assignment.member.clone(),
            keys,
            reads: Reads::new(),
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

    /// Its own key, and its Locus's word that it is its attempt's.
    pub fn recipient(&mut self) -> Value {
        let fields = self.fields();
        let public_key = &self.reads.public_key;
        let statement = runner_statement(public_key, &fields);
        let signature = Locus::new(1).signs(&statement.unwrap());
        object([
            ("public_key", public_key.as_str().into()),
            ("signature", signature.as_str().into()),
        ])
    }

    /// What it was shown of a credential by `answer`, to the call `fields` is
    /// of, if that was sealed to it as this.
    pub fn opens(&self, fields: &CallFields, answer: &Value) -> Option<String> {
        let part = |name: &str| Some(answer.get(name)?.as_text()?.to_owned());
        let disclosed = Disclosed {
            enc: part("enc")?,
            ciphertext: part("ciphertext")?,
        };
        let context = runner_context(fields).ok()?;
        String::from_utf8(self.reads.open(RUNNER, &context, &disclosed)?).ok()
    }

    /// Asks for `callback` with `args`, a JSON object, and reads its answer.
    /// Where it asks to be shown a credential and `args` name no recipient, it
    /// names itself.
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
        let mut args = value(args);
        if matches!(callback, Callback::OauthToken | Callback::SecretGet)
            && args.get("recipient").is_none()
        {
            let mut named = args.as_object().unwrap().clone();
            named.insert("recipient".to_owned(), self.recipient());
            args = Value::Object(named);
        }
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
        let op = callback.name();
        let answered = asks(&self.opus, op, Some(&header), sealed.as_bytes()).await;
        let Some((status, body, is_whole)) = answered else {
            return Reply::Nothing;
        };
        if !is_whole {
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
        let open = |half, sealed: &str| fields.open(&self.keys.seal, half, sealed);
        let (admits, answer) = match admission_parts(&text) {
            Some((admits, answer)) => (Some(admits), answer),
            None => (None, text.as_str()),
        };
        let Ok(plain) = open(Half::Answer, answer) else {
            return Reply::Plain(status, text);
        };
        assert_eq!(status, 200);
        assert!(admits.is_none() || callback == Callback::AdmitChild);
        let mut beside = admits.map_or_else(Members::new, |admits| {
            let plain = open(Half::Admits, admits).expect("sealed for the call");
            let Answer::Ok(Value::Object(members)) = envelope::read_answer(&plain) else {
                panic!("what admits a child is no answer")
            };
            members
        });
        match envelope::read_answer(&plain) {
            Answer::Ok(Value::Object(members)) if admits.is_some() => {
                for (name, value) in members.iter() {
                    beside.insert(name.to_owned(), value.clone());
                }
                Reply::Ok(Value::Object(beside))
            }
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

/// What `opus` answers `args`, which its worker service says of its runners
/// as `callback`.
pub async fn report(opus: &Arc<Opus>, callback: Callback, args: &str) -> (u16, String) {
    let body = envelope::write_request(callback.name(), value(args).as_object().unwrap());
    let answered = asks(opus, callback.name(), None, body.as_bytes()).await;
    let (status, body, _) = answered.expect("a report is answered");
    (status, String::from_utf8(body).unwrap())
}
