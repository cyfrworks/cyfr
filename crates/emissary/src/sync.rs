// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The frames of `/sync` by which a call is made, answered and, where its
//! person has to sign for it, made again (`contracts/vectors/rejection.json`).

use arca::WallTime;
use prima::{Activation, CardId, FrameId, GateRejection, OpName};
use sanctum::{Outcome, RawCall, Session};
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;

/// What a kernel is told first, once its session is one.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "t", rename = "ready")]
pub struct Ready {
    pub activation: Activation,
    /// When its session ends by itself.
    pub session_expires: WallTime,
    /// The bundle it loads the application from.
    pub app: String,
}

impl Ready {
    pub fn of(activation: Activation, session: &Session, app: String) -> Self {
        Self {
            activation,
            session_expires: session.expires_at(),
            app,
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
            Ok(answer) => (Some(answer), None),
            Err(why) => (None, Some(why)),
        };
        Self { id, ok, refusal }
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
                (Some(answer), None) => Ok(to_raw_value(answer).unwrap()),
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
    fn a_kernel_is_told_when_its_session_ends() {
        let (me, _) = sanctum::testing::signed_in(sanctum::testing::people().seated[0]);
        let activation = Activation::mint(1, [1; 10]);
        let session = me.session().unwrap();
        let ready = Ready::of(activation, session, "abc".to_owned());
        assert_eq!(
            serde_json::to_value(&ready).unwrap(),
            serde_json::json!({
                "t": "ready", "activation": activation, "app": "abc",
                "session_expires": session.expires_at().0,
            })
        );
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
}
