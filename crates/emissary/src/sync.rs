// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The frames of `/sync` (`contracts/vectors/sync_wire.json`), each one JSON
//! object whose `t` says what it is: a kernel's calls and their answers
//! (`contracts/vectors/rejection.json`), its streams with their credit and
//! cursors, and what passes between a home and an open tincture's frame.

use arca::WallTime;
use prima::confirm::Reference;
use prima::json::{Value, object};

use prima::{Activation, CardId, FrameId, GateRejection, OpName, PersonId, Seq, SessionId};
use sanctum::{Outcome, RawCall, Session};
use serde::de::{Error as _, IgnoredAny};
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::value::RawValue;

use crate::{Release, kernel};

/// The one version of this protocol.
pub const VERSION: u64 = 1;

/// The bounds either end counts on, as the wire names them.
pub const LIMITS: [(&str, u64); 9] = [
    ("frame_bytes", crate::socket::MAX_SYNC_FRAME_BYTES as u64),
    ("streams", kernel::MAX_STREAMS as u64),
    ("calls", kernel::MAX_CALLS as u64),
    ("sockets", kernel::MAX_SOCKETS as u64),
    ("credit", kernel::MAX_CREDIT as u64),
    ("system_pending", crate::outbox::MAX_SYSTEM_PENDING as u64),
    ("hello_ms", kernel::HELLO_WITHIN.as_millis() as u64),
    ("ping_ms", kernel::PING_EVERY.as_millis() as u64),
    ("unanswered_pings", kernel::MAX_UNANSWERED as u64),
];

/// Why a stream is over: there is no more of it, what follows its reader's
/// place is sent again no more, it did not open, the right it was read by
/// has ended, or its socket reads as many as one may.
pub const ENDED: &str = "ended";
pub const GAP: &str = "gap";
pub const REFUSED: &str = "refused";
pub const REVOKED: &str = "revoked";
pub const TOO_MANY: &str = "too_many";

/// Why there is no session: it was ended, it reached its own end, or there
/// never was one.
pub const SESSION_ENDED: &str = "ended";
pub const SESSION_EXPIRED: &str = "expired";
pub const NO_SESSION: &str = "no_session";

/// What a kernel is told first, once it is known who it is of.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "t", rename = "ready")]
pub struct Ready {
    pub activation: Activation,
    /// The digest of the wire catalog the home is built of. A kernel of
    /// another asks for nothing.
    pub catalog: String,
    /// The home's version.
    pub release: String,
    /// None for whoever carries a chat, which has no session.
    #[serde(flatten)]
    pub session: Option<OfSession>,
}

/// What a kernel is told besides that has a session: all of it, or none.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct OfSession {
    /// Which session it is of. What a kernel began in another is not that
    /// one's to go on with.
    pub session_id: SessionId,
    /// When its session ends by itself.
    pub session_expires: WallTime,
    /// The bundle it loads the application from.
    pub app: String,
}

impl Ready {
    pub fn of(
        activation: Activation,
        release: &Release,
        session: Option<&Session>,
        app: &str,
    ) -> Self {
        let session = session.map(|session| OfSession {
            session_id: session.id(),
            session_expires: session.expires_at(),
            app: app.to_owned(),
        });
        Self {
            activation,
            catalog: release.catalog.to_owned(),
            release: release.version.to_owned(),
            session,
        }
    }
}

/// One call a kernel makes.
#[derive(Clone, Serialize, Deserialize)]
#[serde(remote = "Self", deny_unknown_fields)]
pub struct Call {
    t: CallTag,
    /// Its own number on this socket. The `ret` that answers it has it too.
    pub id: u64,
    pub op: String,
    pub args: Box<RawValue>,
    /// Its own key, the same when it asks again.
    pub idem: String,
    /// The card its person signed. The rest of the call is the one the card
    /// was raised for, to the letter.
    #[serde(
        default,
        deserialize_with = "prima::op::present",
        skip_serializing_if = "Option::is_none"
    )]
    pub confirmation: Option<CardId>,
}

#[derive(Clone, Copy, Serialize, Deserialize)]
#[serde(remote = "Self")]
enum CallTag {
    #[serde(rename = "call")]
    Call,
}

prima::object_only!(Call);
prima::name_only!(CallTag);

/// Which call it is and never its arguments.
impl std::fmt::Debug for Call {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "call {} of {} bytes", self.id, self.args.get().len())
    }
}

impl Call {
    /// The call of the Gate this is, made in `frame` where a frame made it,
    /// or none when it names what is no operation's name.
    pub fn into_raw(self, frame: Option<FrameId>) -> Option<(OpName, RawCall)> {
        let CallTag::Call = self.t;
        let raw = RawCall {
            args: self.args.into(),
            idem: Some(self.idem),
            confirmation: self.confirmation,
            frame,
        };
        Some((OpName::parse(&self.op)?, raw))
    }
}

/// What a call is answered: `ok` with the declared answer, or `refusal` with
/// why there is none and which card would change that.
#[derive(Serialize)]
#[serde(tag = "t", rename = "ret")]
pub struct Ret {
    id: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    ok: Option<Box<RawValue>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    refusal: Option<GateRejection>,
}

impl Ret {
    /// The answer to call `id`.
    pub fn of(id: u64, outcome: Outcome) -> Self {
        let (ok, refusal) = match outcome {
            Ok(answered) => (Some(answered.answer), None),
            Err(why) => (None, Some(why)),
        };
        Self { id, ok, refusal }
    }
}

/// A place in a stream as a kernel names it: the `seq` of an item it was
/// sent, as the number it was or as text.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(try_from = "Cursor")]
pub struct Place(pub Seq);

#[derive(Deserialize)]
#[serde(untagged)]
enum Cursor {
    Number(u64),
    Text(String),
}

impl TryFrom<Cursor> for Place {
    type Error = &'static str;

    fn try_from(cursor: Cursor) -> Result<Self, Self::Error> {
        let seq = match &cursor {
            Cursor::Number(seq) => Some(*seq),
            // The digits of one number, and not another way to write it.
            Cursor::Text(text) => {
                let seq = text.parse::<u64>().ok();
                seq.filter(|seq| seq.to_string() == *text)
            }
        };
        seq.map(|seq| Self(Seq(seq)))
            .ok_or("not a place in a stream")
    }
}

/// What a kernel says first.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Hello {
    #[serde(rename = "t")]
    _t: IgnoredAny,
    pub v: u64,
    /// The opening it was connected to before. It is told which one this is,
    /// and finds out by itself whether they are the same.
    #[serde(default, rename = "resume", deserialize_with = "prima::op::present")]
    _resume: Option<Activation>,
}

/// A stream a kernel reads.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Sub {
    #[serde(rename = "t")]
    _t: IgnoredAny,
    /// Its own number on this socket, as a call's is.
    pub id: u64,
    pub stream: String,
    pub args: Box<RawValue>,
    /// The last item it was sent before.
    #[serde(default, deserialize_with = "prima::op::present")]
    pub cursor: Option<Place>,
    /// How many items it takes before it says so again. The streams of the
    /// first lane need none.
    #[serde(default)]
    pub credit: u32,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Unsub {
    #[serde(rename = "t")]
    _t: IgnoredAny,
    pub id: u64,
}

/// Room for `n` more items of a stream.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Credit {
    #[serde(rename = "t")]
    _t: IgnoredAny,
    pub id: u64,
    pub n: u32,
}

/// What an open tincture's frame says, as its kernel carries it. The frame's
/// own row says whose it is, and nothing here does.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Framed {
    #[serde(rename = "t")]
    _t: IgnoredAny,
    pub frame_id: FrameId,
    pub msg: Box<RawValue>,
}

/// One frame of a kernel's.
pub enum Said {
    Hello(Hello),
    Call(Call),
    Sub(Sub),
    Unsub(Unsub),
    Credit(Credit),
    Frame(Framed),
    Pong,
}

#[derive(Deserialize)]
struct Kind {
    t: String,
}

/// A frame that says its kind and nothing else.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Bare {
    #[serde(rename = "t")]
    _t: IgnoredAny,
}

/// The kind of the object `text` is, or none when it is no object with one.
fn kind(text: &str) -> Option<String> {
    let object = text.trim_ascii_start().starts_with('{');
    let kind = object.then(|| serde_json::from_str::<Kind>(text).ok());
    kind.flatten().map(|kind| kind.t)
}

impl Said {
    /// The frame `text` is, or none when it is none.
    pub fn read(text: &str) -> Option<Self> {
        Some(match kind(text)?.as_str() {
            "hello" => Self::Hello(serde_json::from_str(text).ok()?),
            "call" => Self::Call(serde_json::from_str(text).ok()?),
            "sub" => Self::Sub(serde_json::from_str(text).ok()?),
            "unsub" => Self::Unsub(serde_json::from_str(text).ok()?),
            "credit" => Self::Credit(serde_json::from_str(text).ok()?),
            "frame" => Self::Frame(serde_json::from_str(text).ok()?),
            "pong" => serde_json::from_str::<Bare>(text)
                .map(|_| Self::Pong)
                .ok()?,
            _ => return None,
        })
    }
}

/// A run a tincture asks for: a function of a reagent its release names.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Invoke {
    #[serde(rename = "t")]
    _t: IgnoredAny,
    /// The frame's own number for it.
    pub id: u64,
    #[serde(rename = "ref")]
    pub reagent: String,
    #[serde(rename = "fn")]
    pub function: String,
    pub args: Box<RawValue>,
}

/// Something an app asks its person to have done as them: one operation,
/// with exactly these arguments.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    #[serde(rename = "t")]
    _t: IgnoredAny,
    /// The frame's own number for it.
    pub id: u64,
    pub operation: String,
    pub args: Box<RawValue>,
}

/// What a frame says to the others that are open on what it is open on. It
/// is passed on and kept nowhere.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Tell {
    #[serde(rename = "t")]
    _t: IgnoredAny,
    pub value: Box<RawValue>,
}

/// A stream a frame reads from here on, under the number it asks with. Null
/// is of nothing in particular.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Reads {
    #[serde(rename = "t")]
    _t: IgnoredAny,
    pub id: u64,
    pub stream: String,
    pub subject: Option<String>,
}

/// A stream a frame reads no more.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Leaves {
    #[serde(rename = "t")]
    _t: IgnoredAny,
    pub id: u64,
}

/// One key of what a frame's page keeps, at the revision the page read.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Put {
    #[serde(rename = "t")]
    _t: IgnoredAny,
    pub id: u64,
    pub key: String,
    /// Null removes the key.
    pub value: Box<RawValue>,
    pub base: u64,
    /// Whether the page says it to its person's Aqua.
    pub send: bool,
}

/// How its person likes a canvas, at the revision the page holds.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Likes {
    #[serde(rename = "t")]
    _t: IgnoredAny,
    pub id: u64,
    pub document: Box<RawValue>,
    pub base: u64,
}

/// What a canvas does with cards of its thread: all of it, or nothing.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Cards {
    #[serde(rename = "t")]
    _t: IgnoredAny,
    pub id: u64,
    pub acts: Vec<Act>,
}

/// One act on one card, as a page spells it: by `act`, with what that act
/// says beside it. Written, it is the case the catalog has of it. What it
/// says of a card is that card's owner's to judge.
#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Act {
    Answer(Answered),
    Dismiss(Dismissed),
    Change(Changed),
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Answered {
    #[serde(rename = "act", skip_serializing)]
    _act: IgnoredAny,
    card: String,
    question: String,
    #[serde(
        default,
        deserialize_with = "prima::op::present",
        skip_serializing_if = "Option::is_none"
    )]
    picked: Option<Vec<u64>>,
    #[serde(
        default,
        deserialize_with = "prima::op::present",
        skip_serializing_if = "Option::is_none"
    )]
    words: Option<String>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Dismissed {
    #[serde(rename = "act", skip_serializing)]
    _act: IgnoredAny,
    card: String,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Changed {
    #[serde(rename = "act", skip_serializing)]
    _act: IgnoredAny,
    card: String,
    pub set: Edit,
    base: u64,
}

/// What a page sets of a card. What it keeps on it is any JSON, which goes as
/// its text.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Edit {
    #[serde(
        default,
        deserialize_with = "prima::op::present",
        skip_serializing_if = "Option::is_none"
    )]
    pub title: Option<String>,
    #[serde(
        default,
        deserialize_with = "prima::op::present",
        skip_serializing_if = "Option::is_none"
    )]
    pub text: Option<String>,
    #[serde(
        default,
        deserialize_with = "prima::op::present",
        serialize_with = "as_text",
        skip_serializing_if = "Option::is_none"
    )]
    pub params: Option<Box<RawValue>>,
}

fn as_text<S: Serializer>(value: &Option<Box<RawValue>>, to: S) -> Result<S::Ok, S::Error> {
    to.serialize_str(value.as_ref().map_or("null", |value| value.get()))
}

impl<'de> Deserialize<'de> for Act {
    fn deserialize<D: Deserializer<'de>>(from: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Named {
            act: String,
        }
        let raw = Box::<RawValue>::deserialize(from)?;
        let read = |text: &str| {
            let Named { act } = serde_json::from_str(text)?;
            Ok(match act.as_str() {
                "answer" => Self::Answer(serde_json::from_str(text)?),
                "dismiss" => Self::Dismiss(serde_json::from_str(text)?),
                "change" => Self::Change(serde_json::from_str(text)?),
                _ => return Err(serde::de::Error::custom("no act on a card")),
            })
        };
        read(raw.get()).map_err(|why: serde_json::Error| D::Error::custom(why))
    }
}

/// A link of a card, as its page read the card at `revision`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OpensLink {
    #[serde(rename = "t")]
    _t: IgnoredAny,
    pub id: u64,
    pub card: String,
    pub revision: u64,
    pub url: String,
}

/// What a frame's message asks.
pub enum FromFrame {
    Invoke(Invoke),
    Request(Request),
    Tell(Tell),
    Reads(Reads),
    Leaves(Leaves),
    Put(Put),
    Likes(Likes),
    Cards(Cards),
    OpensLink(OpensLink),
    /// Its kernel closed it.
    Close,
}

impl FromFrame {
    pub fn read(msg: &RawValue) -> Option<Self> {
        match kind(msg.get())?.as_str() {
            "invoke" => serde_json::from_str(msg.get()).ok().map(Self::Invoke),
            "request" => serde_json::from_str(msg.get()).ok().map(Self::Request),
            "tell" => serde_json::from_str(msg.get()).ok().map(Self::Tell),
            "sub" => serde_json::from_str(msg.get()).ok().map(Self::Reads),
            "unsub" => serde_json::from_str(msg.get()).ok().map(Self::Leaves),
            "put" => serde_json::from_str(msg.get()).ok().map(Self::Put),
            "prefs" => serde_json::from_str(msg.get()).ok().map(Self::Likes),
            "card" => serde_json::from_str(msg.get()).ok().map(Self::Cards),
            "open_link" => serde_json::from_str(msg.get()).ok().map(Self::OpensLink),
            "close" => Some(Self::Close),
            _ => None,
        }
    }

    /// The frame's own number for what it asks, if it waits for an answer.
    pub fn id(&self) -> Option<u64> {
        match self {
            Self::Invoke(asked) => Some(asked.id),
            Self::Request(asked) => Some(asked.id),
            Self::Reads(asked) => Some(asked.id),
            Self::Put(asked) => Some(asked.id),
            Self::Likes(asked) => Some(asked.id),
            Self::Cards(asked) => Some(asked.id),
            Self::OpensLink(asked) => Some(asked.id),
            Self::Leaves(_) | Self::Tell(_) | Self::Close => None,
        }
    }
}

/// `frame` as it goes over the socket. Every one of them is written.
fn written(frame: &impl Serialize) -> String {
    serde_json::to_string(frame).unwrap_or_default()
}

/// One item of the stream `id`.
pub fn ev(id: u64, seq: Seq, data: &RawValue) -> String {
    #[derive(Serialize)]
    #[serde(tag = "t", rename = "ev")]
    struct Ev<'a> {
        id: u64,
        seq: Seq,
        data: &'a RawValue,
    }
    written(&Ev { id, seq, data })
}

/// The stream `id` is over.
pub fn end(id: u64, reason: &str) -> String {
    #[derive(Serialize)]
    #[serde(tag = "t", rename = "end")]
    struct End<'a> {
        id: u64,
        reason: &'a str,
    }
    written(&End { id, reason })
}

/// The session is over, or there is none.
pub fn revoke(reason: &str) -> String {
    #[derive(Serialize)]
    #[serde(tag = "t", rename = "revoke")]
    struct Revoke<'a> {
        reason: &'a str,
    }
    written(&Revoke { reason })
}

pub const PING: &str = r#"{"t":"ping"}"#;

/// What a frame hears: of the run or the stream its message `id` began, of
/// what became of what that message asked for, and what another frame told.
/// Its kernel alone hears that it is closed.
#[derive(Serialize)]
#[serde(tag = "t", rename_all = "snake_case")]
enum ToFrame<'a> {
    Event {
        id: u64,
        event: &'a RawValue,
    },
    Result {
        id: u64,
        #[serde(skip_serializing_if = "Option::is_none")]
        ok: Option<&'a RawValue>,
        #[serde(skip_serializing_if = "Option::is_none")]
        refusal: Option<&'a GateRejection>,
    },
    Told {
        value: &'a RawValue,
        from: PersonId,
        at: &'a str,
        revision: u64,
    },
    Closed,
}

fn to_frame(frame_id: FrameId, msg: &ToFrame<'_>) -> String {
    #[derive(Serialize)]
    #[serde(tag = "t", rename = "frame")]
    struct Frame<'a> {
        frame_id: FrameId,
        msg: &'a ToFrame<'a>,
    }
    written(&Frame { frame_id, msg })
}

/// `value` as text that is JSON already.
fn raw(value: &Value) -> Box<RawValue> {
    let text = RawValue::from_string(prima::json::write(value));
    text.unwrap_or_else(|_| RawValue::NULL.to_owned())
}

/// Something the run said.
pub fn frame_event(frame: FrameId, id: u64, event: &Value) -> String {
    let event = &raw(event);
    to_frame(frame, &ToFrame::Event { id, event })
}

/// What the run came to: what its function returned, or why it did not.
pub fn frame_result(frame: FrameId, id: u64, came: &Result<Value, GateRejection>) -> String {
    let returned = came.as_ref().ok().map(raw);
    let (ok, refusal) = (returned.as_deref(), came.as_ref().err());
    to_frame(frame, &ToFrame::Result { id, ok, refusal })
}

/// What became of what a frame asked its person for: that it was approved
/// and done, or that it was not approved. What the operation answered is
/// its person's, and is never said here.
pub fn frame_decided(frame: FrameId, id: u64, approved: bool) -> String {
    let decided = if approved {
        r#"{"approved":{}}"#
    } else {
        r#"{"cancelled":{}}"#
    };
    let decided = RawValue::from_string(decided.to_owned());
    let decided = decided.unwrap_or_else(|_| RawValue::NULL.to_owned());
    let ok = Some(&*decided);
    to_frame(
        frame,
        &ToFrame::Result {
            id,
            ok,
            refusal: None,
        },
    )
}

/// The person of a frame is asked for what its message `id` wants done.
/// `request` names the card, and is nothing by which it is answered.
pub fn frame_requested(frame: FrameId, id: u64, request: Reference) -> String {
    let event = object([("requested", (*request.to_string()).into())]);
    frame_event(frame, id, &event)
}

/// What becomes of a stream a frame reads, each as one event of the message
/// that asked for it.
pub enum Streamed<'a> {
    /// It is read from here on, and what there is of it follows.
    Subscribed,
    Item {
        stream: &'a str,
        data: Value,
    },
    /// That was all there is of it by now.
    Snapshot {
        at: &'a str,
        revision: u64,
    },
    /// What was heard of it is not how it stands: all there is follows.
    Resync,
}

pub fn frame_streamed(frame: FrameId, id: u64, streamed: Streamed<'_>) -> String {
    let event = match streamed {
        Streamed::Subscribed => object([("type", "subscribed".into())]),
        Streamed::Item { stream, data } => object([
            ("type", "event".into()),
            ("stream", stream.into()),
            ("subject", Value::Null),
            ("id", Value::Null),
            ("data", data),
        ]),
        Streamed::Snapshot { at, revision } => object([
            ("type", "snapshot".into()),
            ("at", at.into()),
            ("revision", revision.into()),
        ]),
        Streamed::Resync => object([("type", "resync".into())]),
    };
    frame_event(frame, id, &event)
}

/// What another frame told the ones open beside it: whose frame it was, and
/// when. `revision` rises with each that is told in this opening.
pub fn frame_told(
    frame: FrameId,
    value: &RawValue,
    from: PersonId,
    at: &str,
    revision: u64,
) -> String {
    let told = ToFrame::Told {
        value,
        from,
        at,
        revision,
    };
    to_frame(frame, &told)
}

/// The frame has ended, by whatever its right stood on: its kernel takes it
/// away.
pub fn frame_closed(frame: FrameId) -> String {
    to_frame(frame, &ToFrame::Closed)
}

impl Ready {
    pub fn write(&self) -> String {
        written(self)
    }
}

impl Ret {
    pub fn write(&self) -> String {
        written(self)
    }
}

#[cfg(test)]
mod tests {
    use prima::testkit::{integer, own_vectors, text};
    use serde_json::value::to_raw_value;

    use super::*;

    #[test]
    fn rejection_frames() {
        let vectors = own_vectors("rejection");
        for case in vectors.cases("rets") {
            let outcome = match (case.get("ok"), case.get("refusal")) {
                (Some(answer), None) => Ok(to_raw_value(answer).unwrap().into()),
                (None, Some(why)) => Err(serde_json::from_value(why.clone()).unwrap()),
                _ => panic!("{case}"),
            };
            let ret = Ret::of(integer(&case["id"]), outcome);
            assert_eq!(
                serde_json::to_string(&ret).unwrap(),
                text(&case["frame"]),
                "{case}"
            );
        }
        for case in vectors.cases("calls") {
            let call: Call = serde_json::from_str(text(&case["frame"])).unwrap();
            assert_eq!(serde_json::to_string(&call).unwrap(), text(&case["frame"]));
            assert_eq!(call.id, integer(&case["id"]));
            let (name, raw) = call.into_raw(None).unwrap();
            assert_eq!(name.as_str(), text(&case["op"]));
            assert_eq!(raw.args.get(), text(&case["args"]));
            assert_eq!(raw.idem.as_deref(), case["idem"].as_str());
            let card = raw.confirmation.map(|card| card.to_string());
            assert_eq!(card.as_deref(), case["confirmation"].as_str());
        }
    }

    #[test]
    fn a_kernel_is_told_when_its_session_ends_and_a_chat_that_it_has_none() {
        let (me, _) = sanctum::testing::signed_in(sanctum::testing::people().seated[0]);
        let activation = Activation::mint(1, [1; 10]);
        let session = me.session().unwrap();
        let (id, expires) = (session.id(), session.expires_at().0);
        let release = Release {
            catalog: "sha256:00",
            version: "2.0.0",
        };
        let first = format!(
            r#"{{"t":"ready","activation":"{activation}","catalog":"sha256:00","release":"2.0.0""#
        );
        assert_eq!(
            Ready::of(activation, &release, Some(session), "abc").write(),
            format!(r#"{first},"session_id":"{id}","session_expires":{expires},"app":"abc"}}"#)
        );
        assert_eq!(
            Ready::of(activation, &release, None, "abc").write(),
            format!("{first}}}")
        );
    }

    /// The first word there is of a home's on `/sync`, to a session and to a
    /// chat, as either end is held to it.
    #[test]
    fn a_ready_is_written_as_the_wire_has_it() {
        let vectors = own_vectors("sync_wire");
        let first = r#"{"t":"ready","#;
        let homes = vectors.cases("home").iter();
        let homes: Vec<_> = homes
            .filter(|case| text(&case["frame"]).starts_with(first))
            .collect();
        for case in &homes {
            let reads = &case["reads"];
            let session = reads["app"].as_str().map(|app| OfSession {
                session_id: SessionId::parse(text(&reads["session_id"])).unwrap(),
                session_expires: WallTime(integer(&reads["session_expires"])),
                app: app.to_owned(),
            });
            let activation = Activation::parse(text(&reads["activation"])).unwrap();
            let ready = Ready {
                activation,
                catalog: text(&reads["catalog"]).to_owned(),
                release: text(&reads["release"]).to_owned(),
                session,
            };
            assert_eq!(ready.write(), text(&case["frame"]), "{}", case["why"]);
        }
        let chats = homes.iter().filter(|case| case["reads"]["app"].is_null());
        assert_eq!((homes.len(), chats.count()), (3, 1));
    }

    /// What the wire says a frame of a kernel's reads as.
    fn reads(said: &Said) -> serde_json::Value {
        use serde_json::json;
        match said {
            Said::Hello(hello) => json!({ "v": hello.v, "resume": hello._resume }),
            Said::Sub(sub) => json!({
                "id": sub.id, "stream": sub.stream, "args": sub.args.get(),
                "cursor": sub.cursor.map(|place| place.0), "credit": sub.credit,
            }),
            Said::Unsub(unsub) => json!({ "id": unsub.id }),
            Said::Credit(credit) => json!({ "id": credit.id, "n": credit.n }),
            Said::Call(call) => json!({
                "id": call.id, "op": call.op, "args": call.args.get(), "idem": call.idem,
                "confirmation": call.confirmation,
            }),
            Said::Frame(framed) => json!({
                "frame_id": framed.frame_id, "msg": framed.msg.get(),
            }),
            Said::Pong => json!({}),
        }
    }

    fn kind_of(frame: &str) -> String {
        kind(frame).unwrap_or_else(|| panic!("{frame}"))
    }

    #[test]
    fn the_bounds_and_the_words_of_the_wire_are_the_homes_own() {
        let vectors = own_vectors("sync_wire");
        vectors.assert_sections(
            &[
                "version",
                "limits",
                "frames",
                "lanes",
                "ends",
                "revokes",
                "closes",
                "kernel",
                "kernel_read",
                "kernel_refused",
                "home",
                "order",
                "exchanges",
            ],
            // What a kernel makes of a frame of a home's that is none.
            &["home_refused", "rets_refused"],
        );
        assert_eq!(integer(vectors.section("version")), VERSION);
        let mut limits = vectors.section("limits").as_object().unwrap().clone();
        // How long a kernel hears nothing before it takes its socket for
        // gone is the kernel's own to count.
        assert!(limits.remove("silence_ms").is_some());
        let own: serde_json::Map<_, _> = LIMITS
            .iter()
            .map(|(name, most)| ((*name).to_owned(), (*most).into()))
            .collect();
        assert_eq!(limits, own);
        assert_eq!(
            vectors.texts("lanes"),
            ["system", "interactive", "bulk"],
            "the order `Outbox` writes them in"
        );
        assert_eq!(
            vectors.texts("ends"),
            [ENDED, GAP, REFUSED, REVOKED, TOO_MANY]
        );
        assert_eq!(
            vectors.texts("revokes"),
            [SESSION_ENDED, SESSION_EXPIRED, NO_SESSION]
        );
        // Every kind either end sends is one a case shows.
        let kinds = vectors.section("frames");
        for (side, cases) in [("kernel", "kernel"), ("home", "home")] {
            let shown: std::collections::BTreeSet<_> = vectors
                .cases(cases)
                .iter()
                .map(|case| kind_of(text(&case["frame"])))
                .collect();
            let listed: std::collections::BTreeSet<_> = kinds[side]
                .as_array()
                .unwrap()
                .iter()
                .map(|kind| text(kind).to_owned())
                .collect();
            assert_eq!(shown, listed, "{side}");
        }
    }

    #[test]
    fn a_kernels_frame_reads_as_the_wire_says_and_what_is_none_does_not() {
        let vectors = own_vectors("sync_wire");
        for case in vectors.cases("kernel") {
            let said = Said::read(text(&case["frame"]));
            let said = said.unwrap_or_else(|| panic!("{}", case["why"]));
            assert_eq!(reads(&said), case["reads"], "{}", case["why"]);
        }
        for case in vectors.cases("kernel_read") {
            let read = |member: &str| Said::read(text(&case[member])).map(|said| reads(&said));
            assert!(read("frame").is_some(), "{}", case["why"]);
            assert_eq!(read("frame"), read("as"), "{}", case["why"]);
        }
        for case in vectors.cases("kernel_refused") {
            assert!(
                Said::read(text(&case["frame"])).is_none(),
                "{}",
                case["why"]
            );
        }
    }

    #[test]
    fn a_home_writes_each_frame_as_the_wire_has_it() {
        let vectors = own_vectors("sync_wire");
        let raw = |text: &str| RawValue::from_string(text.to_owned()).unwrap();
        let value = |text: &str| prima::json::read(text.as_bytes()).unwrap();
        for case in vectors.cases("home") {
            let (frame, reads) = (text(&case["frame"]), &case["reads"]);
            let id = || integer(&reads["id"]);
            let written = match kind_of(frame).as_str() {
                // `a_ready_is_written_as_the_wire_has_it`.
                "ready" => continue,
                "ev" => ev(
                    id(),
                    Seq(integer(&reads["seq"])),
                    &raw(text(&reads["data"])),
                ),
                "end" => end(id(), text(&reads["reason"])),
                "revoke" => revoke(text(&reads["reason"])),
                "ping" => PING.to_owned(),
                "ret" => {
                    let outcome = match reads["ok"].as_str() {
                        Some(answer) => Ok(raw(answer).into()),
                        None => Err(serde_json::from_value(reads["refusal"].clone()).unwrap()),
                    };
                    Ret::of(id(), outcome).write()
                }
                "frame" => {
                    let frame = FrameId::parse(text(&reads["frame_id"])).unwrap();
                    let msg: serde_json::Value = serde_json::from_str(text(&reads["msg"])).unwrap();
                    let id = integer(&msg["id"]);
                    match text(&msg["t"]) {
                        "event" => frame_event(frame, id, &value(&msg["event"].to_string())),
                        "result" => {
                            let came = Ok(value(&msg["ok"].to_string()));
                            frame_result(frame, id, &came)
                        }
                        other => panic!("{other}"),
                    }
                }
                other => panic!("{other}"),
            };
            assert_eq!(written, frame, "{}", case["why"]);
        }
    }

    #[test]
    fn a_frame_that_is_no_call_does_not_read() {
        for text in [
            r#"{"t":"sub","id":1,"op":"a.b","args":{},"idem":"k"}"#,
            r#"{"id":1,"op":"a.b","args":{},"idem":"k"}"#,
            r#"{"t":"call","id":1,"op":"a.b","args":{}}"#,
            r#"{"t":"call","id":1,"op":"a.b","args":{},"idem":null}"#,
            r#"{"t":"call","id":1,"op":"a.b","args":{},"idem":"k","card":"x"}"#,
            r#"{"t":"call","id":1,"op":"a.b","args":{},"idem":"k","confirmation":"ent_1"}"#,
            r#"{"t":"call","id":1,"op":"a.b","args":{},"idem":"k","confirmation":null}"#,
            r#"["call",1,"a.b",{},"k"]"#,
        ] {
            assert!(serde_json::from_str::<Call>(text).is_err(), "{text}");
        }
        let nameless = r#"{"t":"call","id":1,"op":"nothing","args":{},"idem":"k"}"#;
        let call: Call = serde_json::from_str(nameless).unwrap();
        assert_eq!(format!("{call:?}"), "call 1 of 2 bytes");
        assert!(call.into_raw(None).is_none());
    }

    #[test]
    fn each_frame_of_a_kernels_reads_as_what_it_is() {
        let read = |text: &str| Said::read(text).unwrap_or_else(|| panic!("{text}"));
        let act = Activation::mint(1, [1; 10]);
        for text in [
            r#"{"t":"hello","v":1}"#.to_owned(),
            format!(r#"{{"t":"hello","v":1,"resume":"{act}"}}"#),
        ] {
            assert!(matches!(read(&text), Said::Hello(Hello { v: 1, .. })));
        }
        let Said::Sub(sub) = read(
            r#"{"t":"sub","id":3,"stream":"thread.events","args":{"thread":"x"},"cursor":"12","credit":64}"#,
        ) else {
            panic!("a sub")
        };
        assert_eq!((sub.id, sub.credit), (3, 64));
        assert_eq!(sub.cursor, Some(Place(Seq(12))));
        assert_eq!(sub.args.get(), r#"{"thread":"x"}"#);
        let bare = r#"{"t":"sub","id":3,"stream":"system.cards","args":{}}"#;
        let Said::Sub(sub) = read(bare) else {
            panic!("a sub")
        };
        assert_eq!((sub.cursor, sub.credit), (None, 0));
        let numbered = bare.replace("}}", r#"},"cursor":7}"#);
        assert!(matches!(
            read(&numbered),
            Said::Sub(Sub {
                cursor: Some(Place(Seq(7))),
                ..
            })
        ));
        assert!(matches!(
            read(r#"{"t":"unsub","id":3}"#),
            Said::Unsub(Unsub { id: 3, .. })
        ));
        assert!(matches!(
            read(r#"{"t":"credit","id":3,"n":32}"#),
            Said::Credit(Credit { id: 3, n: 32, .. })
        ));
        assert!(matches!(read(r#" {"t":"pong"}"#), Said::Pong));
        let frame = FrameId::mint(1, [2; 10]);
        let said = format!(r#"{{"t":"frame","frame_id":"{frame}","msg":{{"t":"close"}}}}"#);
        let Said::Frame(framed) = read(&said) else {
            panic!("a frame's")
        };
        assert_eq!(framed.frame_id, frame);
        assert!(matches!(
            FromFrame::read(&framed.msg),
            Some(FromFrame::Close)
        ));
    }

    #[test]
    fn what_is_no_frame_of_a_kernels_does_not_read() {
        for text in [
            "",
            "pong",
            "[]",
            r#"["pong"]"#,
            r#"{"t":"ready"}"#,
            r#"{"t":1}"#,
            r#"{"v":1}"#,
            r#"{"t":"hello"}"#,
            r#"{"t":"hello","v":1,"resume":"yesterday"}"#,
            r#"{"t":"hello","v":1,"session":"s"}"#,
            r#"{"t":"sub","id":-1,"stream":"a.b","args":{}}"#,
            r#"{"t":"sub","id":1,"stream":"a.b"}"#,
            r#"{"t":"sub","id":1,"stream":"a.b","args":{},"cursor":"012"}"#,
            r#"{"t":"sub","id":1,"stream":"a.b","args":{},"cursor":"last"}"#,
            r#"{"t":"sub","id":1,"stream":"a.b","args":{},"credit":-1}"#,
            r#"{"t":"credit","id":1}"#,
            r#"{"t":"frame","frame_id":"frm_1","msg":{}}"#,
        ] {
            assert!(Said::read(text).is_none(), "{text}");
        }
    }

    #[test]
    fn what_a_home_says_is_what_the_kernel_reads() {
        let data = to_raw_value(&serde_json::json!({ "a": 1 })).unwrap();
        assert_eq!(
            ev(3, Seq(9), &data),
            r#"{"t":"ev","id":3,"seq":9,"data":{"a":1}}"#
        );
        assert_eq!(end(3, "gap"), r#"{"t":"end","id":3,"reason":"gap"}"#);
        assert_eq!(revoke("ended"), r#"{"t":"revoke","reason":"ended"}"#);
        let frame = FrameId::mint(1, [2; 10]);
        let value = |text: &str| prima::json::read(text.as_bytes()).unwrap();
        let msg = |msg: &str| format!(r#"{{"t":"frame","frame_id":"{frame}","msg":{msg}}}"#);
        assert_eq!(
            frame_event(frame, 1, &value(r#"{"n":1.50}"#)),
            msg(r#"{"t":"event","id":1,"event":{"n":1.5}}"#)
        );
        assert_eq!(
            frame_result(frame, 1, &Ok(value(r#"{"ok":{"status":200}}"#))),
            msg(r#"{"t":"result","id":1,"ok":{"ok":{"status":200}}}"#)
        );
        // Nothing is an answer too.
        assert_eq!(
            frame_result(frame, 1, &Ok(Value::Null)),
            msg(r#"{"t":"result","id":1,"ok":null}"#)
        );
        let why = prima::Refusal::new(
            prima::Class::Forbidden,
            prima::Reason::new("undeclared"),
            "No.",
        );
        assert_eq!(
            frame_result(frame, 2, &Err(why.into())),
            msg(
                r#"{"t":"result","id":2,"refusal":{"class":"forbidden","reason":"undeclared","message":"No.","stage":"handler"}}"#
            )
        );
    }

    #[test]
    fn a_frame_asks_for_a_run_as_its_sdk_writes_it() {
        let read = |text: &str| FromFrame::read(&RawValue::from_string(text.to_owned()).unwrap());
        // `cyfr.invoke("r:local.http:2.0.4", "api#fetch", { url })`, as
        // `web/prism/sdk/src/cyfr.ts` posts it and the kernel carries it.
        let Some(FromFrame::Invoke(asked)) = read(
            r#"{"t":"invoke","id":1,"ref":"r:local.http:2.0.4","fn":"api#fetch","args":{"url":"https://wttr.in/"}}"#,
        ) else {
            panic!("a run is asked for")
        };
        assert_eq!((asked.id, &*asked.reagent), (1, "r:local.http:2.0.4"));
        assert_eq!(asked.function, "api#fetch");
        assert_eq!(asked.args.get(), r#"{"url":"https://wttr.in/"}"#);
        for text in [
            r#"{"t":"invoke","id":1,"ref":"r:a.b:1","args":{}}"#,
            r#"{"t":"invoke","id":1,"ref":"r:a.b:1","fn":"f","args":{},"frame":"x"}"#,
            r#"{"t":"request","id":1}"#,
            r#"{"t":"request","id":1,"operation":"a.b","args":{},"confirmation":"card_1"}"#,
            r#"{"t":"tell"}"#,
            r#"{"t":"tell","value":1,"to":"frm_1"}"#,
            "null",
        ] {
            assert!(read(text).is_none(), "{text}");
        }
    }

    #[test]
    fn a_frame_asks_its_person_and_tells_its_neighbours() {
        let read = |text: &str| FromFrame::read(&RawValue::from_string(text.to_owned()).unwrap());
        let asked = r#"{"t":"request","id":4,"operation":"message.send","args":{"body":"Hi"}}"#;
        let Some(FromFrame::Request(asked)) = read(asked) else {
            panic!("its person is asked")
        };
        assert_eq!((asked.id, &*asked.operation), (4, "message.send"));
        assert_eq!(asked.args.get(), r#"{"body":"Hi"}"#);
        let Some(told) = read(r#"{"t":"tell","value":{"cursor":[1,2]}}"#) else {
            panic!("the others are told")
        };
        assert_eq!(told.id(), None);
        let FromFrame::Tell(told) = told else {
            panic!("the others are told")
        };
        let frame = FrameId::mint(1, [2; 10]);
        let msg = |msg: &str| format!(r#"{{"t":"frame","frame_id":"{frame}","msg":{msg}}}"#);
        let from = PersonId::mint(1, [3; 10]);
        assert_eq!(
            frame_told(frame, &told.value, from, "2026-12-10T09:32:00.000Z", 7),
            msg(&format!(
                r#"{{"t":"told","value":{{"cursor":[1,2]}},"from":"{from}","at":"2026-12-10T09:32:00.000Z","revision":7}}"#
            ))
        );
        // That its person is asked, by a name nobody answers a card by.
        let request = Reference::of("card_1");
        assert_eq!(
            frame_requested(frame, 4, request),
            msg(&format!(
                r#"{{"t":"event","id":4,"event":{{"requested":"{request}"}}}}"#
            ))
        );
        assert_eq!(frame_closed(frame), msg(r#"{"t":"closed"}"#));
        // What its person decided, and nothing of what was done.
        assert_eq!(
            frame_decided(frame, 4, true),
            msg(r#"{"t":"result","id":4,"ok":{"approved":{}}}"#)
        );
        assert_eq!(
            frame_decided(frame, 4, false),
            msg(r#"{"t":"result","id":4,"ok":{"cancelled":{}}}"#)
        );
    }
    #[test]
    fn a_page_asks_in_the_words_of_the_sdk_and_in_no_others() {
        let read = |text: &str| FromFrame::read(&RawValue::from_string(text.to_owned()).unwrap());
        for (text, id) in [
            (
                r#"{"t":"sub","id":1,"stream":"frame.state","subject":null}"#,
                Some(1),
            ),
            (
                r#"{"t":"sub","id":2,"stream":"feed.results","subject":"btc"}"#,
                Some(2),
            ),
            (r#"{"t":"unsub","id":2}"#, None),
            (
                r#"{"t":"put","id":3,"key":"a","value":null,"base":0,"send":false}"#,
                Some(3),
            ),
            (r#"{"t":"prefs","id":4,"document":{},"base":1}"#, Some(4)),
            (
                r#"{"t":"card","id":6,"acts":[{"card":"1","act":"dismiss"}]}"#,
                Some(6),
            ),
            (
                r#"{"t":"open_link","id":7,"card":"1","revision":1,"url":"https://a.example/"}"#,
                Some(7),
            ),
        ] {
            let read = read(text).unwrap_or_else(|| panic!("{text}"));
            assert_eq!(read.id(), id, "{text}");
        }
        for text in [
            r#"{"t":"sub","id":1,"stream":"frame.state","subject":null,"cursor":1}"#,
            r#"{"t":"sub","stream":"frame.state","subject":null}"#,
            r#"{"t":"unsub"}"#,
            r#"{"t":"put","id":3,"key":"a","value":1,"base":-1,"send":false}"#,
            r#"{"t":"put","id":3,"key":"a","value":1,"base":0}"#,
            r#"{"t":"put","id":3,"key":"a","value":1,"base":0,"send":false,"thread":"thr_1"}"#,
            r#"{"t":"prefs","id":4,"document":{},"base":1,"entry":"t:local.a"}"#,
            r#"{"t":"card","acts":[]}"#,
            r#"{"t":"card","id":6,"acts":[{"card":"1","act":"erase"}]}"#,
            r#"{"t":"card","id":6,"acts":[{"card":"1","act":"dismiss","base":1}]}"#,
            r#"{"t":"card","id":6,"acts":[{"card":"1","act":"answer","question":"q","words":null}]}"#,
            r#"{"t":"card","id":6,"acts":[{"card":"1","act":"change","set":{"title":null},"base":1}]}"#,
            r#"{"t":"card","id":6,"acts":[{"card":"1","act":"change","set":{"mark":"done"},"base":1}]}"#,
            r#"{"t":"action","id":5,"name":"refresh","args":{}}"#,
        ] {
            assert!(read(text).is_none(), "{text}");
        }
    }

    #[test]
    fn an_act_is_written_as_the_catalog_has_it() {
        let text = r#"{"t":"card","id":6,"acts":[
            {"card":"1","act":"answer","question":"q","picked":[0,2],"words":"Friday"},
            {"card":"2","act":"dismiss"},
            {"card":"3","act":"change","set":{"title":"A","params":{"n": 1.50}},"base":4}]}"#;
        let read = FromFrame::read(&RawValue::from_string(text.to_owned()).unwrap());
        let Some(FromFrame::Cards(cards)) = read else {
            panic!("cards")
        };
        assert_eq!(
            serde_json::to_string(&cards.acts).unwrap(),
            concat!(
                r#"[{"answer":{"card":"1","question":"q","picked":[0,2],"words":"Friday"}},"#,
                r#"{"dismiss":{"card":"2"}},"#,
                r#"{"change":{"card":"3","set":{"title":"A","params":"{\"n\": 1.50}"},"base":4}}]"#
            )
        );
    }

    #[test]
    fn a_page_hears_of_a_stream_as_the_sdk_reads_it() {
        let frame = FrameId::mint(1, [2; 10]);
        let msg = |event: &str| {
            let event = format!(r#"{{"t":"event","id":1,"event":{event}}}"#);
            format!(r#"{{"t":"frame","frame_id":"{frame}","msg":{event}}}"#)
        };
        let says = |streamed| frame_streamed(frame, 1, streamed);
        assert_eq!(says(Streamed::Subscribed), msg(r#"{"type":"subscribed"}"#));
        let item = Streamed::Item {
            stream: "frame.state",
            data: object([("key", "a".into())]),
        };
        assert_eq!(
            says(item),
            msg(
                r#"{"data":{"key":"a"},"id":null,"stream":"frame.state","subject":null,"type":"event"}"#
            )
        );
        let at = "2026-12-10T09:31:00.500Z";
        assert_eq!(
            says(Streamed::Snapshot { at, revision: 15 }),
            msg(r#"{"at":"2026-12-10T09:31:00.500Z","revision":15,"type":"snapshot"}"#)
        );
        assert_eq!(says(Streamed::Resync), msg(r#"{"type":"resync"}"#));
    }
}
