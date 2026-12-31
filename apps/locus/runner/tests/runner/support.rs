// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A scripted service end for the real binary: it starts `cyfr-runner`
//! with its control channel on standard input and output and its relay on
//! a unix socket it listens on (the two transport names the test build's
//! direct launcher uses), assigns it a job, and answers each host call the
//! runner makes as a script says, recording every call it was sent.

#![allow(dead_code)]

use std::collections::BTreeMap;
use std::io::{BufRead as _, BufReader, Read as _, Write as _};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitStatus, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use prima::Secret;
use prima::b64;
use prima::digest::Digest;
use prima::locus::host_api::{BoundaryRefusal, CallFields, Callback, Half};
use prima::locus::recipient::runner_context;
use prima::locus::worker::{Attempt, AttemptKeys, Token, seal_attempt_keys};
use prima::mac::{Field, Key};
use serde_json::{Value, json};
use zeroize::Zeroizing;

use cyfr_runner::boundary::{VAL_BYTES, held};
use cyfr_runner::control::{self, Message};
use cyfr_runner::host::{Caller, Keyed, Place, Post, Reached};
use cyfr_runner::relay::{MAX_PIECE_BYTES, VERSION};

pub const RUNNER: &str = "run_test-runner";
pub const SERVICE: &str = "wrk_testservice";
pub const BOOT: &str = "boot_test-boot";
pub const MEMBER: &str = "cyfr@127.0.0.1#boot_test-member";
pub const ATHANOR: &str = "ath_test-athanor";

/// 32 bytes from the system's random source: no key or IV of the tests is
/// a literal.
pub fn random_key() -> [u8; 32] {
    std::array::from_fn(|_| {
        let byte = getrandom::u32().expect("the operating system's random source answers");
        byte.to_le_bytes()[0]
    })
}

/// `bytes` as the codecs take a key.
pub fn key(bytes: &[u8; 32]) -> Key {
    Secret::new(*bytes)
}

/// The largest `n` such that a call whose only argument is a `list<u8>` of
/// `n` bytes, and whose document holds `overhead` bytes besides that
/// list's base64 text, is held within `limit`: its parameter's slot and
/// its `n` elements built, and its decoded bytes held besides (`held`).
pub fn list_u8_threshold(limit: u64, overhead: u64) -> u64 {
    let fits = |n: u64| {
        let input = overhead.saturating_add(n.div_ceil(3).saturating_mul(4));
        let built = VAL_BYTES.saturating_mul(n.saturating_add(1));
        held(input, built, n) <= limit
    };
    if !fits(0) {
        return 0;
    }
    let (mut fit, mut over) = (0u64, limit.saturating_add(1));
    while over - fit > 1 {
        let mid = fit + (over - fit) / 2;
        if fits(mid) {
            fit = mid;
        } else {
            over = mid;
        }
    }
    fit
}

/// The repository's root.
pub fn root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..")
}

/// The bytes of a repository file.
pub fn bytes(path: &str) -> Vec<u8> {
    let path = root().join(path);
    std::fs::read(&path).unwrap_or_else(|error| panic!("{}: {error}", path.display()))
}

/// A vector file under `contracts/vectors`.
pub fn fixture(name: &str) -> Value {
    serde_json::from_slice(&bytes(&format!("contracts/vectors/{name}"))).expect("a vector file")
}

/// The test WASM of Locus's suite and the seed's reagents.
pub const HOSTILE: &str = "tests/wasm/hostile";
pub const TEST_WASM: &str = "tests/wasm";

/// The runner's test reagent (`tests/wasm/probe`).
pub const PROBE: &str = "tests/wasm/probe/probe.wasm";

/// The call document of `function` with `args`.
pub fn call(function: &str, args: Value) -> String {
    json!({"function": function, "args": args}).to_string()
}

/// The time, in Unix milliseconds.
pub fn now_ms() -> u64 {
    u64::try_from(
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .expect("after the epoch")
            .as_millis(),
    )
    .expect("a time in range")
}

/// The first `count` processors this process may run on, as `taskset -c`
/// names them.
pub fn allowed_cpus(count: usize) -> String {
    let status = std::fs::read_to_string("/proc/self/status").expect("the process's status");
    let list = status
        .lines()
        .find_map(|line| line.strip_prefix("Cpus_allowed_list:"))
        .expect("the allowed processors")
        .trim()
        .to_owned();
    let mut cpus = Vec::new();
    for part in list.split(',') {
        match part.split_once('-') {
            Some((from, to)) => {
                let (from, to): (u32, u32) = (
                    from.parse().expect("a processor"),
                    to.parse().expect("a processor"),
                );
                cpus.extend((from..=to).map(|cpu| cpu.to_string()));
            }
            None => cpus.push(part.to_owned()),
        }
    }
    assert!(cpus.len() >= count, "{count} processors of {list}");
    cpus[..count].join(",")
}

/// The runner's peak resident memory, in KiB.
pub fn peak_kib(pid: u32) -> u64 {
    std::fs::read_to_string(format!("/proc/{pid}/status"))
        .unwrap_or_default()
        .lines()
        .find_map(|line| line.strip_prefix("VmHWM:"))
        .and_then(|rest| rest.split_whitespace().next())
        .and_then(|kib| kib.parse().ok())
        .unwrap_or(0)
}

/// One job: what its assignment says, its input and its reagent.
#[derive(Clone)]
pub struct Job {
    pub execution_id: String,
    pub attempt: String,
    pub reference: String,
    pub reagent: Vec<u8>,
    pub input: Vec<u8>,
    pub timeout_ms: u64,
    /// How much later than that its `deadline` is.
    pub at_cards_ms: u64,
    pub authority: Value,
    /// How many libraries its assignment says are composed into its
    /// reagent: written only when there are some, as CYFR writes it.
    pub libraries: u64,
    /// The attempt's keys, drawn for the job, which a scan of the runner's
    /// memory looks for.
    pub call_key: [u8; 32],
    pub seal_key: [u8; 32],
    /// What its assignment names beside the attempt: its athanor, service,
    /// boot and member.
    pub athanor: String,
    pub service: String,
    pub boot: String,
    pub member: String,
    /// The attempt its keys name, when it is not its assignment's.
    pub keys_attempt: Option<Attempt>,
    /// The jobs of its subtree the service admitted as children, shared by
    /// every copy: the service end opens each one's calls under its keys.
    pub family: Arc<Mutex<Vec<Job>>>,
    /// The executions of its subtree the service cancelled, shared by every
    /// copy: CYFR refuses each one's `fail`, the cancel having fenced it.
    pub cancelled: Arc<Mutex<Vec<String>>>,
}

impl Job {
    /// The job bound to a node of its own whose limits are the zero
    /// limits with `limits` in their place.
    pub fn bound(mut self, limits: Value) -> Job {
        let mut node = json!({"max_concurrent_tasks": 1,
                              "max_memory_bytes": 67_108_864, "max_request_size": 1_048_576,
                              "max_response_size": 5_242_880,
                              "rate_limit": {"requests": 100, "window": "1m"}, "timeout": "30s"});
        node.as_object_mut()
            .expect("limits")
            .extend(limits.as_object().expect("limits").clone());
        self.authority = json!({"cursor": {"bound": self.reference}, "depth": 0,
            "activation": {}, "budget": {"id": "bgt_test"},
            "chain": [self.reference],
            "policy": {"canonical": "jcs-1",
                       "nodes": {self.reference.clone(): {"edges": {}, "limits": node}}}});
        self
    }

    /// A job running the reagent at `path` on `input`, its call document
    /// (`{"function": ..., "args": {...}}`).
    pub fn new(path: &str, input: &str) -> Job {
        static NEXT: AtomicU64 = AtomicU64::new(1);
        let n = NEXT.fetch_add(1, Ordering::Relaxed);
        Job {
            execution_id: format!("exec_test-{n}"),
            attempt: format!("att_test-{n}"),
            reference: "r:local.test:0.1.0".to_owned(),
            reagent: bytes(path),
            input: input.as_bytes().to_vec(),
            timeout_ms: 30_000,
            at_cards_ms: 60_000,
            libraries: 0,
            authority: json!({"cursor": "unbound", "depth": 0,
                              "activation": {}, "budget": {"id": "bgt_test"}, "chain": []}),
            call_key: random_key(),
            seal_key: random_key(),
            athanor: ATHANOR.to_owned(),
            service: SERVICE.to_owned(),
            boot: BOOT.to_owned(),
            member: MEMBER.to_owned(),
            keys_attempt: None,
            family: Arc::new(Mutex::new(Vec::new())),
            cancelled: Arc::new(Mutex::new(Vec::new())),
        }
    }

    /// A child of this job's subtree, running the reagent at `path` on
    /// `input`, its call document: of the same athanor and member, sharing
    /// its family.
    pub fn child(&self, path: &str, input: &str) -> Job {
        let mut child = Job::new(path, input);
        child.athanor.clone_from(&self.athanor);
        child.family = self.family.clone();
        child.cancelled = self.cancelled.clone();
        child
    }

    /// The job whose attempt is `attempt`: this one or a child admitted.
    pub fn of(&self, attempt: &str) -> Job {
        if attempt == self.attempt {
            return self.clone();
        }
        self.family
            .lock()
            .expect("the family")
            .iter()
            .find(|child| child.attempt == attempt)
            .cloned()
            .unwrap_or_else(|| self.clone())
    }

    /// CYFR's answer to an `admit_child` of this job's for `child`: its
    /// assignment, its keys sealed under this job's seal key and its
    /// input. The child joins the family.
    ///
    /// What admits it and what is beside that are one here: `as_cyfr` parts them.
    pub fn admitted(&self, child: &Job) -> Value {
        self.family.lock().expect("the family").push(child.clone());
        json!({"assignment": child.token(), "attempt_keys": self.sealed_keys(child),
               "attempt": child.attempt,
               "input": String::from_utf8(child.input.clone()).expect("a text input")})
    }

    /// The `cancel_child` line for `child`, which CYFR then holds fenced.
    pub fn cancel(&self, child: &Job) -> Vec<u8> {
        self.cancelled
            .lock()
            .expect("the cancelled")
            .push(child.execution_id.clone());
        control::encode(&Message::CancelChild {
            execution_id: child.execution_id.clone(),
        })
        .expect("a cancel_child frame")
    }

    /// `child`'s keys sealed for this job's runner under its seal key, as
    /// `prima::locus::worker::seal_attempt_keys` seals them.
    pub fn sealed_keys(&self, child: &Job) -> String {
        sealed_attempt_keys(&self.seal_key, &child.keyed())
    }

    pub fn digest(&self) -> String {
        Digest::of(&self.reagent).to_string()
    }

    pub fn attempt(&self) -> Attempt {
        Attempt {
            athanor_id: self.athanor.clone(),
            execution_id: self.execution_id.clone(),
            attempt: self.attempt.clone(),
            fence: 2,
            generation: 7,
            service: self.service.clone(),
        }
    }

    pub fn keyed(&self) -> Keyed {
        Keyed {
            attempt: self.keys_attempt.clone().unwrap_or_else(|| self.attempt()),
            keys: Arc::new(AttemptKeys {
                call: key(&self.call_key),
                seal: key(&self.seal_key),
            }),
        }
    }

    /// The assignment token: its payload, and a MAC the runner does not
    /// verify (CYFR does, at attach).
    pub fn token(&self) -> String {
        let now = now_ms();
        let mut reagent =
            json!({"ref": self.reference, "digest": self.digest(), "declared_needs": []});
        if self.libraries > 0 {
            reagent["libraries"] = self.libraries.into();
        }
        let payload = json!({
            "v": 1, "generation": 7, "service": self.service, "boot": self.boot,
            "member": self.member,
            "issued_at": now, "claim_by": now + 30_000,
            "execution_id": self.execution_id, "attempt": self.attempt, "fence": 2,
            "root_execution_id": self.execution_id, "athanor_id": self.athanor,
            "actor": {"authenticated": true, "user_id": "usr_test"},
            "authority": self.authority,
            "reagent": reagent,
            "input_digest": Digest::of(&self.input).to_string(),
            "timeout_ms": self.timeout_ms, "deadline": now + self.timeout_ms + self.at_cards_ms,
            "lease_until": now + 180_000,
        });
        format!(
            "{}.{}",
            b64::encode_url(payload.to_string().as_bytes()),
            b64::encode_url(&[1u8; 32])
        )
    }

    pub fn assign(&self) -> Message {
        Message::Assign {
            assignment: Token::from_wire(self.token()),
            input: Zeroizing::new(self.input.clone()),
            keyed: self.keyed(),
        }
    }
}

/// A host call as the service end opened it.
#[derive(Debug, Clone)]
pub struct Call {
    pub op: String,
    /// Its arguments, without the recipient of a call that discloses
    /// something.
    pub args: Value,
    pub attempt: String,
    /// The call's signed header, as posted.
    pub header: String,
    /// The call's body as the runner wrote it, opened and not yet parsed:
    /// a test compares the bytes themselves, key order included.
    pub body: Vec<u8>,
    /// The public key a call that discloses something is to be answered to,
    /// which the test's Locus vouched for.
    pub recipient: Option<String>,
}

/// How the script answers a call.
pub enum Reply {
    /// `{"v": 5, "ok": value}`.
    Ok(Value),
    /// `{"v": 5, "error": name, ...fields}`.
    Error(&'static str, Value),
    /// This plain answer, sealed as given.
    Plain(Vec<u8>),
    /// A `host_answer` with no status: no answer reached the service.
    Dropped,
    /// No `host_answer` at all.
    Silent,
    /// The service's `close`, then its end of the stream closed.
    Close,
    /// This frame's JSON, as given, in place of an answer.
    Frame(Vec<u8>),
    /// This frame's JSON, as given, and then the service goes away: it
    /// reads nothing more, and its end of the stream closes.
    FrameThenGone(Vec<u8>),
    /// `{"v": 5, "ok": value}`, then the service's end of the stream closed.
    OkThenEnd(Value),
    /// `{"v": 5, "ok": value}` after this long, written from a thread of its
    /// own while the service reads on; its writing is logged, just before
    /// it is written, as a call of op `answered:<op>`.
    Later(Duration, Value),
    /// `{"v": 5, "ok": value}` once the condition holds, written from a
    /// thread of its own, and logged as `Later`'s is once it is written.
    When(Box<dyn Fn() -> bool + Send>, Value),
}

pub type Script = Box<dyn FnMut(&Call, &Job) -> Reply + Send>;

/// What the service end sends a fetch, in order, as its upstream answers.
pub enum Upstream {
    /// The first chunk: the answer's status and headers, and a body.
    Head(u16, Vec<(&'static str, String)>, Vec<u8>),
    /// The next bytes of the body.
    Chunk(Vec<u8>),
    /// One of an attached fetch's sealed answer frames, its kind byte and
    /// sealed value.
    Frame(Vec<u8>),
    /// CYFR's refusal of an attached fetch: its signed header and sealed
    /// answer.
    Refusal(String, Vec<u8>),
    /// The fetch's end, naming a code or none.
    End(Option<&'static str>),
    /// The service's `close`, then its end of the stream closed.
    Close,
    /// What came before written, then what follows written once the runner
    /// has granted this many bytes of the fetch back in all, as the
    /// service sends only what the runner's credit covers.
    AfterCredit(u64),
    /// What came before written, then this long before what follows.
    Pause(Duration),
    /// What came before written, and what follows this long after, whatever
    /// else the service end does meanwhile.
    Later(Duration),
}

/// How the service end answers each fetch the runner sends: the fetch's
/// frame, and what is sent back for it at once. A fetch given no `End`
/// stays open, its upstream slow.
pub type Fetches = Box<dyn FnMut(&Value, &Job) -> Vec<Upstream> + Send>;

/// A fetch script that answers nothing: every fetch stays open.
pub fn silent_fetches() -> Fetches {
    Box::new(|_fetch, _job| Vec::new())
}

/// The answers CYFR gives a job that runs and closes as asked.
pub fn standard(call: &Call, job: &Job) -> Reply {
    let of = job.of(&call.attempt);
    if call.op == "fail"
        && of.attempt != job.attempt
        && job
            .cancelled
            .lock()
            .expect("the cancelled")
            .contains(&of.execution_id)
    {
        // The cancel fenced the attempt: CYFR no longer takes its close.
        return Reply::Error("lost", json!({}));
    }
    match call.op.as_str() {
        "attach" => Reply::Ok(json!({})),
        "fetch_artifact" => Reply::Ok(Value::String(b64::encode(&job.of(&call.attempt).reagent))),
        "complete" => Reply::Ok(call.args["outcome"]["output"].clone()),
        "fail" if call.args["outcome"]["status"] == "refused" => {
            let reason = call.args["outcome"]["reason"]
                .as_str()
                .and_then(BoundaryRefusal::from_name)
                .expect("a boundary refusal");
            Reply::Ok(json!(reason.message()))
        }
        "fail" => Reply::Ok(call.args["outcome"]["error"].clone()),
        "renew" => Reply::Ok(json!({ call.attempt.clone(): {"lease_until": now_ms() + 180_000} })),
        "record_denial" => Reply::Ok(Value::Bool(true)),
        _ => Reply::Error("not_found", json!({})),
    }
}

/// A runner that has run the probe once and keeps its compile, so a run of
/// the probe assigned to it next spends its budget in the probe alone,
/// none of it fetching or compiling: the first job, whose family the next
/// joins (`assign_next`). Its relay answers every job's calls by `script`.
pub fn warmed(service: &mut Service, script: Script) -> Job {
    let first = Job::new(
        PROBE,
        &call("test:probe/api@0.1.0#echo", json!({"text": ""})),
    );
    service.assign(&first, script);
    assert_eq!(
        service.frame(Duration::from_secs(60)),
        json!({"v": 1, "type": "complete", "execution_id": first.execution_id, "clean": true})
    );
    first
}

/// Assign `next`, of `first`'s family, to the runner `first` ran on: the
/// probe's compile is kept, so its bytes are not fetched again.
pub fn assign_next(service: &mut Service, first: &Job, next: &Job) {
    first.family.lock().expect("the family").push(next.clone());
    service.send_line(&control::encode(&next.assign()).expect("an assign"));
}

/// SIGSYS: what the kernel ends a process with on a system call its filter
/// does not allow (`cyfr_runner::filter`, `SECCOMP_RET_KILL_PROCESS`).
pub const SIGSYS: i32 = 31;

/// What a runner's death by `signal` means, said so a test's failure names
/// it: SIGSYS is a system call outside the runner's filter.
pub fn died_of(signal: i32) -> String {
    match signal {
        SIGSYS => "the runner died of SIGSYS: it made a system call outside its filter \
                   (cyfr_runner::filter), a call its list lacks"
            .to_owned(),
        6 => "the runner died of SIGABRT: it aborted".to_owned(),
        9 => "the runner died of SIGKILL".to_owned(),
        other => format!("the runner died of signal {other}"),
    }
}

/// A runner under test and the service end it talks to. A test that fails
/// while its runner has died of a signal says which as the service is
/// dropped, wherever it failed (`died_of`).
pub struct Service {
    child: Mutex<Child>,
    stdin: Stdin,
    lines: mpsc::Receiver<String>,
    stderr: Arc<Mutex<Vec<u8>>>,
    stderr_reader: Option<std::thread::JoinHandle<()>>,
    dir: PathBuf,
    listener: Option<UnixListener>,
    pub calls: Arc<Mutex<Vec<Call>>>,
    /// Every frame the runner sent on its relay, in order.
    pub frames: Arc<Mutex<Vec<Value>>>,
    /// Whether the service's end of the relay has read its last frame.
    pub relay_ended: Arc<std::sync::atomic::AtomicBool>,
    /// Whether it vouches for the keys the runner asks it to.
    is_vouching: Arc<std::sync::atomic::AtomicBool>,
    socket: Option<UnixStream>,
}

/// What the service writes the runner's control channel on, none once it has
/// ended it.
type Stdin = Arc<Mutex<Option<Box<dyn std::io::Write + Send>>>>;

/// Where the runner's control channel is.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Control {
    /// Standard input and output (`RUNTIME_CONTROL_FD=0`).
    Stdio,
    /// Descriptor 3, a socket, as the keeper hands it: a shell moves the
    /// socket from its standard input there and runs the runner on it.
    Descriptor3,
}

impl Service {
    /// Start the binary with `variables` beside its identity and channels.
    pub fn start() -> Service {
        Service::start_with(&[])
    }

    pub fn start_with(variables: &[(&str, &str)]) -> Service {
        Service::start_on(Control::Stdio, variables)
    }

    /// Whether it vouches from here on for the keys the runner asks it to.
    pub fn vouches(&self, vouches: bool) {
        self.is_vouching.store(vouches, Ordering::Relaxed);
    }

    /// Start the binary held to the first `cpus` processors this test may
    /// use, as a runner's quota holds it.
    pub fn start_held(cpus: usize) -> Service {
        Service::start_held_on(Control::Stdio, &[], Some(cpus), false)
    }

    /// Start the binary with its standard error a pipe whose reading end
    /// is already closed, as a runner's is once its service has died:
    /// every write to it fails.
    pub fn start_with_stderr_closed() -> Service {
        Service::start_held_on(Control::Stdio, &[], None, true)
    }

    /// Start the binary on `control` with `variables`, held to as many
    /// processors as `CYFR_TEST_RUNNER_CPUS` names when it names any (the
    /// crate's check runs the posts suite so, at a runner's default of
    /// one).
    pub fn start_on(control: Control, variables: &[(&str, &str)]) -> Service {
        let held = std::env::var("CYFR_TEST_RUNNER_CPUS")
            .ok()
            .map(|cpus| cpus.parse().expect("CYFR_TEST_RUNNER_CPUS is a count"));
        Service::start_held_on(control, variables, held, false)
    }

    fn start_held_on(
        control: Control,
        variables: &[(&str, &str)],
        held: Option<usize>,
        stderr_closed: bool,
    ) -> Service {
        static NEXT: AtomicU64 = AtomicU64::new(1);
        let dir = std::env::temp_dir().join(format!(
            "cyfr-runner-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir_all(&dir).expect("a test folder");
        let socket = dir.join("relay.sock");
        let listener = UnixListener::bind(&socket).expect("the relay socket");
        // The binary `CYFR_TEST_RUNNER_BINARY` names when it names one, as
        // `tests/libc_imports.rs` reads it: suites.yml's runner job runs the
        // memory tests on the release binary too, the build that ships.
        let runner = std::env::var_os("CYFR_TEST_RUNNER_BINARY")
            .unwrap_or_else(|| env!("CARGO_BIN_EXE_cyfr-runner").into());
        // Held, the runner runs under `taskset` on the processors named.
        let program = |program: &std::ffi::OsStr| match held {
            Some(cpus) => {
                let mut command = Command::new("taskset");
                command.arg("-c").arg(allowed_cpus(cpus)).arg(program);
                command
            }
            None => Command::new(program),
        };
        let (mut command, ours) = match control {
            Control::Stdio => {
                let mut command = program(&runner);
                command.stdin(Stdio::piped()).stdout(Stdio::piped());
                (command, None)
            }
            Control::Descriptor3 => {
                let (ours, theirs) = UnixStream::pair().expect("a socket pair");
                let mut command = program("/bin/sh".as_ref());
                command
                    .arg("-c")
                    .arg(r#"exec "$0" 3<&0 0</dev/null"#)
                    .arg(&runner)
                    .stdin(Stdio::from(std::os::fd::OwnedFd::from(theirs)))
                    .stdout(Stdio::null());
                (command, Some(ours))
            }
        };
        command
            .env_clear()
            .env("RUNTIME_RUNNER_ID", RUNNER)
            .env("RUNTIME_SERVICE_ID", SERVICE)
            .env("RUNTIME_BOOT_ID", BOOT)
            .env("RUNTIME_RELAY_SOCKET", &socket);
        if stderr_closed {
            let (reader, writer) = std::io::pipe().expect("a pipe");
            drop(reader);
            command.stderr(Stdio::from(writer));
        } else {
            command.stderr(Stdio::piped());
        }
        if control == Control::Stdio {
            command.env("RUNTIME_CONTROL_FD", "0");
        }
        for (name, value) in variables {
            command.env(name, value);
        }
        let mut child = command.spawn().expect("the runner starts");
        let socket = ours
            .as_ref()
            .map(|ours| ours.try_clone().expect("the socket"));
        let (stdin, output): (
            Box<dyn std::io::Write + Send>,
            Box<dyn std::io::Read + Send>,
        ) = match ours {
            None => (
                Box::new(child.stdin.take().expect("its input")),
                Box::new(child.stdout.take().expect("its output")),
            ),
            Some(ours) => (
                Box::new(ours.try_clone().expect("the socket")),
                Box::new(ours),
            ),
        };
        let (send, lines) = mpsc::channel();
        let stdin: Stdin = Arc::new(Mutex::new(Some(stdin)));
        let answers = stdin.clone();
        let is_vouching = Arc::new(std::sync::atomic::AtomicBool::new(true));
        let vouching = is_vouching.clone();
        std::thread::spawn(move || {
            for line in BufReader::new(output).lines() {
                let Ok(line) = line else { return };
                // The one thing the runner asks here is answered as the runtime
                // role answers it, and no test is told: what comes of it is in
                // the calls (`Call::recipient`).
                if let Ok(Message::Recipient {
                    execution_id,
                    attempt,
                    public_key,
                }) = control::decode(line.as_bytes())
                {
                    if !vouching.load(Ordering::Relaxed) {
                        continue;
                    }
                    let signature = word(&attempt, &public_key);
                    let vouched = control::encode(&Message::Vouched {
                        execution_id,
                        attempt,
                        signature,
                    });
                    if let Some(stdin) = answers.lock().expect("the control channel").as_mut() {
                        let _ = stdin.write_all(&vouched.expect("a vouched frame"));
                        let _ = stdin.flush();
                    }
                    continue;
                }
                if send.send(line).is_err() {
                    return;
                }
            }
        });
        let stderr = Arc::new(Mutex::new(Vec::new()));
        let collected = stderr.clone();
        let stderr_reader = child.stderr.take().map(|mut errors| {
            std::thread::spawn(move || {
                let mut bytes = Vec::new();
                errors.read_to_end(&mut bytes).expect("read runner stderr");
                *collected.lock().expect("stderr") = bytes;
            })
        });
        Service {
            is_vouching,
            stdin,
            child: Mutex::new(child),
            lines,
            stderr,
            stderr_reader,
            dir,
            listener: Some(listener),
            calls: Arc::new(Mutex::new(Vec::new())),
            frames: Arc::new(Mutex::new(Vec::new())),
            relay_ended: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            socket,
        }
    }

    /// The runner's process id.
    pub fn pid(&self) -> u32 {
        self.child.lock().expect("the runner").id()
    }

    /// Send one control line, as given, answering whether it was written
    /// whole.
    pub fn try_send_line(&mut self, line: &[u8]) -> std::io::Result<()> {
        let mut stdin = self.stdin.lock().expect("the control channel");
        let stdin = stdin.as_mut().expect("the control channel is open");
        stdin.write_all(line)?;
        stdin.flush()
    }

    /// Send one control line, as given.
    pub fn send_line(&mut self, line: &[u8]) {
        self.try_send_line(line).expect("the runner reads");
    }

    /// Assign `job`, and answer its relay's calls by `script`.
    pub fn assign(&mut self, job: &Job, script: Script) {
        let line = control::encode(&job.assign()).expect("an assign frame");
        self.send_line(&line);
        self.serve(job.clone(), script);
    }

    /// Assign `job`, answer its relay's calls by `script` and its fetches
    /// by `fetches`.
    pub fn assign_fetching(&mut self, job: &Job, script: Script, fetches: Fetches) {
        let line = control::encode(&job.assign()).expect("an assign frame");
        self.send_line(&line);
        self.serve_fetching(job.clone(), script, fetches);
    }

    /// The frames of `kind` the runner sent on its relay so far.
    pub fn frames_of(&self, kind: &str) -> Vec<Value> {
        self.frames
            .lock()
            .expect("the frames")
            .iter()
            .filter(|frame| frame["kind"] == kind)
            .cloned()
            .collect()
    }

    /// Accept the relay and answer its calls by `script`, on a thread.
    pub fn serve(&mut self, job: Job, script: Script) {
        self.serve_fetching(job, script, silent_fetches());
    }

    /// Accept the relay and answer its calls by `script` and its fetches
    /// by `fetches`, on a thread.
    pub fn serve_fetching(&mut self, job: Job, script: Script, fetches: Fetches) {
        let listener = self.listener.take().expect("the relay is not yet served");
        let calls = self.calls.clone();
        let frames = self.frames.clone();
        let ended = self.relay_ended.clone();
        let relay_end = std::thread::Builder::new().stack_size(STACK_BYTES);
        let _ = relay_end.spawn(move || {
            listener
                .set_nonblocking(false)
                .expect("a blocking listener");
            if let Ok((stream, _)) = listener.accept() {
                relay_fetching(stream, job, script, fetches, calls, frames);
            }
            ended.store(true, Ordering::SeqCst);
        });
    }

    /// End the control channel, then wait up to `within` for the runner
    /// to exit, collecting its stderr.
    pub fn exit_after_close(&mut self, within: Duration) -> ExitStatus {
        self.close_control();
        self.exit(within)
    }

    /// End the control channel.
    pub fn close_control(&mut self) {
        *self.stdin.lock().expect("the control channel") = None;
        if let Some(socket) = &self.socket {
            let _ = socket.shutdown(std::net::Shutdown::Write);
        }
    }

    /// How the runner ended, when it has died of a signal: said in a test's
    /// failure (`died_of`).
    pub fn death(&self) -> Option<String> {
        let status = self.child.lock().ok()?.try_wait().ok()??;
        std::os::unix::process::ExitStatusExt::signal(&status).map(died_of)
    }

    /// The next control line the runner writes, read as JSON, within
    /// `within`.
    pub fn line(&self, within: Duration) -> Value {
        let line = self.lines.recv_timeout(within).unwrap_or_else(|_| {
            panic!(
                "no line within {within:?}{}; stderr: {}",
                self.death()
                    .map(|death| format!(": {death}"))
                    .unwrap_or_default(),
                self.errors()
            )
        });
        serde_json::from_str(&line).expect("a JSON line")
    }

    /// The next control line that is not an event.
    pub fn frame(&self, within: Duration) -> Value {
        let until = Instant::now() + within;
        loop {
            let line = self.line(until.saturating_duration_since(Instant::now()));
            if line["type"] != "event" {
                return line;
            }
        }
    }

    /// Every line until the runner's output ends.
    pub fn rest(&self, within: Duration) -> Vec<Value> {
        let until = Instant::now() + within;
        let mut lines = Vec::new();
        while let Ok(line) = self
            .lines
            .recv_timeout(until.saturating_duration_since(Instant::now()))
        {
            lines.push(serde_json::from_str(&line).expect("a JSON line"));
        }
        lines
    }

    /// Wait up to `within` for the runner to exit, then collect its stderr.
    pub fn exit(&mut self, within: Duration) -> ExitStatus {
        let until = Instant::now() + within;
        loop {
            let ended = self.child.lock().expect("the runner").try_wait();
            if let Some(status) = ended.expect("the runner's status") {
                self.finish_stderr().expect("collect runner stderr");
                // No test expects a runner's own filter to end it.
                assert_ne!(
                    std::os::unix::process::ExitStatusExt::signal(&status),
                    Some(SIGSYS),
                    "{}; stderr: {}",
                    died_of(SIGSYS),
                    self.errors()
                );
                return status;
            }
            assert!(
                Instant::now() < until,
                "the runner did not exit; stderr: {}",
                self.errors()
            );
            std::thread::sleep(Duration::from_millis(20)); // sleep-ok: polls a child's exit, bounded by `within`
        }
    }

    fn finish_stderr(&mut self) -> std::thread::Result<()> {
        self.stderr_reader
            .take()
            .map_or(Ok(()), std::thread::JoinHandle::join)
    }

    pub fn errors(&self) -> String {
        String::from_utf8_lossy(&self.stderr.lock().expect("stderr")).into_owned()
    }

    /// The ops of the calls sent so far, in order.
    pub fn ops(&self) -> Vec<String> {
        self.calls
            .lock()
            .expect("the calls")
            .iter()
            .map(|call| call.op.clone())
            .collect()
    }

    pub fn calls_of(&self, op: &str) -> Vec<Call> {
        self.calls
            .lock()
            .expect("the calls")
            .iter()
            .filter(|call| call.op == op)
            .cloned()
            .collect()
    }
}

impl Drop for Service {
    fn drop(&mut self) {
        // A test failing (an `eventually` that never held, a line or a log
        // line missing) as its runner lay dead names the death first.
        if std::thread::panicking()
            && let Some(death) = self.death()
        {
            let _ =
                std::io::Write::write_all(&mut std::io::stderr(), format!("{death}\n").as_bytes());
        }
        let child = self.child.get_mut().expect("the runner");
        let _ = child.kill();
        let _ = child.wait();
        let _ = self.finish_stderr();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

/// What the test's Locus says for `public_key`, the key of `attempt`: 64 bytes
/// that no other key or attempt has. No runner reads whose they are.
pub fn word(attempt: &str, public_key: &str) -> String {
    let half =
        |of: &str| *Digest::of(format!("{of}\n{attempt}\n{public_key}").as_bytes()).as_bytes();
    b64::encode_url(&[half("one"), half("other")].concat())
}

/// `args` without the recipient a call that discloses something names, and
/// that, which has the test's Locus's word.
pub fn without_recipient(attempt: &str, mut args: Value) -> (Value, Option<String>) {
    let Some(recipient) = args
        .as_object_mut()
        .and_then(|args| args.remove("recipient"))
    else {
        return (args, None);
    };
    let public_key = recipient["public_key"].as_str().expect("a key").to_owned();
    let expected = json!({"public_key": public_key, "signature": word(attempt, &public_key)});
    assert_eq!(recipient, expected, "a key with its own word");
    (args, Some(public_key))
}

/// `value` as the teller seals it for the runner whose key is `public_key`, as
/// the answer to the call `fields` names.
pub fn disclosed(public_key: &str, fields: &CallFields, value: &str) -> Value {
    use hpke::{Deserializable as _, Kem, OpModeS, Serializable as _};
    type P256 = hpke::kem::DhP256HkdfSha256;
    let point = b64::decode_url_carried(public_key).expect("base64url");
    let (enc, ciphertext) =
        hpke::single_shot_seal_with_rng::<hpke::aead::AesGcm256, hpke::kdf::HkdfSha256, P256>(
            &OpModeS::Base,
            &<P256 as Kem>::PublicKey::from_bytes(&point).expect("a point"),
            cyfr_runner::recipient::RUNNER.as_bytes(),
            value.as_bytes(),
            runner_context(fields).expect("a call's fields").as_bytes(),
            &mut hpke::rand_core::UnwrapErr(getrandom::SysRng),
        )
        .expect("sealed");
    json!({"enc": b64::encode_url(&enc.to_bytes()), "ciphertext": b64::encode_url(&ciphertext)})
}

/// CYFR's answer of `value` to `call`: a credential's as the teller sealed it.
fn ok(call: &Call, fields: &CallFields, value: Value) -> Vec<u8> {
    let value = match &call.recipient {
        Some(public_key) => disclosed(public_key, fields, value.as_str().expect("a text")),
        None => value,
    };
    json!({"v": 5, "ok": value}).to_string().into_bytes()
}

/// The stack of the service end's relay thread, which reads a request
/// body as CYFR does, at any depth.
const STACK_BYTES: usize = 64 * 1024 * 1024;

/// A request body as CYFR reads it: JSON nested to any depth.
pub fn deep(bytes: &[u8]) -> Value {
    use serde::Deserialize as _;
    let mut reader = serde_json::Deserializer::from_slice(bytes);
    reader.disable_recursion_limit();
    Value::deserialize(&mut reader).expect("a request body")
}

/// The service's end of the relay: each `host_call` opened, recorded and
/// answered by `script`, every fetch left open.
pub fn relay(stream: UnixStream, job: Job, script: Script, calls: Arc<Mutex<Vec<Call>>>) {
    relay_fetching(
        stream,
        job,
        script,
        silent_fetches(),
        calls,
        Arc::new(Mutex::new(Vec::new())),
    );
}

/// The service's end of the relay: every frame recorded, each `host_call`
/// opened, recorded and answered by `script`, and each `fetch` answered by
/// `fetches`.
pub fn relay_fetching(
    mut stream: UnixStream,
    job: Job,
    mut script: Script,
    mut fetches: Fetches,
    calls: Arc<Mutex<Vec<Call>>>,
    frames: Arc<Mutex<Vec<Value>>>,
) {
    // What the service writes, and the seq of its next frame, shared with
    // the threads that answer later.
    let out = Arc::new(Mutex::new((stream.try_clone().expect("the stream"), 0u64)));
    let mut bodies: BTreeMap<u64, (Value, Vec<u8>)> = BTreeMap::new();
    loop {
        let mut length = [0u8; 4];
        if stream.read_exact(&mut length).is_err() {
            return;
        }
        let mut frame = vec![0u8; u32::from_be_bytes(length) as usize];
        if stream.read_exact(&mut frame).is_err() {
            return;
        }
        let mut frame: Value = serde_json::from_slice(&frame).expect("a relay frame");
        // A fetch's body comes in pieces, each asked for: the fetch is recorded, and
        // answered, once it is whole.
        let re = frame["re"].as_u64();
        if frame["kind"] == "fetch_body"
            && let Some((mut fetch, mut body)) = re.and_then(|re| bodies.remove(&re))
        {
            body.extend(piece_of(&frame));
            fetch["left"] = frame["left"].take();
            fetch["body"] = json!(b64::encode(&body));
            frame = fetch;
        }
        if frame["kind"] == "fetch" && frame["left"].as_u64().is_some_and(|left| left > 0) {
            let re = frame["seq"].as_u64().expect("a seq");
            let mut writing = out.lock().expect("the writer");
            let more = json!({"v": VERSION, "attempt": frame["attempt"], "seq": writing.1,
                              "kind": "fetch_more", "re": re});
            writing.1 += 1;
            if write_frame(&mut writing.0, &more).is_err() {
                return;
            }
            let body = piece_of(&frame);
            bodies.insert(re, (frame, body));
            continue;
        }
        frames.lock().expect("the frames").push(frame.clone());
        if frame["kind"] == "fetch" {
            let re = frame["seq"].as_u64().expect("a seq");
            let attempt = frame["attempt"].as_str().expect("an attempt").to_owned();
            if !answer_fetch(&out, &frames, &attempt, re, fetches(&frame, &job)) {
                return;
            }
            continue;
        }
        if frame["kind"] != "host_call" {
            continue;
        }
        let header = frame["header"].as_str().expect("a header");
        let fields = call_fields(header);
        let keyed = job.of(&fields.attempt.attempt).keyed();
        // As CYFR's listener does: a header that is not its attempt's own
        // call key's is refused, unopened.
        if CallFields::verify_under(&keyed.keys.call, header, now_ms()).is_err() {
            calls.lock().expect("the calls").push(Call {
                op: "bad_mac".to_owned(),
                args: Value::Null,
                attempt: fields.attempt.attempt.clone(),
                header: header.to_owned(),
                body: Vec::new(),
                recipient: None,
            });
            let re = frame["seq"].as_u64().expect("a seq");
            let mut writing = out.lock().expect("the writer");
            let attempt = &fields.attempt.attempt;
            let refused = b"{\"v\":5,\"error\":\"bad_mac\"}";
            if write_answer(&mut writing, attempt, re, Some(401), refused).is_err() {
                return;
            }
            continue;
        }
        let sealed = piece_of(&frame);
        let plain = opened(&keyed, &fields, &sealed);
        let request = deep(&plain);
        let attempt = frame["attempt"].as_str().expect("an attempt").to_owned();
        let (args, recipient) = without_recipient(&attempt, request["args"].clone());
        let call = Call {
            op: request["op"].as_str().expect("an op").to_owned(),
            args,
            attempt,
            header: header.to_owned(),
            body: plain.to_vec(),
            recipient,
        };
        calls.lock().expect("the calls").push(call.clone());
        let re = frame["seq"].as_u64().expect("a seq");
        let (status, body) = match script(&call, &job) {
            Reply::Silent => continue,
            Reply::When(holds, value) => {
                let body = as_cyfr(&keyed, &call, &fields, value);
                let (out, calls, call) = (out.clone(), calls.clone(), call.clone());
                std::thread::spawn(move || {
                    eventually(holds);
                    let mut writing = out.lock().expect("the writer");
                    let _ = write_answer(&mut writing, &call.attempt, re, Some(200), &body);
                    // Logged once it is written: a test can wait for what
                    // the runner has been sent.
                    calls.lock().expect("the calls").push(Call {
                        op: format!("answered:{}", call.op),
                        ..call
                    });
                });
                continue;
            }
            Reply::Later(after, value) => {
                let body = as_cyfr(&keyed, &call, &fields, value);
                let (out, calls, call) = (out.clone(), calls.clone(), call.clone());
                std::thread::spawn(move || {
                    std::thread::sleep(after); // sleep-ok: CYFR's answer comes this much later, as the test scripts it
                    let mut writing = out.lock().expect("the writer");
                    let attempt = call.attempt.clone();
                    // Logged before it is written: the runner's next call
                    // can arrive before this thread runs again.
                    calls.lock().expect("the calls").push(Call {
                        op: format!("answered:{}", call.op),
                        ..call
                    });
                    let _ = write_answer(&mut writing, &attempt, re, Some(200), &body);
                });
                continue;
            }
            Reply::Close => {
                let mut writing = out.lock().expect("the writer");
                let close = json!({"v": VERSION, "attempt": call.attempt, "seq": writing.1, "kind": "close",
                                   "reason": "malformed"});
                let _ = write_frame(&mut writing.0, &close);
                return;
            }
            Reply::Frame(json) => {
                let mut writing = out.lock().expect("the writer");
                let _ = write_raw(&mut writing.0, &json);
                continue;
            }
            Reply::FrameThenGone(json) => {
                let mut writing = out.lock().expect("the writer");
                let _ = write_raw(&mut writing.0, &json);
                return;
            }
            Reply::Dropped => (None, Vec::new()),
            Reply::OkThenEnd(value) => {
                let body = as_cyfr(&keyed, &call, &fields, value);
                let mut writing = out.lock().expect("the writer");
                let _ = write_answer(&mut writing, &call.attempt, re, Some(200), &body);
                return;
            }
            Reply::Ok(value) => (Some(200), as_cyfr(&keyed, &call, &fields, value)),
            Reply::Error(name, extra) => {
                let mut answer = json!({"v": 5, "error": name});
                if let Value::Object(extra) = extra {
                    answer.as_object_mut().expect("an object").extend(extra);
                }
                (
                    Some(200),
                    seal(&keyed, &fields, answer.to_string().into_bytes()),
                )
            }
            Reply::Plain(plain) => (Some(200), seal(&keyed, &fields, plain)),
        };
        let mut writing = out.lock().expect("the writer");
        if write_answer(&mut writing, &call.attempt, re, status, &body).is_err() {
            return;
        }
    }
}

/// The bytes of `frame`'s body.
fn piece_of(frame: &Value) -> Vec<u8> {
    b64::decode_carried(frame["body"].as_str().expect("a body")).expect("base64")
}

/// Write an answer to the call `re` as the service hands one on, in pieces; with no
/// status, that none arrived.
fn write_answer(
    writing: &mut (UnixStream, u64),
    attempt: &str,
    re: u64,
    mut status: Option<u16>,
    mut body: &[u8],
) -> std::io::Result<()> {
    loop {
        let (piece, rest) = body.split_at(body.len().min(MAX_PIECE_BYTES));
        let frame = json!({"v": VERSION, "attempt": attempt, "seq": writing.1,
            "kind": "host_answer", "re": re, "status": status.take(), "left": rest.len(),
            "body": b64::encode(piece)});
        writing.1 += 1;
        write_frame(&mut writing.0, &frame)?;
        body = rest;
        if body.is_empty() {
            return Ok(());
        }
    }
}

/// What the service end writes, and the seq of its next frame.
type Out = Arc<Mutex<(UnixStream, u64)>>;

/// Write `upstream` for the fetch `re` of `attempt`: its frames in one write,
/// so its runner reads them together, up to an `AfterCredit` the runner has
/// not yet granted or a `Later`, whose rest a thread of its own writes then.
/// False once the service's end closed or its write failed.
fn answer_fetch(
    out: &Out,
    frames: &Arc<Mutex<Vec<Value>>>,
    attempt: &str,
    re: u64,
    upstream: Vec<Upstream>,
) -> bool {
    let mut written = Vec::new();
    let mut writing = out.lock().expect("the writer");
    let mut upstream = upstream.into_iter();
    while let Some(next) = upstream.next() {
        let members = match next {
            Upstream::Pause(pause) => {
                if writing.0.write_all(&written).is_err() {
                    return false;
                }
                written.clear();
                std::thread::sleep(pause); // sleep-ok: the upstream's pause, as the test scripts it
                continue;
            }
            Upstream::Later(wait) => {
                if writing.0.write_all(&written).is_err() {
                    return false;
                }
                let rest: Vec<Upstream> = upstream.by_ref().collect();
                let (out, frames, attempt) = (out.clone(), frames.clone(), attempt.to_owned());
                std::thread::spawn(move || {
                    std::thread::sleep(wait); // sleep-ok: how long the test has the fetch open
                    answer_fetch(&out, &frames, &attempt, re, rest);
                });
                return true;
            }
            Upstream::AfterCredit(bytes) => {
                if granted(frames, re) >= bytes {
                    continue;
                }
                if writing.0.write_all(&written).is_err() {
                    return false;
                }
                let rest: Vec<Upstream> = upstream.by_ref().collect();
                let (out, frames, attempt) = (out.clone(), frames.clone(), attempt.to_owned());
                std::thread::spawn(move || {
                    eventually(|| granted(&frames, re) >= bytes);
                    answer_fetch(&out, &frames, &attempt, re, rest);
                });
                return true;
            }
            Upstream::Head(status, headers, body) => vec![json!({"kind": "fetch_chunk",
                "status": status,
                "headers": headers.iter().map(|(name, value)| json!([name, value]))
                                  .collect::<Vec<_>>(),
                "body": b64::encode(&body)})],
            Upstream::Chunk(body) => vec![json!({"kind": "fetch_chunk", "status": null,
                "headers": null, "body": b64::encode(&body)})],
            Upstream::Frame(frame) => halves(&frame)
                .map(|(piece, left)| {
                    json!({"kind": "attached_frame", "left": left, "frame": b64::encode(piece)})
                })
                .collect(),
            Upstream::Refusal(header, body) => {
                let mut header = Some(header);
                halves(&body)
                    .map(|(piece, left)| {
                        json!({"kind": "attached_refusal", "header": header.take(), "left": left,
                            "body": b64::encode(piece)})
                    })
                    .collect()
            }
            Upstream::End(error) => vec![json!({"kind": "fetch_end", "error": error})],
            Upstream::Close => vec![json!({"kind": "close", "reason": "malformed"})],
        };
        for members in members {
            let closing = members["kind"] == "close";
            let mut sent = json!({"v": VERSION, "attempt": attempt, "seq": writing.1, "re": re});
            sent.as_object_mut()
                .expect("an object")
                .extend(members.as_object().expect("an object").clone());
            writing.1 += 1;
            let json = sent.to_string();
            let length = u32::try_from(json.len()).expect("a frame under 4 GiB");
            written.extend_from_slice(&length.to_be_bytes());
            written.extend_from_slice(json.as_bytes());
            if closing {
                let _ = writing.0.write_all(&written);
                return false;
            }
        }
    }
    writing.0.write_all(&written).is_ok()
}

/// `bytes` in the pieces a service may hand them on in, each with how many come
/// after it: two of them, or the one there is.
fn halves(bytes: &[u8]) -> impl Iterator<Item = (&[u8], usize)> {
    let (first, second) = bytes.split_at(bytes.len().div_ceil(2));
    [(first, second.len()), (second, 0)]
        .into_iter()
        .filter(|(piece, _)| !piece.is_empty())
}

/// The bytes the runner has granted back for the fetch `re` so far.
pub fn granted(frames: &Arc<Mutex<Vec<Value>>>, re: u64) -> u64 {
    frames
        .lock()
        .expect("the frames")
        .iter()
        .filter(|frame| frame["kind"] == "credit" && frame["re"] == re)
        .map(|frame| frame["bytes"].as_u64().expect("bytes"))
        .sum()
}

/// Wait until `holds` holds, within a minute: what it looks for is the
/// runner's, reached on its own time.
pub fn eventually(mut holds: impl FnMut() -> bool) {
    let until = Instant::now() + Duration::from_secs(60);
    while !holds() {
        assert!(
            Instant::now() < until,
            "the condition did not hold within a minute"
        );
        std::thread::sleep(Duration::from_millis(20)); // sleep-ok: polls a condition the runner reaches, bounded by a minute
    }
}

/// A pin CYFR answers for `host` on `scheme`'s default port, under the
/// number 1: the runner reads a pin's number and does not compare it.
pub fn pin(id: &str, scheme: &str, host: &str) -> Reply {
    let port = if scheme == "https" { 443 } else { 80 };
    Reply::Ok(
        json!({"id": id, "ip": "203.0.113.10", "family": 4, "scheme": scheme,
                     "port": port, "host": host, "expires_at": now_ms() + 30_000,
                     "ask_no": 1}),
    )
}

/// One frame of an attached request's answer as CYFR seals it: its kind
/// byte and its value sealed for `call_id` at `seq` under the attempt's
/// seal key (`prima::locus::host_api::Frame::seal`).
pub fn seal_frame(job: &Job, call_id: &str, seq: u64, kind: &str, plain: &[u8]) -> Vec<u8> {
    let fields = [Field::Text(call_id), Field::Integer(seq), Field::Text(kind)];
    let label = "cyfr-locus/v1/runtime/frame-answer";
    let sealed = prima::seal::seal(&key(&job.seal_key), label, &fields, plain, &random_iv())
        .expect("a frame seals");
    let byte = match kind {
        "head" => b'h',
        "chunk" => b'c',
        "end" => b'e',
        _error => b'x',
    };
    let mut frame = vec![byte];
    frame.extend_from_slice(sealed.as_bytes());
    frame
}

/// CYFR's refusal of the attached fetch `call_id` as its listener answers
/// it: the posted call's header, signed under the attempt's call key, and
/// the guest error naming the call id, sealed as that call's answer.
pub fn attached_refusal(job: &Job, call_id: &str, kind: &str, message: &str) -> Upstream {
    refusal_as(job, call_id, kind, message, &Signed::default())
}

/// How a scripted refusal's header is signed: its age, the key it is
/// signed under, and the attempt it names.
#[derive(Default)]
pub struct Signed {
    pub age_ms: u64,
    pub call_key: Option<[u8; 32]>,
    pub attempt: Option<Attempt>,
}

/// An attached refusal as `attached_refusal` writes one, signed as `signed`
/// says.
pub fn refusal_as(
    job: &Job,
    call_id: &str,
    kind: &str,
    message: &str,
    signed: &Signed,
) -> Upstream {
    let answer = json!({"v": 5, "error": "guest_error", "type": kind, "message": message,
                        "call_id": call_id});
    answered_refusal(job, &answer, signed)
}

/// CYFR's refusal of an attached fetch whose sealed answer is `answer`, as
/// given, its header signed as `signed` says.
pub fn answered_refusal(job: &Job, answer: &Value, signed: &Signed) -> Upstream {
    let fields = CallFields {
        attempt: signed.attempt.clone().unwrap_or_else(|| job.attempt()),
        boot: BOOT.to_owned(),
        runner: RUNNER.to_owned(),
        member: MEMBER.to_owned(),
        ts: now_ms() - signed.age_ms,
        nonce: "n_attached_refusal".to_owned(),
    };
    let posted = b"the posted body";
    let call = key(&signed.call_key.unwrap_or(job.call_key));
    let header = fields.sign(&call, posted).expect("a header");
    let body = seal(&job.keyed(), &fields, answer.to_string().into_bytes());
    Upstream::Refusal(header, body)
}

/// `keyed` sealed under `seal_key` for the runner of its attempt.
pub fn sealed_attempt_keys(seal_key: &[u8; 32], keyed: &Keyed) -> String {
    let Keyed { attempt, keys } = keyed;
    seal_attempt_keys(&key(seal_key), attempt, keys, &random_iv()).expect("the keys seal")
}

fn random_iv() -> [u8; 12] {
    let random = "the operating system's random source answers";
    let [a, b, c, d, e, f, g, h] = getrandom::u64().expect(random).to_le_bytes();
    let [i, j, k, l] = getrandom::u32().expect(random).to_le_bytes();
    [a, b, c, d, e, f, g, h, i, j, k, l]
}

/// `plain` as the answer to the call `fields` names, under an IV of its own.
pub fn seal(keyed: &Keyed, fields: &CallFields, plain: Vec<u8>) -> Vec<u8> {
    fields
        .seal(&keyed.keys.seal, Half::Answer, &plain, &random_iv())
        .expect("an answer seals")
        .into_bytes()
}

/// CYFR's answer of `value` to `call`, sealed: of a child that `value` admits
/// (`Job::admitted`), what admits it sealed apart, before the rest.
fn as_cyfr(keyed: &Keyed, call: &Call, fields: &CallFields, mut value: Value) -> Vec<u8> {
    let mut admits = serde_json::Map::new();
    if call.op == "admit_child"
        && let Some(value) = value.as_object_mut()
    {
        for name in ["assignment", "attempt_keys"] {
            admits.extend(value.remove_entry(name));
        }
    }
    if admits.is_empty() {
        return seal(keyed, fields, ok(call, fields, value));
    }
    let plain = json!({"v": 5, "ok": admits}).to_string().into_bytes();
    let sealed = fields
        .seal(&keyed.keys.seal, Half::Admits, &plain, &random_iv())
        .expect("what admits a child seals");
    let answer = seal(keyed, fields, ok(call, fields, value));
    let answer = String::from_utf8(answer).expect("base64url");
    prima::locus::host_api::admission(&sealed, &answer).into_bytes()
}

/// What `sealed` holds as the body of the call `fields` names.
fn opened(keyed: &Keyed, fields: &CallFields, sealed: &[u8]) -> Zeroizing<Vec<u8>> {
    let sealed = std::str::from_utf8(sealed).expect("base64url");
    fields
        .open(&keyed.keys.seal, Half::Body, sealed)
        .expect("a body sealed under the attempt's key")
}

pub fn write_frame(stream: &mut UnixStream, frame: &Value) -> std::io::Result<()> {
    write_raw(stream, frame.to_string().as_bytes())
}

pub fn write_raw(stream: &mut UnixStream, json: &[u8]) -> std::io::Result<()> {
    let length = u32::try_from(json.len()).expect("a frame under 4 GiB");
    stream.write_all(&length.to_be_bytes())?;
    stream.write_all(json)
}

/// The fields a host call's header names.
pub fn call_fields(header: &str) -> CallFields {
    let get = |name: &str| {
        header
            .split(' ')
            .find_map(|token| token.strip_prefix(&format!("{name}=")))
            .unwrap_or_else(|| panic!("the header names no {name}"))
            .to_owned()
    };
    CallFields {
        attempt: Attempt {
            athanor_id: get("athanor_id"),
            execution_id: get("execution_id"),
            attempt: get("attempt"),
            fence: get("fence").parse().expect("a fence"),
            generation: get("generation").parse().expect("a generation"),
            service: get("service"),
        },
        boot: get("boot"),
        runner: get("runner"),
        member: get("member"),
        ts: get("ts").parse().expect("a ts"),
        nonce: get("nonce"),
    }
}

/// A path within the test's folder.
pub fn within(dir: &Path, name: &str) -> PathBuf {
    dir.join(name)
}

/// A poster that answers in process, as a script says: the service end
/// without a relay, for what the attempt's host calls make of answers.
pub struct Scripted {
    pub job: Job,
    pub script: Script,
    pub calls: Vec<Call>,
}

impl Post for Scripted {
    async fn place(&mut self, _op: Callback) -> Option<Place> {
        Some(Place::default())
    }

    fn post(
        &mut self,
        _op: Callback,
        header: String,
        body: Vec<u8>,
        _place: Place,
    ) -> impl std::future::Future<Output = Option<Reached>> {
        let keyed = self.job.keyed();
        let fields = call_fields(&header);
        let plain = opened(&keyed, &fields, &body);
        let request = deep(&plain);
        let attempt = fields.attempt.attempt.clone();
        let (args, recipient) = without_recipient(&attempt, request["args"].clone());
        let call = Call {
            op: request["op"].as_str().expect("an op").to_owned(),
            args,
            attempt,
            header: header.clone(),
            body: plain.to_vec(),
            recipient,
        };
        self.calls.push(call.clone());
        let reached = match (self.script)(&call, &self.job) {
            Reply::Ok(value) => Some(as_cyfr(&keyed, &call, &fields, value)),
            Reply::Error(name, extra) => {
                let mut answer = json!({"v": 5, "error": name});
                if let Value::Object(extra) = extra {
                    answer.as_object_mut().expect("an object").extend(extra);
                }
                Some(seal(&keyed, &fields, answer.to_string().into_bytes()))
            }
            Reply::Plain(plain) => Some(seal(&keyed, &fields, plain)),
            _ => None,
        };
        std::future::ready(reached.map(|body| Reached { status: 200, body }))
    }
}

/// The caller presenting `job`'s attempt.
pub fn caller(job: &Job) -> Caller {
    Caller {
        keyed: job.keyed(),
        boot: BOOT.to_owned(),
        runner: RUNNER.to_owned(),
        member: MEMBER.to_owned(),
        recipient: cyfr_runner::recipient::Recipient::default(),
    }
}

/// `depth` nested arrays around nothing.
pub fn nested(depth: usize) -> String {
    format!("{}{}", "[".repeat(depth), "]".repeat(depth))
}

/// Run `test` on a thread of `STACK_BYTES`: a test that holds a document
/// nested as deep as the runner reads one, as CYFR's reader does.
pub fn deep_stack(test: fn()) {
    std::thread::Builder::new()
        .stack_size(STACK_BYTES)
        .spawn(test)
        .expect("a test thread")
        .join()
        .expect("the test passes");
}

/// The runner's resident memory, in KiB.
pub fn resident_kib(pid: u32) -> u64 {
    std::fs::read_to_string(format!("/proc/{pid}/status"))
        .unwrap_or_default()
        .lines()
        .find_map(|line| line.strip_prefix("VmRSS:"))
        .and_then(|rest| rest.split_whitespace().next())
        .and_then(|kib| kib.parse().ok())
        .unwrap_or(0)
}

/// How many times each needle is in the writable memory of process `pid`
/// (its heap, stacks and anonymous maps, its own binary's data included).
///
/// A page the kernel refuses to read is stepped over and the rest of its
/// region read: a thread's stack may hold its guard page inside its own
/// writable mapping (glibc 2.42 and later), and adjacent stacks share one
/// mapping, so a region read only up to its first refusal would leave whole
/// stacks unread. Only a single page may be refused, a guard; a longer run
/// fails the scan, naming its region. A region the process unmapped since
/// its maps were read (a thread's ending) is refused whole and is gone from
/// its maps: it is left, counted apart. The counts go to standard error
/// uncaptured, with glibc's version.
///
/// The scan holds itself to the stacks: the page of each of the process's
/// threads' stack pointers, as a thread waiting in a call shows it, must be
/// among the pages it read (a thread that ended meanwhile aside), and at
/// least one thread must show one.
pub fn scan(pid: u32, needles: &[&[u8]]) -> Vec<usize> {
    use std::os::unix::fs::FileExt as _;
    #[expect(unsafe_code, reason = "a constant of the system")]
    // SAFETY: sysconf reads a constant of the system.
    let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
    let page = usize::try_from(page).expect("the page size");
    // A waiting thread's `syscall` line ends with its stack pointer and its
    // program counter; a running thread's reads `running`.
    let mut stacks: Vec<(u64, bool)> = std::fs::read_dir(format!("/proc/{pid}/task"))
        .expect("the threads")
        .filter_map(|task| {
            let line = std::fs::read_to_string(task.ok()?.path().join("syscall")).ok()?;
            let fields: Vec<&str> = line.split_whitespace().collect();
            let sp = fields.len().checked_sub(2).and_then(|at| fields.get(at))?;
            Some((u64::from_str_radix(sp.strip_prefix("0x")?, 16).ok()?, false))
        })
        .collect();
    let maps = std::fs::read_to_string(format!("/proc/{pid}/maps")).expect("the maps");
    let memory = std::fs::File::open(format!("/proc/{pid}/mem")).expect("the memory");
    let mut found = vec![0; needles.len()];
    // One pass over each region for every needle: a needle is compared
    // only where the region's next two bytes are its first two.
    let mut by_head = vec![Vec::new(); 1 << 16];
    for (index, needle) in needles.iter().enumerate() {
        assert!(needle.len() >= 2, "a needle of two bytes or more");
        by_head[usize::from(u16::from_le_bytes([needle[0], needle[1]]))].push(index);
    }
    let (mut regions, mut guards, mut gone) = (0, 0, 0);
    for line in maps.lines() {
        let mut parts = line.split_whitespace();
        let (Some(range), Some(perms)) = (parts.next(), parts.next()) else {
            continue;
        };
        if !perms.starts_with("rw") || line.contains("[vvar") || line.contains("[vsys") {
            continue;
        }
        let (start, end) = range.split_once('-').expect("a range");
        let start = u64::from_str_radix(start, 16).expect("hex");
        let end = u64::from_str_radix(end, 16).expect("hex");
        let mut region = vec![0u8; usize::try_from(end - start).expect("a size")];
        let (mut read, mut refused) = (0, 0);
        let (mut spans, mut ended) = (Vec::new(), false);
        while read < region.len() {
            let at = start + u64::try_from(read).expect("an offset");
            match memory.read_at(&mut region[read..], at) {
                Ok(n) if n > 0 => {
                    spans.push(read..read + n);
                    read += n;
                    refused = 0;
                }
                // The page at `read` cannot be read: it stays zeroes.
                _ => {
                    let maps =
                        std::fs::read_to_string(format!("/proc/{pid}/maps")).expect("the maps");
                    if !maps.lines().any(|now| now.starts_with(range)) {
                        gone += 1;
                        ended = true;
                        break;
                    }
                    refused += 1;
                    assert!(
                        refused == 1,
                        "the scan could not read {refused} pages at {at:#x} of {line}"
                    );
                    guards += 1;
                    read = (read + page).min(region.len());
                }
            }
        }
        regions += 1;
        // A stack whose thread ended since its line was read is left.
        stacks.retain_mut(|(sp, seen)| {
            if (start..end).contains(sp) {
                let at = usize::try_from(*sp - start).expect("an offset");
                *seen = spans.iter().any(|span| span.contains(&at));
                return !ended;
            }
            true
        });
        for (at, head) in region.windows(2).enumerate() {
            for &index in &by_head[usize::from(u16::from_le_bytes([head[0], head[1]]))] {
                if region[at..].starts_with(needles[index]) {
                    found[index] += 1;
                }
            }
        }
    }
    #[expect(unsafe_code, reason = "glibc says its version so")]
    // SAFETY: glibc's version, a static string it owns.
    let glibc = unsafe { std::ffi::CStr::from_ptr(libc::gnu_get_libc_version()) };
    let _ = writeln!(
        std::io::stderr(),
        "scan of {pid}: {regions} regions read, {guards} guard pages stepped over, {gone} regions \
         unmapped meanwhile (glibc {})",
        glibc.to_string_lossy()
    );
    assert!(
        !stacks.is_empty() && stacks.iter().all(|(_, seen)| *seen),
        "the scan read each waiting thread's stack: {stacks:x?}"
    );
    found
}

/// `key` as HMAC pads it for its inner and for its outer hash: whoever finds
/// either has the key.
pub fn padded(key: &[u8; 32]) -> [[u8; 32]; 2] {
    [0x36, 0x5c].map(|pad| key.map(|byte| byte ^ pad))
}

/// The AES-256 key schedule of `key` as the cipher holds it: its 15
/// encryption round keys, then the 13 decryption round keys between the
/// first and the last (InvMixColumns of each). Two consecutive round keys
/// give the key back, so a scan for a key looks for each.
pub fn round_keys(key: &[u8; 32]) -> Vec<[u8; 16]> {
    // GF(2^8)'s product, AES's polynomial.
    let mul = |mut a: u8, mut b: u8| {
        let mut product = 0;
        while b != 0 {
            if b & 1 != 0 {
                product ^= a;
            }
            a = (a << 1) ^ if a & 0x80 != 0 { 0x1b } else { 0 };
            b >>= 1;
        }
        product
    };
    // The S-box: each byte's inverse, then the affine map.
    let sbox = |x: u8| {
        let inverse = (1..=255).find(|&y| mul(x, y) == 1).unwrap_or(0);
        inverse
            ^ inverse.rotate_left(1)
            ^ inverse.rotate_left(2)
            ^ inverse.rotate_left(3)
            ^ inverse.rotate_left(4)
            ^ 0x63
    };
    let mut words: Vec<[u8; 4]> = key
        .chunks(4)
        .map(|word| word.try_into().expect("a word"))
        .collect();
    let mut rcon = 1;
    for i in 8..60 {
        let mut word = words[i - 1];
        if i % 8 == 0 {
            word = [
                sbox(word[1]) ^ rcon,
                sbox(word[2]),
                sbox(word[3]),
                sbox(word[0]),
            ];
            rcon = mul(rcon, 2);
        } else if i % 8 == 4 {
            word = word.map(sbox);
        }
        let back = words[i - 8];
        words.push(std::array::from_fn(|j| back[j] ^ word[j]));
    }
    let encrypting: Vec<[u8; 16]> = words
        .chunks(4)
        .map(|round| std::array::from_fn(|j| round[j / 4][j % 4]))
        .collect();
    let inverse_mix = |round: &[u8; 16]| -> [u8; 16] {
        std::array::from_fn(|j| {
            let column = &round[j / 4 * 4..j / 4 * 4 + 4];
            (0..4)
                .map(|k| mul(column[k], [14, 11, 13, 9][(4 + k - j % 4) % 4]))
                .fold(0, |sum, term| sum ^ term)
        })
    };
    let decrypting = encrypting[1..14].iter().map(inverse_mix);
    encrypting.iter().copied().chain(decrypting).collect()
}
