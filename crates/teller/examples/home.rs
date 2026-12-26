// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The home's end of `cyfr-teller/v1`, for `tests/custody-proof`: a
//! stand-in for `cyfrd` that keeps in memory all it was ever told.
//!
//! `home <socket>` reads one JSON line for each job, `{"job": …, "body":
//! "…"}`, does it over a connection of its own and writes one line back
//! (the body is a request's, what is to be masked or what was signed, and
//! a socket is asked for its message as soon as it is open):
//! the answer, the body behind it, how it ended and how many microseconds
//! it took. It stays until its input ends.
#![forbid(unsafe_code)]

use std::io::{self, BufRead as _, Read as _, Write as _};
use std::os::unix::net::UnixStream;
use std::time::{Duration, Instant};

use prima::teller::{
    Answer, Control, End, Exchange, FRAME_HEAD_BYTES, Flow, Frame, FrameKind, Job, MAX_FRAME_BYTES,
    Owed,
};
use serde::Deserialize;
use serde_json::{Value, json};

/// How long a teller that is being started again is waited for.
const RETRY_FOR: Duration = Duration::from_secs(5);

#[derive(Deserialize)]
struct Asked {
    job: Job,
    #[serde(default)]
    body: String,
}

struct Wire {
    stream: UnixStream,
    exchange: Exchange,
}

impl Wire {
    fn say(&mut self, frame: impl Into<Frame>) -> io::Result<()> {
        let frame = frame.into();
        self.exchange
            .pass(End::Home, &frame)
            .map_err(io::Error::other)?;
        self.stream
            .write_all(&frame.write().map_err(io::Error::other)?)
    }

    fn hear(&mut self) -> io::Result<Frame> {
        let mut head = [0; FRAME_HEAD_BYTES];
        self.stream.read_exact(&mut head)?;
        let (kind, length) = FrameKind::read(head).map_err(io::Error::other)?;
        let mut payload = vec![0; length];
        self.stream.read_exact(&mut payload)?;
        let frame = Frame::read(kind, payload).map_err(io::Error::other)?;
        self.exchange
            .pass(End::Teller, &frame)
            .map_err(io::Error::other)?;
        Ok(frame)
    }
}

fn connect(socket: &str) -> io::Result<UnixStream> {
    let began = Instant::now();
    loop {
        match UnixStream::connect(socket) {
            Err(why)
                if began.elapsed() < RETRY_FOR
                    && matches!(
                        why.kind(),
                        io::ErrorKind::NotFound | io::ErrorKind::ConnectionRefused
                    ) =>
            {
                std::thread::sleep(Duration::from_millis(1));
            }
            done => return done,
        }
    }
}

fn say_body(wire: &mut Wire, body: &str) -> io::Result<()> {
    for piece in body.as_bytes().chunks(MAX_FRAME_BYTES) {
        wire.say(Frame::Data(piece.to_vec()))?;
    }
    wire.say(Flow::End)
}

/// One job, its body no longer than may be in flight at once.
fn ask(socket: &str, asked: Asked, heard: &mut Value) -> io::Result<()> {
    let mut wire = Wire {
        stream: connect(socket)?,
        exchange: Exchange::new(),
    };
    let has_body = matches!(asked.job, Job::Send { .. } | Job::Verify { .. });
    let is_socket = matches!(asked.job, Job::Socket { .. });
    wire.say(asked.job)?;
    if has_body {
        say_body(&mut wire, &asked.body)?;
    }
    let mut owed = Owed::default();
    let mut body = Vec::new();
    while !wire.exchange.done() {
        match wire.hear()? {
            Frame::Data(bytes) => {
                body.extend(&bytes);
                if let Some(ack) = owed.take(bytes.len()) {
                    wire.say(ack)?;
                }
            }
            Frame::Control(control) => {
                if let Control::Answer(answer) = *control {
                    if answer == Answer::Masking {
                        say_body(&mut wire, &asked.body)?;
                    }
                    if is_socket && matches!(answer, Answer::Head { status: 101, .. }) {
                        wire.say(Flow::Inject)?;
                    }
                    heard["answer"] = serde_json::to_value(answer)?;
                }
            }
        }
    }
    heard["body"] = String::from_utf8_lossy(&body).into();
    Ok(())
}

fn main() -> io::Result<()> {
    let socket = std::env::args()
        .nth(1)
        .ok_or_else(|| io::Error::other("usage: home <socket>"))?;
    let mut kept = Vec::new();
    for line in io::stdin().lock().lines() {
        let line = line?;
        let began = Instant::now();
        let mut heard = json!({ "answer": null, "body": null });
        heard["ended"] = match ask(&socket, serde_json::from_str(&line)?, &mut heard) {
            Ok(()) => "whole".into(),
            Err(why) => why.to_string().into(),
        };
        let took = u64::try_from(began.elapsed().as_micros()).unwrap_or(u64::MAX);
        heard["us"] = took.into();
        println!("{heard}");
        kept.push((line, heard));
    }
    Ok(())
}
