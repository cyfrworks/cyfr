// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The arguments of the host calls that `prima::locus::host_api` leaves to
//! whoever answers them. Each is read whole: a member it does not have, and
//! one of another kind, is no call.

use prima::b64;
use prima::digest::Digest;
use prima::json::{Members, Value};
use prima::locus::recipient::Vouched;

use crate::core::storage::Act;

/// The most characters of a name a guest asks something by.
const MAX_NAME_BYTES: usize = 256;
/// The most operator events one report has.
const MAX_REPORT_EVENTS: usize = 64;

/// Exactly these members.
fn only<const N: usize>(args: &Members, names: [&str; N]) -> Option<()> {
    (args.len() == N && names.iter().all(|name| args.contains_key(name))).then_some(())
}

fn text<'a>(args: &'a Members, name: &str) -> Option<&'a str> {
    args.get(name)?.as_text()
}

/// A name of a field, a provider or a child, as its guest or its runner
/// gives one: something, and no control character.
fn name(args: &Members, member: &str) -> Option<String> {
    let name = text(args, member)?;
    let named = (1..=MAX_NAME_BYTES).contains(&name.len()) && !name.contains(char::is_control);
    named.then(|| name.to_owned())
}

/// A guarded call's number within its run, from 1.
fn ask_no(args: &Members) -> Option<u64> {
    let number = args.get("ask_no")?.as_integer();
    number.filter(|number| *number > 0)
}

/// What a runner asks to be shown, and the key it reads that by.
#[derive(Clone)]
pub(crate) struct Showing {
    pub(crate) ask_no: u64,
    /// As its guest named it.
    pub(crate) named: String,
    /// Its own, with the word of its Locus. Neither is the home's to judge:
    /// the teller does, before it seals to it.
    pub(crate) to: Vouched,
}

fn showing(args: &Members, member: &str) -> Option<Showing> {
    only(args, ["ask_no", member, "recipient"])?;
    let to = args.get("recipient")?.as_object()?;
    only(to, ["public_key", "signature"])?;
    let part = |name| text(to, name).map(str::to_owned);
    Some(Showing {
        ask_no: ask_no(args)?,
        named: name(args, member)?,
        to: Vouched {
            public_key: part("public_key")?,
            signature: part("signature")?,
        },
    })
}

/// `secret_get`: a field of a declared need.
pub(crate) fn read_secret_get(args: &Members) -> Option<Showing> {
    showing(args, "field")
}

/// `oauth_token`: a provider's access token.
pub(crate) fn read_oauth_token(args: &Members) -> Option<Showing> {
    showing(args, "provider")
}

/// `question_ask`: what a reagent asks its person leave for.
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct Request {
    pub(crate) ask_no: u64,
    pub(crate) action: String,
    pub(crate) summary: String,
    pub(crate) operation: String,
}

pub(crate) fn read_question_ask(args: &Members) -> Option<Request> {
    only(args, ["action", "ask_no", "operation", "summary"])?;
    let said = |name| text(args, name).map(str::to_owned);
    Some(Request {
        ask_no: ask_no(args)?,
        action: said("action")?,
        summary: said("summary")?,
        operation: said("operation")?,
    })
}

/// `question_wait`: the number that is waited on, and for how long.
pub(crate) fn read_question_wait(args: &Members) -> Option<(u64, u64)> {
    only(args, ["ask_no", "max_wait_ms"])?;
    Some((ask_no(args)?, args.get("max_wait_ms")?.as_integer()?))
}

/// `storage`: one act on one path, with a file's contents where the act
/// brings some.
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct Stored {
    pub(crate) ask_no: u64,
    pub(crate) act: Act,
    pub(crate) path: String,
    pub(crate) contents: Option<Vec<u8>>,
    /// Of what a file still has to hold for the act to be done, where it is
    /// done to no other.
    pub(crate) was: Option<Digest>,
}

pub(crate) fn read_storage(args: &Members) -> Option<Stored> {
    let act = Act::from_name(text(args, "action")?)?;
    let was = match act {
        Act::Replace => Some(Digest::parse(text(args, "was")?).ok()?),
        _ => None,
    };
    let contents = if act.brings_contents() {
        Some(b64::decode_carried(text(args, "content")?)?)
    } else {
        None
    };
    // And no other member.
    let told = 3 + usize::from(contents.is_some()) + usize::from(was.is_some());
    (args.len() == told).then_some(())?;
    Some(Stored {
        ask_no: ask_no(args)?,
        act,
        path: text(args, "path")?.to_owned(),
        contents,
        was,
    })
}

/// `admit_child`: a reagent a guest runs, under the key its runner gave the
/// call.
#[derive(Clone, PartialEq)]
pub(crate) struct Child {
    pub(crate) key: String,
    pub(crate) reference: String,
    pub(crate) function: String,
    /// The function's arguments by name.
    pub(crate) args: Value,
    /// The need whose edge it is run through, where the guest names one.
    pub(crate) need: Option<String>,
    /// The name of a credential, with which any child is refused.
    pub(crate) connection: Option<String>,
}

pub(crate) fn read_admit_child(args: &Members) -> Option<Child> {
    let connection = args.get("connection").map(|name| name.as_text());
    let need = match args.get("need")? {
        Value::Null => None,
        need => Some(need.as_text()?.to_owned()),
    };
    let own = usize::from(connection.is_some());
    let child = Child {
        key: read_child_key(args)?,
        reference: text(args, "reference")?.to_owned(),
        function: text(args, "function")?.to_owned(),
        args: args.get("args")?.clone(),
        need,
        connection: match connection {
            Some(name) => Some(name?.to_owned()),
            None => None,
        },
    };
    (args.len() == 5 + own).then_some(child)
}

fn read_child_key(args: &Members) -> Option<String> {
    let key = text(args, "child_key")?;
    let is_key = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-');
    ((1..=128).contains(&key.len()) && key.bytes().all(is_key)).then(|| key.to_owned())
}

/// `release_child`: the key of a child its runner does not run.
pub(crate) fn read_release_child(args: &Members) -> Option<String> {
    only(args, ["child_key"])?;
    read_child_key(args)
}

/// `tool_call`: an operation of the home, by its family and its verb.
#[derive(Clone, PartialEq)]
pub(crate) struct Tool {
    pub(crate) name: String,
    pub(crate) action: String,
    pub(crate) args: Value,
}

pub(crate) fn read_tool_call(args: &Members) -> Option<Tool> {
    only(args, ["action", "args", "name"])?;
    Some(Tool {
        name: text(args, "name")?.to_owned(),
        action: text(args, "action")?.to_owned(),
        args: args.get("args")?.clone(),
    })
}

/// What a member of an operator event is.
enum Member {
    Count,
    Text,
    /// One of these words.
    Word(&'static [&'static str]),
    /// One of these words, or an HTTP status.
    Status(&'static [&'static str]),
}

/// An operator event there is: its name, what it measures and what it says.
type Told = (
    &'static str,
    &'static [(&'static str, Member)],
    &'static [(&'static str, Member)],
);

/// Every operator event there is (`runner_control.json`).
const ROSTER: [Told; 5] = [
    (
        "engine.authority_entered",
        &[],
        &[("execution_id", Member::Text), ("reference", Member::Text)],
    ),
    (
        "http.request",
        &[
            ("duration_ms", Member::Count),
            ("system_time", Member::Count),
        ],
        &[
            ("entry_ref", Member::Text),
            ("method", Member::Text),
            ("hostname", Member::Text),
            (
                "status",
                Member::Status(&["response_too_large", "timeout", "error"]),
            ),
        ],
    ),
    (
        "storage.call",
        &[("duration_ms", Member::Count)],
        &[
            ("entry_ref", Member::Text),
            ("action", Member::Text),
            ("status", Member::Word(&["ok", "error"])),
        ],
    ),
    (
        "invoke.run",
        &[("duration_ms", Member::Count)],
        &[("parent_execution_id", Member::Text)],
    ),
    (
        "invoke.tool",
        &[("duration_ms", Member::Count)],
        &[("parent_execution_id", Member::Text)],
    ),
];

impl Member {
    fn is(&self, value: &Value) -> bool {
        let one_of = |words: &[&str]| value.as_text().is_some_and(|it| words.contains(&it));
        match self {
            Self::Count => value.as_integer().is_some(),
            Self::Text => value.as_text().is_some_and(|it| it.len() <= MAX_NAME_BYTES),
            Self::Word(words) => one_of(words),
            Self::Status(words) => {
                let status = value.as_integer();
                one_of(words) || status.is_some_and(|it| (100..600).contains(&it))
            }
        }
    }
}

/// `report_events`: how many operator events a worker service hands on, each
/// one there is. A batch with any other is none.
pub(crate) fn read_report_events(args: &Members) -> Option<usize> {
    only(args, ["events"])?;
    let events = args.get("events")?.as_list()?;
    let whole = |members: &Value, declared: &[(&str, Member)]| {
        let members = members.as_object().filter(|it| it.len() == declared.len());
        members.is_some_and(|members| {
            let mut declared = declared.iter();
            declared.all(|(name, kind)| members.get(name).is_some_and(|value| kind.is(value)))
        })
    };
    let known = |event: &Value| {
        let event = event.as_object()?;
        only(event, ["measurements", "metadata", "name"])?;
        let named = text(event, "name")?;
        let (_, measures, says) = ROSTER.iter().find(|(name, ..)| *name == named)?;
        let read = whole(event.get("measurements")?, measures);
        (read && whole(event.get("metadata")?, says)).then_some(())
    };
    let all = events.len() <= MAX_REPORT_EVENTS && events.iter().all(|it| known(it).is_some());
    all.then_some(events.len())
}

#[cfg(test)]
mod tests {
    use prima::json;
    use prima::locus::host_api::{Callback, read_call};
    use prima::testkit::{text as said, vectors};

    use super::*;

    fn args(text: &str) -> Members {
        let Ok(Value::Object(members)) = json::read(text.as_bytes()) else {
            panic!("{text}")
        };
        members
    }

    fn reads(callback: Callback, args: &Members) -> Option<bool> {
        Some(match callback {
            Callback::OauthToken => read_oauth_token(args).is_some(),
            Callback::Storage => read_storage(args).is_some(),
            Callback::AdmitChild => read_admit_child(args).is_some(),
            Callback::ToolCall => read_tool_call(args).is_some(),
            Callback::ReleaseChild => read_release_child(args).is_some(),
            Callback::QuestionAsk => read_question_ask(args).is_some(),
            Callback::QuestionWait => read_question_wait(args).is_some(),
            Callback::SecretGet => read_secret_get(args).is_some(),
            _ => return None,
        })
    }

    /// Every call Prima leaves to be read here is read as the runner writes
    /// it, and none with a member more, one fewer or one of another kind.
    #[test]
    fn a_call_is_read_whole_or_not_at_all() {
        let mut read = Vec::new();
        for case in vectors("host_api").cases("calls") {
            let callback = Callback::from_name(said(&case["callback"])).unwrap();
            let args = read_call(callback, said(&case["body"]).as_bytes()).unwrap();
            let Some(is_read) = reads(callback, &args) else {
                continue;
            };
            assert!(is_read, "{callback:?}");
            read.push(callback);
            let mut more = args.clone();
            more.insert("more".to_owned(), Value::Null);
            assert_eq!(reads(callback, &more), Some(false), "{callback:?}");
            for name in args.names() {
                let mut fewer = args.clone();
                fewer.remove(name);
                assert_eq!(reads(callback, &fewer), Some(false), "{callback:?} {name}");
                // A function's arguments are looked at when it is admitted,
                // and `need` is none as `null`.
                if name == "args" {
                    continue;
                }
                let mut other = args.clone();
                other.insert(name.to_owned(), Value::Bool(true));
                assert_eq!(reads(callback, &other), Some(false), "{callback:?} {name}");
            }
        }
        assert_eq!(read.len(), 8);
    }

    #[test]
    fn a_write_brings_a_file_s_contents_and_nothing_else_does() {
        let with = r#"{"action":"ACT","ask_no":1,"content":"aGk=","path":"data/a"}"#;
        let without = r#"{"action":"ACT","ask_no":1,"path":"data/a"}"#;
        for act in Act::ALL.into_iter().filter(|act| *act != Act::Replace) {
            let of = |text: &str| read_storage(&args(&text.replace("ACT", act.name())));
            let brings = act.brings_contents();
            assert_eq!(of(with).is_some(), brings, "{act:?}");
            assert_eq!(of(without).is_some(), !brings, "{act:?}");
            let contents = brings.then(|| b"hi".to_vec());
            assert_eq!(of(with).and_then(|it| it.contents), contents);
        }
        let plain = with
            .replace("ACT", "write")
            .replace("aGk=", "not base64 at all");
        assert!(read_storage(&args(&plain)).is_none());
        assert!(read_storage(&args(&with.replace("ACT", "move"))).is_none());
        assert!(read_storage(&args(&with.replace("ACT", "write").replace(":1", ":0"))).is_none());
    }

    #[test]
    fn a_replace_names_what_the_file_held_and_nothing_else_does() {
        let was = Digest::of(b"it was");
        let with = format!(
            r#"{{"action":"ACT","ask_no":1,"content":"aGk=","path":"data/a","was":"{was}"}}"#
        );
        let of = |text: &str| read_storage(&args(text));
        let read = of(&with.replace("ACT", "replace")).unwrap();
        assert_eq!((read.was, read.contents), (Some(was), Some(b"hi".to_vec())));
        assert!(of(&with.replace("ACT", "write")).is_none());
        let bare = with.replace("ACT", "replace").replace("sha256:", "");
        assert!(of(&bare).is_none());
        let without = r#"{"action":"replace","ask_no":1,"content":"aGk=","path":"data/a"}"#;
        assert!(of(without).is_none());
        let empty = format!(r#"{{"action":"replace","ask_no":1,"path":"data/a","was":"{was}"}}"#);
        assert!(of(&empty).is_none());
    }

    #[test]
    fn a_report_is_of_the_events_there_are() {
        let vectors = vectors("host_api");
        assert_eq!(vectors.section("max_report_events"), MAX_REPORT_EVENTS);
        let report = vectors.section("events_report");
        let events = |body: &serde_json::Value| {
            read_call(Callback::ReportEvents, said(body).as_bytes()).unwrap()
        };
        let batch = events(&report["body"]);
        assert_eq!(read_report_events(&batch), Some(ROSTER.len()));
        let off = &report["off_roster"];
        assert_eq!(off["error"], "malformed");
        assert_eq!(read_report_events(&events(&off["body"])), None);
        // A body is read as what it was asked as alone.
        let body = said(&report["body"]).as_bytes();
        assert!(read_call(Callback::RunnerExited, body).is_err());

        let one = |event: &str, times: usize| {
            let events = vec![event; times].join(",");
            args(&format!(r#"{{"events":[{events}]}}"#))
        };
        let tool = r#"{"measurements":{"duration_ms":1},"metadata":{"parent_execution_id":"e"},"name":"invoke.tool"}"#;
        assert_eq!(read_report_events(&one(tool, 64)), Some(64));
        assert_eq!(read_report_events(&one(tool, 65)), None);
        for other in [
            tool.replace("invoke.tool", "invoke.other"),
            tool.replace(r#""duration_ms":1"#, r#""duration_ms":-1"#),
            tool.replace(r#""duration_ms":1"#, r#""duration_ms":"1""#),
            tool.replace(r#""duration_ms":1"#, ""),
            tool.replace(r#":"e""#, &format!(":\"{}\"", "e".repeat(257))),
        ] {
            assert_eq!(read_report_events(&one(&other, 1)), None, "{other}");
        }
    }

    /// The events are the ones the runner's own channel has.
    #[test]
    fn the_events_there_are_are_the_runner_s() {
        let events = vectors("runner_control").section("events");
        let named: Vec<_> = events["roster"].as_array().unwrap().iter().collect();
        assert_eq!(named.len(), ROSTER.len());
        for (declared, (name, measures, says)) in named.iter().zip(&ROSTER) {
            assert_eq!(declared["name"], *name);
            for (members, own) in [("measurements", measures), ("metadata", says)] {
                let members = declared[members].as_object().unwrap();
                assert_eq!(members.len(), own.len(), "{name}");
                for (member, kind) in *own {
                    let declared = &members[*member];
                    let words = |words: &[&str]| declared["one_of"] == serde_json::json!(words);
                    assert!(
                        match kind {
                            Member::Count => declared["type"] == "integer",
                            Member::Text => declared["type"] == "string",
                            Member::Word(of) => words(of) && declared.get("or").is_none(),
                            Member::Status(of) => words(of) && declared["or"] == "http_status",
                        },
                        "{name} {member}"
                    );
                }
            }
        }
    }
}
