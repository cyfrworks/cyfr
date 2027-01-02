// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The frames of `/sync` (`contracts/vectors/sync_wire.json`), each one JSON
//! object whose `t` says what it is: a kernel's calls and their answers
//! (`contracts/vectors/rejection.json`), and its streams with their credit
//! and cursors.

use arca::WallTime;
use prima::{
    Activation, CardId, Class, GateRejection, OpName, Reason, Refusal, Seq, SessionId, Stage,
};
use sanctum::{Outcome, RawCall, Session};
use serde::de::IgnoredAny;
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;

use crate::socket::MAX_SYNC_FRAME_BYTES;
use crate::{Release, kernel};

/// The one version of this protocol.
pub const VERSION: u64 = 1;

/// The bounds either end counts on, as the wire names them.
pub const LIMITS: [(&str, u64); 9] = [
    ("frame_bytes", MAX_SYNC_FRAME_BYTES as u64),
    ("streams", kernel::MAX_STREAMS as u64),
    ("calls", kernel::MAX_CALLS as u64),
    ("sockets", kernel::MAX_SOCKETS as u64),
    ("credit", kernel::MAX_CREDIT as u64),
    ("system_pending", crate::outbox::MAX_SYSTEM_PENDING as u64),
    ("hello_ms", kernel::HELLO_WITHIN.as_millis() as u64),
    ("ping_ms", kernel::PING_EVERY.as_millis() as u64),
    ("unanswered_pings", kernel::MAX_UNANSWERED as u64),
];

const TOO_LARGE: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("answer_too_large"),
    "The answer is too long to be sent.",
)
.at(Stage::Surface);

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
    /// The call of the Gate this is, or none when it names what is no
    /// operation's name.
    pub fn into_raw(self) -> Option<(OpName, RawCall)> {
        let CallTag::Call = self.t;
        let raw = RawCall {
            args: self.args.into(),
            idem: Some(self.idem),
            confirmation: self.confirmation,
            first_at: None,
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

/// One frame of a kernel's.
pub enum Said {
    Hello(Hello),
    Call(Call),
    Sub(Sub),
    Unsub(Unsub),
    Credit(Credit),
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
            "pong" => serde_json::from_str::<Bare>(text)
                .map(|_| Self::Pong)
                .ok()?,
            _ => return None,
        })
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

impl Ready {
    pub fn write(&self) -> String {
        written(self)
    }
}

impl Ret {
    /// It in one frame: an answer that none holds is refused.
    pub fn write(&self) -> String {
        let whole = written(self);
        if whole.len() <= MAX_SYNC_FRAME_BYTES {
            return whole;
        }
        written(&Self::of(self.id, Err(TOO_LARGE.into())))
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
            let (name, raw) = call.into_raw().unwrap();
            assert_eq!(name.as_str(), text(&case["op"]));
            assert_eq!(raw.args.get(), text(&case["args"]));
            assert_eq!(raw.idem.as_deref(), case["idem"].as_str());
            let card = raw.confirmation.map(|card| card.to_string());
            assert_eq!(card.as_deref(), case["confirmation"].as_str());
        }
    }

    /// The longest that fits goes out as it is, and one byte more as a refusal:
    /// an app takes a longer frame for a broken connection.
    #[test]
    fn an_answer_that_no_frame_holds_is_refused_in_one() {
        let around = r#"{"t":"ret","id":7,"ok":""}"#.len();
        for (letters, fits) in [
            (MAX_SYNC_FRAME_BYTES - around, true),
            (MAX_SYNC_FRAME_BYTES - around + 1, false),
        ] {
            let answer = to_raw_value(&"a".repeat(letters)).unwrap();
            let frame = Ret::of(7, Ok(answer.into())).write();
            assert!(frame.len() <= MAX_SYNC_FRAME_BYTES);
            let read: serde_json::Value = serde_json::from_str(&frame).unwrap();
            assert_eq!((&read["id"], read["ok"].is_string()), (&7.into(), fits));
            let reason = read["refusal"]["reason"].as_str();
            assert_eq!(reason, (!fits).then_some("answer_too_large"));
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
        assert!(call.into_raw().is_none());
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
    }
}
