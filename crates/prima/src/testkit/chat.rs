// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A chat platform that plays a transcript back: whatever a bridge does is
//! held to it, step by step, and is answered as it says.
//!
//! A transcript is a file of a bridge's own `transcripts/`, whose `exchange`
//! is what passes between a bridge and its platform, each step by one of the
//! two. Where a token goes it has `{}`: no bridge has one to put there.

use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::pin::pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::task::{Context, Poll, Waker};
use std::time::Duration;

use serde_json::Value;

use super::{parse, text_of};
use crate::StandingId;
use crate::chat::{
    BridgeCx, BridgeError, BridgeRequest, BridgeResponse, Came, ChatBridge, Delivered, Inbound,
    Need, Outbound, RawPush, Sender, Sink, Socket, SocketRequest,
};
use crate::placement::Place;
use crate::task::BoxFuture;

/// `work`, which waits for nothing where a transcript answers it.
pub fn done<T>(work: impl Future<Output = T>) -> T {
    match pin!(work).poll(&mut Context::from_waker(Waker::noop())) {
        Poll::Ready(done) => done,
        Poll::Pending => panic!("it waits"),
    }
}

/// One step of an exchange.
#[derive(Debug, Clone)]
pub struct Step {
    by_bridge: bool,
    /// `http`, `connect`, `frame`, `close` or `push`.
    what: String,
    said: Value,
}

impl Step {
    /// The address of a request of the bridge's, and none of anything else.
    pub fn asks(&self) -> Option<&str> {
        let url = (self.by_bridge && self.what == "http").then(|| self.said.get("url"));
        url.flatten()?.as_str()
    }
}

/// One file.
#[derive(Debug, Clone)]
pub struct Transcript {
    name: String,
    /// What its platform signs what it posts with, where it does.
    signed_with: Option<String>,
    steps: VecDeque<Step>,
}

/// Every name in `folder`, in order.
#[expect(
    clippy::disallowed_methods,
    reason = "a test reads which transcripts there are: no release build has this"
)]
pub fn names(folder: &str) -> Vec<String> {
    let files = std::fs::read_dir(folder).unwrap_or_else(|why| panic!("{folder}: {why}"));
    let mut names: Vec<_> = files
        .map(|file| {
            let name = file.unwrap().file_name().into_string().unwrap();
            name.strip_suffix(".json").expect("a transcript").to_owned()
        })
        .collect();
    names.sort();
    names
}

impl Transcript {
    /// The transcript `name` of `folder`.
    pub fn read(folder: &str, name: &str) -> Self {
        let path: PathBuf = Path::new(folder).join(format!("{name}.json"));
        let read = parse(&text_of(&path)).unwrap_or_else(|why| panic!("{name}: {why}"));
        let signed_with = read.get("signed_with").and_then(Value::as_str);
        Self {
            signed_with: signed_with.map(str::to_owned),
            ..Self::of_exchange(name, &read["exchange"])
        }
    }

    fn of_exchange(name: &str, exchange: &Value) -> Self {
        let steps = exchange.as_array().expect("an exchange").iter();
        let steps = steps.map(|step| {
            let step = step.as_object().unwrap();
            let by_bridge = match step["by"].as_str() {
                Some("bridge") => true,
                Some("platform") => false,
                _ => panic!("{name}: a step is by one of the two"),
            };
            let (what, said) = step.iter().find(|(name, _)| *name != "by").unwrap();
            Step {
                by_bridge,
                what: what.clone(),
                said: said.clone(),
            }
        });
        // How a socket is closed is not the bridge's to say.
        let steps = steps.filter(|step| !(step.by_bridge && step.what == "close"));
        Self {
            name: name.to_owned(),
            signed_with: None,
            steps: steps.collect(),
        }
    }

    /// The requests `wanted` says and their answers alone, or all but those.
    fn parted(self, wanted: impl Fn(&str) -> bool, keeps: bool) -> Self {
        let (mut steps, mut is_wanted) = (VecDeque::new(), false);
        for step in self.steps {
            let is_answer = !step.by_bridge && step.what == "http";
            if !is_answer {
                is_wanted = step.asks().is_some_and(&wanted);
            }
            if is_wanted == keeps {
                steps.push_back(step);
            }
        }
        Self { steps, ..self }
    }

    /// One of these steps, for what comes before a transcript that begins in
    /// the middle.
    pub fn of_steps(name: &str, steps: &Value) -> Self {
        Self::of_exchange(name, steps)
    }

    /// This one, and `next` after it.
    pub fn then(mut self, next: Self) -> Self {
        self.steps.extend(next.steps);
        Self {
            name: next.name,
            ..self
        }
    }

    /// What comes before the first socket the bridge opens, and what comes
    /// from there on.
    pub fn at_connect(mut self) -> (Self, Self) {
        let is_connect = |step: &Step| step.what == "connect";
        let at = self.steps.iter().position(is_connect);
        let after = self.steps.split_off(at.unwrap_or(self.steps.len()));
        let rest = Self {
            steps: after,
            ..self.clone()
        };
        (self, rest)
    }

    /// Every frame, with whether it is the bridge's.
    pub fn frames(&self) -> Vec<(bool, Value)> {
        let frames = self.steps.iter().filter(|step| step.what == "frame");
        frames
            .map(|step| (step.by_bridge, step.said.clone()))
            .collect()
    }

    /// Without the requests that `sends` says, which a bridge makes when it
    /// is told to and not by itself.
    pub fn without(self, sends: impl Fn(&str) -> bool) -> Self {
        self.parted(sends, false)
    }

    /// Those requests alone.
    pub fn of(self, sends: impl Fn(&str) -> bool) -> Self {
        self.parted(sends, true)
    }

    /// The secret every delivery of it is signed with.
    pub fn signed_with(&self) -> Option<&str> {
        self.signed_with.as_deref()
    }

    /// What the platform posted, in order: the headers and the body.
    pub fn pushes(&self) -> Vec<(Value, RawPush)> {
        let pushes = self.steps.iter().filter(|step| step.what == "push");
        pushes
            .map(|step| {
                let body = step.said["body_text"].as_str().unwrap();
                let body = body.as_bytes().to_vec();
                (step.said["headers"].clone(), RawPush { body })
            })
            .collect()
    }

    /// The body of the bridge's next request, and of each after it.
    pub fn bodies(&self) -> Vec<Value> {
        let asked = self.steps.iter().filter(|step| step.asks().is_some());
        asked.map(|step| step.said["body"].clone()).collect()
    }

    /// The platform, for `bridge` to go through this with.
    pub fn plays(self, bridge: &dyn ChatBridge) -> Arc<Played> {
        Arc::new(Played {
            needs: bridge.needs(),
            left: Arc::new(Left {
                name: self.name,
                steps: Mutex::new(self.steps),
            }),
            taken: Mutex::default(),
            kept: Mutex::default(),
            refuses: Mutex::default(),
        })
    }
}

fn lock<T>(held: &Mutex<T>) -> MutexGuard<'_, T> {
    held.lock().unwrap_or_else(PoisonError::into_inner)
}

/// What is left of a transcript.
struct Left {
    name: String,
    steps: Mutex<VecDeque<Step>>,
}

impl Left {
    fn is_empty(&self) -> bool {
        lock(&self.steps).is_empty()
    }

    /// What is next said, by whom it is and as what it is.
    fn next(&self, by_bridge: bool, what: &str) -> Value {
        let step = lock(&self.steps).pop_front();
        let step = step.unwrap_or_else(|| panic!("{}: nothing is left for {what}", self.name));
        assert_eq!(
            (step.by_bridge, step.what.as_str()),
            (by_bridge, what),
            "{}: {}",
            self.name,
            step.said
        );
        step.said
    }

    /// Fails unless the bridge says `text` next.
    fn hears(&self, text: &str) {
        let said: Value = serde_json::from_str(text).expect("a frame is JSON");
        assert_eq!(self.next(true, "frame"), said, "{}", self.name);
    }
}

/// A platform that has a transcript to go through, and the home a bridge
/// hands on to.
pub struct Played {
    /// Where each of the channel's tokens goes in a request.
    needs: Vec<Need>,
    left: Arc<Left>,
    /// Each message, with the place it was at.
    pub taken: Mutex<Vec<(Inbound, Option<String>)>>,
    /// Every place that was kept, those of messages among them.
    pub kept: Mutex<Vec<String>>,
    /// The message the home does not take, by the platform's id of it.
    pub refuses: Mutex<Option<String>>,
}

impl Played {
    /// Has `bridge` carry in what is written, from `offset`, until nothing is
    /// left.
    pub fn carries(
        self: &Arc<Self>,
        bridge: &dyn ChatBridge,
        offset: Option<&str>,
    ) -> Result<(), BridgeError> {
        done(bridge.run(&self.cx(offset), self.clone()))
    }

    /// Has `bridge` send `out`.
    pub fn sends(
        self: &Arc<Self>,
        bridge: &dyn ChatBridge,
        out: Outbound,
    ) -> Result<Delivered, BridgeError> {
        self.sends_after(0, bridge, out)
    }

    /// The same but for the first `taken` parts of it.
    pub fn sends_after(
        self: &Arc<Self>,
        taken: usize,
        bridge: &dyn ChatBridge,
        out: Outbound,
    ) -> Result<Delivered, BridgeError> {
        done(bridge.send(&self.cx(None), out, taken))
    }

    fn cx(self: &Arc<Self>, offset: Option<&str>) -> BridgeCx {
        let channel = StandingId::mint(1, [1; 10]);
        BridgeCx::new(channel, offset.map(str::to_owned), self.clone())
    }

    /// Fails unless every step was gone through.
    pub fn is_over(&self) {
        let left = lock(&self.left.steps);
        assert!(left.is_empty(), "{}: {left:?} is left", self.left.name);
    }

    /// Every message that was taken.
    pub fn took(&self) -> Vec<Inbound> {
        lock(&self.taken).iter().map(|(it, _)| it.clone()).collect()
    }
}

/// `request` as a transcript writes one: its address and every header, with
/// the place of the token it goes with, which is one of `needs`, in either.
fn written(request: &BridgeRequest, needs: &[Need]) -> (String, Vec<(String, String)>) {
    let mut headers = request.headers.clone();
    let mut url = request.url.clone();
    let need = needs.iter().find(|need| need.with == request.credential);
    match need.expect("a token the bridge needs").placement.place() {
        Place::Path {
            around: (before, after),
        } => {
            let host = url.strip_prefix("https://").and_then(|rest| rest.find('/'));
            let at = "https://".len() + host.expect("an address with a path");
            url.insert_str(at, &format!("{before}{{}}{after}"));
        }
        Place::Header {
            name,
            around: (before, after),
        } => headers.push((name.to_owned(), format!("{before}{{}}{after}"))),
        Place::Query { .. } => panic!("no platform takes a token there"),
    }
    headers.sort();
    (url, headers)
}

impl Sender for Played {
    fn send(
        &self,
        _channel: StandingId,
        request: BridgeRequest,
    ) -> BoxFuture<'_, Result<BridgeResponse, BridgeError>> {
        // Whoever asks for more once all was played is told it is over.
        let left = &self.left;
        if left.is_empty() {
            return Box::pin(async { Err(BridgeError::Ended) });
        }
        let asked = left.next(true, "http");
        let (url, headers) = written(&request, &self.needs);
        assert_eq!(asked["url"], url, "{}", left.name);
        let method = serde_json::to_value(request.method).unwrap();
        assert_eq!(asked["method"], method, "{}", left.name);
        let mut said: Vec<_> = asked["headers"]
            .as_object()
            .map(|it| it.iter())
            .into_iter()
            .flatten()
            .map(|(name, value)| (name.clone(), value.as_str().unwrap().to_owned()))
            .collect();
        said.sort();
        assert_eq!(said, headers, "{}", left.name);
        let body = match &request.body[..] {
            [] => Value::Null,
            body => serde_json::from_slice(body).unwrap(),
        };
        let wanted = asked.get("body").cloned().unwrap_or_default();
        assert_eq!(wanted, body, "{}", left.name);
        let answered = left.next(false, "http");
        let body = match (answered.get("body"), answered.get("body_text")) {
            (Some(body), _) => body.to_string(),
            (None, text) => text.and_then(Value::as_str).unwrap_or_default().to_owned(),
        };
        let status = answered["status"].as_u64().unwrap();
        let status = status.try_into().unwrap();
        let body = body.into_bytes();
        Box::pin(async move { Ok(BridgeResponse { status, body }) })
    }

    fn tells(&self, channel: StandingId, request: BridgeRequest) {
        drop(self.send(channel, request));
    }

    fn open(
        &self,
        _channel: StandingId,
        request: SocketRequest,
    ) -> BoxFuture<'_, Result<Box<dyn Socket>, BridgeError>> {
        if self.left.is_empty() {
            return Box::pin(async { Err(BridgeError::Ended) });
        }
        let asked = self.left.next(true, "connect");
        let (url, message) = match request {
            SocketRequest::WithToken { url, message } => (url, Some(String::from(message))),
            SocketRequest::Alone { url, .. } => (url, None),
        };
        assert_eq!(asked["url"], url, "{}", self.left.name);
        let open = Open {
            left: self.left.clone(),
            message,
            beats: false,
        };
        Box::pin(async { Ok(Box::new(open) as Box<dyn Socket>) })
    }
}

/// An open socket of a platform's.
struct Open {
    left: Arc<Left>,
    /// The message with the token in it, until it went out.
    message: Option<String>,
    beats: bool,
}

impl Socket for Open {
    fn next(&mut self) -> BoxFuture<'_, Result<Came, BridgeError>> {
        // A beat comes where the transcript has the bridge send one, or give
        // the socket up since the last was not heard. All is over where it
        // has nothing more.
        let next = lock(&self.left.steps).front().cloned();
        let came = match next {
            None => Err(BridgeError::Ended),
            Some(step) if step.by_bridge => {
                let is_beat = step.what == "connect" || step.said["op"] == 1;
                assert!(is_beat && self.beats, "{}: it waits", self.left.name);
                Ok(Came::Beat)
            }
            Some(step) if step.what == "close" => {
                let code = self.left.next(false, "close")["code"].as_u64();
                Ok(Came::Closed(code.map(|code| code.try_into().unwrap())))
            }
            Some(_) => Ok(Came::Text(self.left.next(false, "frame").to_string())),
        };
        Box::pin(async { came })
    }

    fn say(&mut self, text: String) -> BoxFuture<'_, Result<(), BridgeError>> {
        self.left.hears(&text);
        Box::pin(async { Ok(()) })
    }

    fn identifies(&mut self) -> BoxFuture<'_, Result<(), BridgeError>> {
        let message = self.message.take().expect("a token goes once");
        self.left.hears(&message);
        Box::pin(async { Ok(()) })
    }

    fn beats(&mut self, every: Duration) {
        assert!(!every.is_zero());
        self.beats = true;
    }
}

impl Sink for Played {
    fn take(
        &self,
        message: Inbound,
        offset: Option<String>,
    ) -> BoxFuture<'_, Result<(), BridgeError>> {
        if lock(&self.refuses).as_deref() == Some(&message.message) {
            return Box::pin(async { Err(BridgeError::Unavailable) });
        }
        lock(&self.kept).extend(offset.clone());
        lock(&self.taken).push((message, offset));
        Box::pin(async { Ok(()) })
    }

    fn keeps(&self, offset: String) -> BoxFuture<'_, Result<(), BridgeError>> {
        lock(&self.kept).push(offset);
        Box::pin(async { Ok(()) })
    }
}
