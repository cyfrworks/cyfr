// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The frames of `/sync` (`contracts/vectors/sync_wire.json`), each one JSON
//! object whose `t` says what it is: a kernel's calls and their answers
//! (`contracts/vectors/rejection.json`), its streams with their credit and
//! cursors, and what passes between a home and an open tincture's frame.

use arca::WallTime;
use prima::json::Value;
use prima::{Activation, CardId, FrameId, GateRejection, OpName, Seq};
use sanctum::{Outcome, RawCall, Session};
use serde::de::IgnoredAny;
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;

/// The one version of this protocol.
pub const VERSION: u64 = 1;

/// What a kernel is told first, once it is known who it is of.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "t", rename = "ready")]
pub struct Ready {
    pub activation: Activation,
    /// None for whoever carries a chat, which has no session.
    #[serde(flatten)]
    pub session: Option<OfSession>,
}

/// What a kernel is told besides that has a session: all of it, or none.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct OfSession {
    /// When its session ends by itself.
    pub session_expires: WallTime,
    /// The bundle it loads the application from.
    pub app: String,
}

impl Ready {
    pub fn of(activation: Activation, session: Option<&Session>, app: &str) -> Self {
        let session = session.map(|session| OfSession {
            session_expires: session.expires_at(),
            app: app.to_owned(),
        });
        Self {
            activation,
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
    #[serde(
        default,
        deserialize_with = "prima::op::present",
        skip_serializing_if = "Option::is_none"
    )]
    pub idem: Option<String>,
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
            idem: self.idem,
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
    #[serde(rename = "resume")]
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
            "pong" => Self::Pong,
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

/// What a frame's message asks.
pub enum FromFrame {
    Invoke(Invoke),
    /// Its kernel closed it.
    Close,
}

impl FromFrame {
    pub fn read(msg: &RawValue) -> Option<Self> {
        match kind(msg.get())?.as_str() {
            "invoke" => serde_json::from_str(msg.get()).ok().map(Self::Invoke),
            "close" => Some(Self::Close),
            _ => None,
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

/// What a frame hears of the run its message `id` started.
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
        let expires = session.expires_at().0;
        assert_eq!(
            Ready::of(activation, Some(session), "abc").write(),
            format!(
                r#"{{"t":"ready","activation":"{activation}","session_expires":{expires},"app":"abc"}}"#
            )
        );
        assert_eq!(
            Ready::of(activation, None, "abc").write(),
            format!(r#"{{"t":"ready","activation":"{activation}"}}"#)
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
                session_expires: WallTime(integer(&reads["session_expires"])),
                app: app.to_owned(),
            });
            let activation = Activation::parse(text(&reads["activation"])).unwrap();
            let ready = Ready {
                activation,
                session,
            };
            assert_eq!(ready.write(), text(&case["frame"]), "{}", case["why"]);
        }
        let chats = homes.iter().filter(|case| case["reads"]["app"].is_null());
        assert_eq!((homes.len(), chats.count()), (3, 1));
    }

    #[test]
    fn a_frame_that_is_no_call_does_not_read() {
        for text in [
            r#"{"t":"sub","id":1,"op":"a.b","args":{}}"#,
            r#"{"id":1,"op":"a.b","args":{}}"#,
            r#"{"t":"call","id":1,"op":"a.b","args":{},"card":"x"}"#,
            r#"{"t":"call","id":1,"op":"a.b","args":{},"confirmation":"ent_1"}"#,
            r#"{"t":"call","id":1,"op":"a.b","args":{},"confirmation":null}"#,
            r#"["call",1,"a.b",{}]"#,
        ] {
            assert!(serde_json::from_str::<Call>(text).is_err(), "{text}");
        }
        let nameless = r#"{"t":"call","id":1,"op":"nothing","args":{}}"#;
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
            "null",
        ] {
            assert!(read(text).is_none(), "{text}");
        }
    }
}
