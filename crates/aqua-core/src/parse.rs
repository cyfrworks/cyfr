// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a call a brain asked for is a call of. Whatever a brain writes is
//! read here, and what does not read is refused: nothing of it is believed
//! before.

use prima::json::{self, Document, Members, Value};
use prima::model::Tool;
use prima::{Class, OpName, Reason, Refusal, Revision};

use crate::turn::{MAX_MESSAGE_CHARS, NewMessage, StateKey, ToolCall};

/// Says a line in the shared thread the turn was asked beside.
pub const SAY_ALOUD: &str = "say_aloud";
/// Places a thread card in the turn's own thread, or beside.
pub const PLACE_CARD: &str = "place_card";
/// Writes one key of the state of the thread's page, its own or beside.
pub const WRITE_FRAME_STATE: &str = "write_frame_state";

/// The most bytes a call's name, and the arguments of a call, may be.
pub const MAX_CALL_ID_BYTES: usize = 256;
pub const MAX_ARGS_BYTES: usize = 262_144;
/// The most a thread card holds, and the most it lets its person do.
pub const MAX_CARD_BYTES: usize = 16 * 1024;
pub const MAX_CARD_ACTS: usize = 8;
/// The most bytes one value of a page's state is.
pub const MAX_STATE_BYTES: usize = 3_072;

const MAX_NAME_BYTES: usize = 64;
const MAX_KEY_BYTES: usize = 128;

const NO_SUCH_TOOL: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("tool_not_found"),
    "There is no such tool.",
);
const MALFORMED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("arguments_malformed"),
    "The call's arguments do not read.",
);
const TOO_LONG: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("arguments_too_long"),
    "This is more than a call holds.",
);

/// What a call asks for, once it reads.
#[derive(Debug, Clone, PartialEq)]
pub enum Parsed {
    /// An operation of the catalog, by its name. The Gate decides it.
    Operation,
    Say {
        line: NewMessage,
    },
    Place {
        beside: bool,
        kind: String,
        acts: Vec<String>,
        content: Document,
    },
    Write {
        beside: bool,
        key: StateKey,
        value: Document,
        at_revision: Revision,
    },
}

/// Reads `call`. It answers for every text a brain could write: one that is
/// no call is refused, and nothing here fails otherwise.
pub fn parse(call: &ToolCall) -> Result<Parsed, Refusal> {
    let named = !call.id.0.is_empty() && call.id.0.len() <= MAX_CALL_ID_BYTES;
    if !named || call.id.0.chars().any(char::is_control) {
        return Err(MALFORMED);
    }
    if call.args.len() > MAX_ARGS_BYTES {
        return Err(TOO_LONG);
    }
    let args = call.document()?;
    let Some(args) = args.value().as_object() else {
        return Err(MALFORMED);
    };
    match call.operation.as_str() {
        SAY_ALOUD => say(args),
        PLACE_CARD => place(args),
        WRITE_FRAME_STATE => write(args),
        name => OpName::parse(name)
            .map(|_| Parsed::Operation)
            .ok_or(NO_SUCH_TOOL),
    }
}

/// Fails if `args` has a member that is none of `known`.
fn closed(args: &Members, known: &[&str]) -> Result<(), Refusal> {
    let unknown = args.iter().any(|(name, _)| !known.contains(&name));
    if unknown { Err(MALFORMED) } else { Ok(()) }
}

fn text<'a>(args: &'a Members, name: &str) -> Result<&'a str, Refusal> {
    args.get(name).and_then(Value::as_text).ok_or(MALFORMED)
}

/// Whether the turn writes beside its thread. Left out, it does not.
fn beside(args: &Members) -> Result<bool, Refusal> {
    args.get("beside")
        .map_or(Some(false), Value::as_bool)
        .ok_or(MALFORMED)
}

/// A value of the arguments as a document of its own, of at most `most`
/// bytes.
fn document(value: &Value, most: usize) -> Result<Document, Refusal> {
    let read = Document::parse(&json::write(value)).map_err(|_| MALFORMED)?;
    if read.bytes() > most {
        return Err(TOO_LONG);
    }
    Ok(read)
}

/// A short name of lower-case letters, digits, `_` and `-`.
fn is_name(text: &str) -> bool {
    let plain = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_' || b == b'-';
    (1..=MAX_NAME_BYTES).contains(&text.len()) && text.bytes().all(plain)
}

fn say(args: &Members) -> Result<Parsed, Refusal> {
    closed(args, &["body"])?;
    let body = text(args, "body")?;
    if body.trim().is_empty() {
        return Err(MALFORMED);
    }
    if body.chars().count() > MAX_MESSAGE_CHARS {
        return Err(TOO_LONG);
    }
    Ok(Parsed::Say {
        line: NewMessage {
            body: body.to_owned(),
        },
    })
}

fn place(args: &Members) -> Result<Parsed, Refusal> {
    closed(args, &["kind", "content", "acts", "beside"])?;
    let kind = text(args, "kind")?;
    let content = args.get("content").ok_or(MALFORMED)?;
    content.as_object().ok_or(MALFORMED)?;
    let acts = match args.get("acts") {
        None => Vec::new(),
        Some(acts) => {
            let acts = acts.as_list().ok_or(MALFORMED)?;
            let names = acts.iter().map(|it| it.as_text().map(str::to_owned));
            names.collect::<Option<Vec<_>>>().ok_or(MALFORMED)?
        }
    };
    let distinct = (1..acts.len()).all(|at| !acts[..at].contains(&acts[at]));
    if !is_name(kind)
        || acts.len() > MAX_CARD_ACTS
        || !acts.iter().all(|it| is_name(it))
        || !distinct
    {
        return Err(MALFORMED);
    }
    Ok(Parsed::Place {
        beside: beside(args)?,
        kind: kind.to_owned(),
        acts,
        content: document(content, MAX_CARD_BYTES)?,
    })
}

fn write(args: &Members) -> Result<Parsed, Refusal> {
    closed(args, &["key", "value", "at_revision", "beside"])?;
    let key = text(args, "key")?;
    let plain = |b: u8| b.is_ascii_alphanumeric() || b"_.:/-".contains(&b);
    if !(1..=MAX_KEY_BYTES).contains(&key.len()) || !key.bytes().all(plain) {
        return Err(MALFORMED);
    }
    let at = args.get("at_revision").and_then(Value::as_integer);
    Ok(Parsed::Write {
        beside: beside(args)?,
        key: StateKey(key.to_owned()),
        value: document(args.get("value").ok_or(MALFORMED)?, MAX_STATE_BYTES)?,
        at_revision: Revision(at.ok_or(MALFORMED)?),
    })
}

/// What a turn does itself, as a brain is told it: with `beside`, what
/// reaches the shared thread it was asked beside as well.
pub fn tools(beside: bool) -> Vec<Tool> {
    let tool = |name: &str, description: &str, parameters: &str| Tool {
        name: name.to_owned(),
        description: description.to_owned(),
        parameters: parameters.to_owned(),
    };
    let there = if beside {
        r#","beside":{"type":"boolean","description":"true: in the shared thread this was asked beside, where everyone seated there reads it"}"#
    } else {
        ""
    };
    let place = format!(
        r#"{{"type":"object","additionalProperties":false,"required":["kind","content"],"properties":{{"kind":{{"type":"string","description":"What kind of card it is, as a short name"}},"content":{{"type":"object","description":"What the card shows"}},"acts":{{"type":"array","items":{{"type":"string"}},"description":"What its reader may press, each a short name"}}{there}}}}}"#
    );
    let write = format!(
        r#"{{"type":"object","additionalProperties":false,"required":["key","value","at_revision"],"properties":{{"key":{{"type":"string"}},"value":{{"description":"Any JSON value; null removes the key"}},"at_revision":{{"type":"integer","description":"The revision of the key as you read it, or 0 for one that is new"}}{there}}}}}"#
    );
    let mut tools = vec![
        tool(
            PLACE_CARD,
            "Place a card in this thread: something to look at and press, which carries no \
             permission of its own.",
            &place,
        ),
        tool(
            WRITE_FRAME_STATE,
            "Write one key of the state of this thread's page. A conflict answers what stands \
             there now.",
            &write,
        ),
    ];
    if beside {
        tools.push(tool(
            SAY_ALOUD,
            "Say something in the shared thread this was asked beside, as your person's Aqua. \
             Everyone seated there reads it. Your person is asked first if it draws on what \
             someone there could not read.",
            r#"{"type":"object","additionalProperties":false,"required":["body"],"properties":{"body":{"type":"string"}}}"#,
        ));
    }
    tools
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::turn::CallId;

    fn call(operation: &str, args: &str) -> ToolCall {
        ToolCall {
            id: CallId("c1".to_owned()),
            operation: operation.to_owned(),
            args: args.to_owned(),
            provider: None,
        }
    }

    #[test]
    fn a_call_reads_as_what_it_asks_for() {
        assert_eq!(parse(&call("run.start", "{}")), Ok(Parsed::Operation));
        let said = parse(&call(SAY_ALOUD, r#"{"body":"Hello."}"#)).unwrap();
        assert!(matches!(said, Parsed::Say { line } if line.body == "Hello."));
        let placed = r#"{"kind":"poll","content":{"q":"Tea?"},"acts":["yes","no"],"beside":true}"#;
        let Parsed::Place {
            beside, kind, acts, ..
        } = parse(&call(PLACE_CARD, placed)).unwrap()
        else {
            panic!("a card")
        };
        assert_eq!((beside, kind.as_str(), acts.len()), (true, "poll", 2));
        let written = r#"{"key":"board/1","value":[1,2],"at_revision":3}"#;
        let Parsed::Write {
            beside,
            key,
            at_revision,
            ..
        } = parse(&call(WRITE_FRAME_STATE, written)).unwrap()
        else {
            panic!("a write")
        };
        assert_eq!(
            (beside, key.0.as_str(), at_revision),
            (false, "board/1", Revision(3))
        );
    }

    #[test]
    fn what_does_not_read_is_refused() {
        let long = format!(r#"{{"body":"{}"}}"#, "a".repeat(MAX_MESSAGE_CHARS + 1));
        let cases = [
            ("run.start", ""),
            ("run.start", "[]"),
            ("run.start", "{"),
            ("nothing", "{}"),
            ("Run.Start", "{}"),
            ("", "{}"),
            (SAY_ALOUD, "{}"),
            (SAY_ALOUD, r#"{"body":" "}"#),
            (SAY_ALOUD, r#"{"body":"a","thread":"x"}"#),
            (SAY_ALOUD, &long),
            (PLACE_CARD, r#"{"kind":"Poll","content":{}}"#),
            (PLACE_CARD, r#"{"kind":"poll","content":[]}"#),
            (
                PLACE_CARD,
                r#"{"kind":"poll","content":{},"acts":["a","a"]}"#,
            ),
            (PLACE_CARD, r#"{"kind":"poll","content":{},"beside":"yes"}"#),
            (
                WRITE_FRAME_STATE,
                r#"{"key":"a b","value":1,"at_revision":0}"#,
            ),
            (WRITE_FRAME_STATE, r#"{"key":"a","value":1}"#),
            (WRITE_FRAME_STATE, r#"{"key":"a","at_revision":0}"#),
            (
                WRITE_FRAME_STATE,
                r#"{"key":"a","value":1,"at_revision":-1}"#,
            ),
        ];
        for (operation, args) in cases {
            assert!(parse(&call(operation, args)).is_err(), "{operation} {args}");
        }
        let unnamed = ToolCall {
            id: CallId(String::new()),
            ..call("run.start", "{}")
        };
        assert!(parse(&unnamed).is_err());
    }

    #[test]
    fn every_tool_a_turn_does_itself_is_told_with_a_schema_that_reads() {
        for beside in [false, true] {
            let tools = tools(beside);
            assert_eq!(tools.len(), if beside { 3 } else { 2 });
            for tool in tools {
                let schema = Document::parse(&tool.parameters).unwrap();
                assert!(schema.value().get("properties").is_some(), "{}", tool.name);
                // None is a name of the catalog, so none is taken for one.
                assert!(OpName::parse(&tool.name).is_none(), "{}", tool.name);
            }
        }
    }
}
