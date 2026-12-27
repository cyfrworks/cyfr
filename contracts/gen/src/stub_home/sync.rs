// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The frames of `/sync`, each one JSON object whose `t` says what it is
//! (`contracts/vectors/sync_wire.json`). Both ends' are read and written
//! here: a frame that is read is written back as it was.

use serde::{Deserialize, Deserializer, Serialize};
use serde_json::value::RawValue;

use super::refusal::Rejection;
use crate::written::{is_digest, is_id};

/// The one version of this protocol.
pub const VERSION: u64 = 1;

/// Reads a member that is there: `null` is no way to leave one out.
pub(super) fn present<'de, D, T>(deserializer: D) -> Result<Option<T>, D::Error>
where
    D: Deserializer<'de>,
    T: Deserialize<'de>,
{
    T::deserialize(deserializer).map(Some)
}

/// A place in a stream, which a kernel may write as a number or as its
/// digits.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(try_from = "Spelled")]
pub struct Place(pub u64);

#[derive(Deserialize)]
#[serde(untagged)]
enum Spelled {
    Number(u64),
    Digits(String),
}

impl TryFrom<Spelled> for Place {
    type Error = &'static str;

    fn try_from(spelled: Spelled) -> Result<Self, Self::Error> {
        let place = match &spelled {
            Spelled::Number(place) => Some(*place),
            Spelled::Digits(text) => {
                let place = text.parse::<u64>().ok();
                place.filter(|place| place.to_string() == *text)
            }
        };
        place.map(Self).ok_or("not a place in a stream")
    }
}

/// A struct for each frame: its `t`, and then its members in the order they
/// are written.
macro_rules! frames {
    ($($(#[$doc:meta])* $name:ident $t:literal {
        $($(#[$member_doc:meta])* $member:ident: $kind:ty,)*
        $(; $($(#[$maybe_doc:meta])* $maybe:ident: $maybe_kind:ty,)+)?
    })+) => {$(
        $(#[$doc])*
        #[derive(Debug, Clone, Serialize, Deserialize)]
        #[serde(deny_unknown_fields)]
        pub struct $name {
            t: String,
            $($(#[$member_doc])* pub $member: $kind,)*
            $($(
                $(#[$maybe_doc])*
                #[serde(
                    default,
                    deserialize_with = "present",
                    skip_serializing_if = "Option::is_none"
                )]
                pub $maybe: Option<$maybe_kind>,
            )+)?
        }

        impl $name {
            pub fn of($($member: $kind,)* $($($maybe: Option<$maybe_kind>,)+)?) -> Self {
                Self { t: $t.to_owned(), $($member,)* $($($maybe,)+)? }
            }
        }
    )+};
}

frames! {
    /// What a kernel says first.
    Hello "hello" {
        v: u64,
        ;
        /// The opening it was connected to before.
        resume: String,
    }
    /// A stream it reads.
    Sub "sub" {
        id: u64,
        stream: String,
        args: Box<RawValue>,
        ;
        /// The last item it was sent before.
        cursor: Place,
        /// How many items it has room for. A stream of the first lane needs
        /// none.
        credit: u32,
    }
    /// A stream it reads no more.
    Unsub "unsub" { id: u64, }
    /// Room for `n` more items of a stream.
    Credit "credit" { id: u64, n: u32, }
    /// One call.
    Call "call" {
        id: u64,
        op: String,
        args: Box<RawValue>,
        /// Its own key, which every call has. Whether it is made again under
        /// it when its answer is lost is its operation's `replay` to say.
        idem: String,
        ;
        /// The card its person signed.
        confirmation: String,
    }
    /// A message of an open tincture's frame, or one to it.
    Framed "frame" { frame_id: String, msg: Box<RawValue>, }
    /// What whoever connects is told first. All of the last are said to one that
    /// has a session, and none of them to whoever carries a chat.
    Ready "ready" {
        activation: String,
        /// The digest of the catalog the home is built of, and its release.
        catalog: String,
        release: String,
        ;
        /// Which session it is of.
        session_id: String,
        /// When that ends by itself, in Unix milliseconds.
        session_expires: u64,
        /// The bundle it loads the application from.
        app: String,
    }
    /// One item of a stream.
    Ev "ev" { id: u64, seq: u64, data: Box<RawValue>, }
    /// A stream is over.
    End "end" { id: u64, reason: String, }
    /// What a call is answered: one of the two.
    Ret "ret" {
        id: u64,
        ;
        ok: Box<RawValue>,
        refusal: Rejection,
    }
    /// The session is over, or there is none.
    Revoke "revoke" { reason: String, }
    Ping "ping" {}
    Pong "pong" {}
}

/// One frame of a kernel's.
#[derive(Debug, Clone)]
pub enum FromKernel {
    Hello(Hello),
    Sub(Sub),
    Unsub(Unsub),
    Credit(Credit),
    Call(Call),
    Frame(Framed),
    Pong(Pong),
}

/// One frame of a home's.
#[derive(Debug, Clone)]
pub enum FromHome {
    Ready(Ready),
    Ev(Ev),
    End(End),
    Ret(Ret),
    Frame(Framed),
    Revoke(Revoke),
    Ping(Ping),
}

/// The kind of the object `text` is, or none when it is no object with one.
fn kind(text: &str) -> Option<String> {
    #[derive(Deserialize)]
    struct Kind {
        t: String,
    }
    let is_object = text.trim_ascii_start().starts_with('{');
    let kind = is_object.then(|| serde_json::from_str::<Kind>(text).ok());
    kind.flatten().map(|kind| kind.t)
}

fn read<'t, T: Deserialize<'t>>(text: &'t str) -> Option<T> {
    serde_json::from_str(text).ok()
}

/// Every one of these is written.
fn written(frame: &impl Serialize) -> String {
    serde_json::to_string(frame).unwrap_or_default()
}

impl FromKernel {
    /// The frame `text` is, or none when it is none.
    pub fn read(text: &str) -> Option<Self> {
        let frame = match kind(text)?.as_str() {
            "hello" => Self::Hello(read(text)?),
            "sub" => Self::Sub(read(text)?),
            "unsub" => Self::Unsub(read(text)?),
            "credit" => Self::Credit(read(text)?),
            "call" => Self::Call(read(text)?),
            "frame" => Self::Frame(read(text)?),
            "pong" => Self::Pong(read(text)?),
            _ => return None,
        };
        let is_one = match &frame {
            Self::Hello(hello) => hello.resume.as_ref().is_none_or(|it| is_id("act", it)),
            Self::Call(call) => call
                .confirmation
                .as_ref()
                .is_none_or(|it| is_id("card", it)),
            Self::Frame(framed) => is_id("frm", &framed.frame_id),
            Self::Sub(_) | Self::Unsub(_) | Self::Credit(_) | Self::Pong(_) => true,
        };
        is_one.then_some(frame)
    }

    pub fn write(&self) -> String {
        match self {
            Self::Hello(frame) => written(frame),
            Self::Sub(frame) => written(frame),
            Self::Unsub(frame) => written(frame),
            Self::Credit(frame) => written(frame),
            Self::Call(frame) => written(frame),
            Self::Frame(frame) => written(frame),
            Self::Pong(frame) => written(frame),
        }
    }
}

impl FromHome {
    /// The frame `text` is, or none when it is none.
    pub fn read(text: &str) -> Option<Self> {
        let frame = match kind(text)?.as_str() {
            "ready" => Self::Ready(read(text)?),
            "ev" => Self::Ev(read(text)?),
            "end" => Self::End(read(text)?),
            "ret" => Self::Ret(read(text)?),
            "frame" => Self::Frame(read(text)?),
            "revoke" => Self::Revoke(read(text)?),
            "ping" => Self::Ping(read(text)?),
            _ => return None,
        };
        let is_one = match &frame {
            Self::Ready(ready) => {
                let is_whole = ready.session_id.is_some() == ready.session_expires.is_some()
                    && ready.session_expires.is_some() == ready.app.is_some();
                let session = ready.session_id.as_ref();
                is_whole
                    && is_id("act", &ready.activation)
                    && is_digest(&ready.catalog)
                    && session.is_none_or(|it| is_id("ses", it))
            }
            // Answered or refused, and never both or neither.
            Self::Ret(ret) => match (&ret.ok, &ret.refusal) {
                (Some(_), None) => true,
                (None, Some(refusal)) => refusal.is_one(),
                _ => false,
            },
            Self::Frame(framed) => is_id("frm", &framed.frame_id),
            Self::Ev(_) | Self::End(_) | Self::Revoke(_) | Self::Ping(_) => true,
        };
        is_one.then_some(frame)
    }

    pub fn write(&self) -> String {
        match self {
            Self::Ready(frame) => written(frame),
            Self::Ev(frame) => written(frame),
            Self::End(frame) => written(frame),
            Self::Ret(frame) => written(frame),
            Self::Frame(frame) => written(frame),
            Self::Revoke(frame) => written(frame),
            Self::Ping(frame) => written(frame),
        }
    }
}
