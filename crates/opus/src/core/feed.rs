// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a feed is bound to: one reagent's function with fixed arguments, how
//! often it runs, the shape its results hold to, and what a page may offer
//! beside them. `contracts/vectors/feed.json` holds what is one.

use prima::EntryRef;
use prima::entry::EntryKind;
use prima::json::{self, Members, Value, object};

use crate::core::shape::{Reads, Shape, Why, Wrong, member, only, wrong};

/// How often a feed runs, in minutes: every whole part of an hour.
const INTERVALS: [u64; 12] = [1, 2, 3, 4, 5, 6, 10, 12, 15, 20, 30, 60];
/// The most bytes arguments and results are written in.
const ARGS_BYTES: usize = 4_096;
const RESULT_BYTES: usize = 65_536;
const LABEL_CHARS: usize = 80;
const ACTION_LABEL_CHARS: usize = 40;
const NAME_BYTES: usize = 64;
const PICK_BYTES: usize = 63;
const ACTIONS: usize = 8;

/// A feed's binding, held to its grammar.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Binding {
    /// What a page reads the feed by.
    pub(crate) name: String,
    pub(crate) label: String,
    /// At no version.
    pub(crate) reference: EntryRef,
    pub(crate) function: String,
    /// The function's arguments by name.
    pub(crate) args: Value,
    pub(crate) minutes: u64,
    pub(crate) shape: Shape,
    actions: Vec<Action>,
}

/// What a page may offer beside a feed's result.
#[derive(Debug, Clone, PartialEq)]
struct Action {
    name: String,
    label: String,
    does: Does,
}

#[derive(Debug, Clone, PartialEq)]
enum Does {
    /// Runs the feed now.
    Refresh,
    /// Runs another function of its reagent. What a person picks is the
    /// argument `pick` names, which `args` leaves out.
    Run {
        function: String,
        args: Value,
        pick: Option<String>,
    },
}

/// The same as whoever types one is told it.
pub(crate) const NAMES: &str = "lowercase letters, digits and hyphens, such as page-title: at most 64, and not starting \
     with a hyphen.";

/// A lowercase letter or a digit, and then those and hyphens.
fn is_name(name: &str) -> bool {
    let word = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit();
    (1..=NAME_BYTES).contains(&name.len())
        && name.bytes().all(|b| word(b) || b == b'-')
        && !name.starts_with('-')
}

/// One of WIT's names: words with hyphens between them, each of letters of
/// one case and digits, and led by a letter.
fn is_label(label: &str) -> bool {
    label.split('-').all(|word| {
        let lower = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit();
        let upper = |b: u8| b.is_ascii_uppercase() || b.is_ascii_digit();
        word.starts_with(|c: char| c.is_ascii_alphabetic())
            && (word.bytes().all(lower) || word.bytes().all(upper))
    })
}

fn is_version(version: &str) -> bool {
    let rest = |text: &str| {
        let known = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-');
        !text.is_empty() && text.bytes().all(known)
    };
    let (version, build) = match version.split_once('+') {
        Some((version, build)) => (version, Some(build)),
        None => (version, None),
    };
    let (numbers, before) = match version.split_once('-') {
        Some((numbers, before)) => (numbers, Some(before)),
        None => (version, None),
    };
    let number = |part: &str| !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit());
    numbers.split('.').count() == 3
        && numbers.split('.').all(number)
        && before.is_none_or(rest)
        && build.is_none_or(rest)
}

/// Whether `name` is a function's canonical name: what exports it, `#` and
/// the function, or the function alone.
pub(crate) fn is_function(name: &str) -> bool {
    let interface = |name: &str| {
        let Some((package, rest)) = name.split_once('/') else {
            return is_label(name);
        };
        let (interface, version) = match rest.split_once('@') {
            Some((interface, version)) => (interface, Some(version)),
            None => (rest, None),
        };
        package.contains(':')
            && package.split(':').all(is_label)
            && is_label(interface)
            && version.is_none_or(is_version)
    };
    let (from, function) = match name.split_once('#') {
        Some((from, function)) => (Some(from), function),
        None => (None, name),
    };
    prima::entry::is_function_name(name) && from.is_none_or(interface) && is_label(function)
}

fn text(value: &Value) -> Reads<&str> {
    value.as_text().ok_or(Wrong::here(Why::Type))
}

fn named(value: &Value, is: impl FnOnce(&str) -> bool) -> Reads<String> {
    let text = text(value)?;
    if is(text) {
        Ok(text.to_owned())
    } else {
        wrong(Why::Name)
    }
}

fn labelled(value: &Value, most: usize) -> Reads<String> {
    let text = text(value)?;
    let shown = (1..=most).contains(&text.chars().count()) && !text.chars().any(char::is_control);
    if shown {
        Ok(text.to_owned())
    } else {
        wrong(Why::Text)
    }
}

fn args(value: &Value) -> Reads<Value> {
    if value.as_object().is_none() {
        wrong(Why::Type)
    } else if json::write(value).len() > ARGS_BYTES {
        wrong(Why::Size)
    } else {
        Ok(value.clone())
    }
}

/// A reagent, at no version and spelt as every reader spells it.
fn reference(value: &Value) -> Reads<EntryRef> {
    let text = text(value)?;
    let read = EntryRef::parse(text).ok().filter(|entry| {
        entry.kind == EntryKind::Reagent && entry.version().is_none() && entry.to_string() == text
    });
    read.ok_or(Wrong::here(Why::Reference))
}

fn interval(value: &Value) -> Reads<u64> {
    let Value::Integer(minutes) = value else {
        return wrong(Why::Type);
    };
    let minutes = minutes.as_u64().filter(|it| INTERVALS.contains(it));
    minutes.ok_or(Wrong::here(Why::Enum))
}

impl Action {
    fn read(value: &Value) -> Reads<Self> {
        let members = value.as_object().ok_or(Wrong::here(Why::Type))?;
        let known = ["name", "label", "kind", "function", "args", "pick"];
        only(members, &known)?;
        let name = member(members, "name", |it| named(it, is_name))?;
        let label = member(members, "label", |it| labelled(it, ACTION_LABEL_CHARS))?;
        let does = match member(members, "kind", text)? {
            "refresh" => {
                only(members, &known[..3])?;
                Does::Refresh
            }
            "run" => {
                let function = member(members, "function", |it| named(it, is_function))?;
                let args = member(members, "args", args)?;
                let pick = members.get("pick").map(|_| {
                    let taken = |name: &String| args.get(name).is_some();
                    member(members, "pick", |it| match named(it, is_argument)? {
                        name if taken(&name) => wrong(Why::Duplicate),
                        name => Ok(name),
                    })
                });
                let pick = pick.transpose()?;
                Does::Run {
                    function,
                    args,
                    pick,
                }
            }
            _ => return Err(Wrong::here(Why::Enum).within("kind")),
        };
        Ok(Self { name, label, does })
    }

    fn write(&self) -> Value {
        let mut members = Members::new();
        let mut put = |name: &str, value| members.insert(name.to_owned(), value);
        put("name", self.name.as_str().into());
        put("label", self.label.as_str().into());
        match &self.does {
            Does::Refresh => {
                put("kind", "refresh".into());
            }
            Does::Run {
                function,
                args,
                pick,
            } => {
                put("kind", "run".into());
                put("function", function.as_str().into());
                put("args", args.clone());
                if let Some(pick) = pick {
                    put("pick", pick.as_str().into());
                }
            }
        }
        Value::Object(members)
    }
}

/// The name of an argument somebody picks.
fn is_argument(name: &str) -> bool {
    let rest = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_';
    (1..=PICK_BYTES).contains(&name.len())
        && name.starts_with(|c: char| c.is_ascii_lowercase())
        && name.bytes().all(rest)
}

fn actions(value: &Value) -> Reads<Vec<Action>> {
    let items = value.as_list().ok_or(Wrong::here(Why::Type))?;
    if items.len() > ACTIONS {
        return wrong(Why::Range);
    }
    let mut read: Vec<Action> = Vec::new();
    for (at, item) in items.iter().enumerate() {
        let action = Action::read(item).and_then(|action| {
            if read.iter().any(|it| it.name == action.name) {
                return Err(Wrong::here(Why::Duplicate).within("name"));
            }
            Ok(action)
        });
        read.push(action.map_err(|it| it.within(&at.to_string()))?);
    }
    Ok(read)
}

impl Binding {
    /// What it runs, at `version` of its reagent, as a card says it.
    pub(crate) fn starts(&self, version: &EntryRef) -> String {
        format!("{} of {version}", self.function)
    }

    pub(crate) fn read(value: &Value) -> Reads<Self> {
        let members = value.as_object().ok_or(Wrong::here(Why::Type))?;
        let known = [
            "name",
            "label",
            "reference",
            "function",
            "args",
            "interval_minutes",
            "result_shape",
            "actions",
        ];
        only(members, &known)?;
        Ok(Self {
            name: member(members, "name", |it| named(it, is_name))?,
            label: member(members, "label", |it| labelled(it, LABEL_CHARS))?,
            reference: member(members, "reference", reference)?,
            function: member(members, "function", |it| named(it, is_function))?,
            args: member(members, "args", args)?,
            minutes: member(members, "interval_minutes", interval)?,
            shape: member(members, "result_shape", Shape::read)?,
            actions: member(members, "actions", actions)?,
        })
    }

    /// The one document that says it.
    pub(crate) fn write(&self) -> Value {
        let actions = self.actions.iter().map(Action::write).collect();
        object([
            ("name", self.name.as_str().into()),
            ("label", self.label.as_str().into()),
            ("reference", self.reference.to_string().as_str().into()),
            ("function", self.function.as_str().into()),
            ("args", self.args.clone()),
            ("interval_minutes", self.minutes.into()),
            ("result_shape", self.shape.write()),
            ("actions", Value::List(actions)),
        ])
    }

    /// The five fields it runs by, in UTC: at every whole multiple of its
    /// interval in an hour.
    pub(crate) fn expression(&self) -> String {
        expression(self.minutes)
    }

    /// Whether the feed keeps `result`: it is no larger than one may be, and
    /// of its shape.
    pub(crate) fn takes(&self, result: &Value) -> Reads<()> {
        if json::write(result).len() > RESULT_BYTES {
            return wrong(Why::Size);
        }
        self.shape.holds(result)
    }
}

/// The five fields of an interval.
fn expression(minutes: u64) -> String {
    match minutes {
        60 => "0 * * * *".to_owned(),
        _ => format!("*/{minutes} * * * *"),
    }
}

#[cfg(test)]
mod tests {
    use prima::testkit::{cases, integer, text, vectors};

    use super::*;
    use crate::core::fire::{Cron, Due, next};

    /// The contract has the numbers, and what the code holds a name to is them.
    #[test]
    fn a_name_is_as_long_as_the_contract_lets_it_be() {
        use crate::ops::{FeedSetArgs, RunStartArgs};
        use serde_json::json;
        let run = |function: usize| {
            let args =
                json!({ "entry": "r:local.a", "function": "f".repeat(function), "input": {} });
            prima::op::read::<RunStartArgs>(&args.to_string()).is_ok()
        };
        let feed = |name: usize, function: usize| {
            let args = json!({
                "name": "n".repeat(name), "label": "A", "entry": "r:local.a", "shape": {},
                "function": "f".repeat(function), "input": {}, "every_minutes": 5,
            });
            prima::op::read::<FeedSetArgs>(&args.to_string()).is_ok()
        };
        let most = prima::entry::MAX_FUNCTION_CHARS;
        assert_eq!((run(most), run(most + 1)), (true, false));
        assert!(feed(NAME_BYTES, most));
        assert!(!feed(NAME_BYTES + 1, most) && !feed(NAME_BYTES, most + 1));
        assert!(is_name(&"n".repeat(NAME_BYTES)) && !is_name(&"n".repeat(NAME_BYTES + 1)));
    }

    fn value(of: &serde_json::Value) -> Value {
        json::read(of.to_string().as_bytes()).unwrap()
    }

    fn expected(case: &serde_json::Value) -> (&str, &str) {
        (text(&case["path"]), text(&case["reason"]))
    }

    fn met(wrong: &Wrong) -> (&str, &str) {
        (wrong.at.as_str(), wrong.why.said().0)
    }

    fn at(index: &serde_json::Value) -> usize {
        usize::try_from(integer(index)).unwrap()
    }

    #[test]
    fn a_feed_is_bound_and_keeps_a_result_as_its_grammar_says() {
        let vectors = vectors("feed");
        // A feed is known by its standing and its stream says what
        // `contracts/catalog/feed.yaml` has it say, so neither an id of its
        // own nor another envelope is read here.
        vectors.assert_sections(
            &[
                "intervals",
                "args_max_bytes",
                "result_max_bytes",
                "reasons",
                "bindings",
                "inputs",
                "crons",
                "results",
                "bounds",
                "outputs",
            ],
            &["binding_ids", "envelopes"],
        );
        let intervals = vectors.cases("intervals").iter().map(integer);
        assert_eq!(intervals.collect::<Vec<_>>(), INTERVALS);
        assert_eq!(vectors.section("args_max_bytes"), ARGS_BYTES);
        assert_eq!(vectors.section("result_max_bytes"), RESULT_BYTES);
        // There is no value that cannot be written as JSON.
        let mut reasons: Vec<_> = Why::ALL.iter().map(|why| why.said().0).collect();
        reasons.push("json");
        reasons.sort_unstable();
        let listed = vectors.section("reasons").as_object().unwrap();
        assert_eq!(listed.keys().collect::<Vec<_>>(), reasons);

        let given = vectors.section("bindings");
        let bindings: Vec<Binding> = cases(&given["valid"])
            .iter()
            .map(|case| {
                let read = Binding::read(&value(&case["binding"])).unwrap();
                assert_eq!(read.write(), value(&case["json"]));
                assert_eq!(Binding::read(&read.write()), Ok(read.clone()));
                read
            })
            .collect();
        for case in cases(&given["invalid"]) {
            let refused = Binding::read(&value(&case["binding"])).unwrap_err();
            assert_eq!(met(&refused), expected(case), "{}", case["why"]);
        }

        // What runs is the function with its arguments, a picked one among
        // them.
        for case in vectors.cases("inputs") {
            let binding = &bindings[at(&case["binding"])];
            let (function, mut args) = match case.get("action") {
                None => (&binding.function, binding.args.clone()),
                Some(action) => match &binding.actions[at(action)].does {
                    Does::Run {
                        function,
                        args,
                        pick,
                    } => {
                        assert_eq!(pick.is_some(), case.get("pick").is_some());
                        (function, args.clone())
                    }
                    Does::Refresh => panic!("a refresh runs what the feed does"),
                },
            };
            if let (Some(picked), Some(action), Value::Object(args)) =
                (case.get("pick"), case.get("action"), &mut args)
                && let Does::Run {
                    pick: Some(pick), ..
                } = &binding.actions[at(action)].does
            {
                args.insert(pick.clone(), text(picked).into());
            }
            let input = object([("function", function.as_str().into()), ("args", args)]);
            assert_eq!(input, value(&case["input"]), "{}", case["why"]);
        }

        for (case, minutes) in vectors.cases("crons").iter().zip(INTERVALS) {
            assert_eq!(integer(&case["interval_minutes"]), minutes);
            assert_eq!(expression(minutes), text(&case["cron"]));
            let binding = Binding {
                minutes,
                ..bindings[0].clone()
            };
            // Of an hour that begins, it is the first of the next part of it.
            let due = Cron::read(&binding.expression(), 0).map(Due::Cron);
            let next = next(&due.unwrap(), 3_600_000);
            assert_eq!(next, Some(3_600_000 + minutes * 60_000));
        }

        for case in vectors.cases("results") {
            let binding = &bindings[at(&case["binding"])];
            for result in cases(&case["valid"]) {
                assert_eq!(binding.takes(&value(result)), Ok(()));
            }
            for case in cases(&case["invalid"]) {
                let refused = binding.takes(&value(&case["result"])).unwrap_err();
                assert_eq!(met(&refused), expected(case), "{}", case["why"]);
            }
        }
        let outputs = vectors.section("outputs");
        for case in cases(&outputs["rows"]) {
            let taken = bindings[at(&outputs["binding"])].takes(&value(&case["output"]));
            match case.get("refused") {
                Some(refused) => assert_eq!(met(&taken.unwrap_err()), expected(refused)),
                None => {
                    assert_eq!(taken, Ok(()));
                    assert_eq!(value(&case["accepted"]), value(&case["output"]));
                }
            }
        }
        bounds(vectors.section("bounds"), given, &bindings);
    }

    /// At the most bytes each may have, and at one more.
    fn bounds(bounds: &serde_json::Value, given: &serde_json::Value, bindings: &[Binding]) {
        let index = at(&bounds["binding"]);
        let binding = &bindings[index];
        let sized = |case: &serde_json::Value, member: &str| {
            let value = value(&case[member]);
            assert_eq!(json::write(&value).len(), at(&case["bytes"]));
            value
        };
        for case in cases(&bounds["results"]["valid"]) {
            assert_eq!(binding.takes(&sized(case, "result")), Ok(()));
        }
        for case in cases(&bounds["results"]["invalid"]) {
            let result = sized(case, "result");
            assert_eq!(met(&binding.takes(&result).unwrap_err()), expected(case));
            // What the size is told before.
            let shape = binding.shape.holds(&result);
            match case.get("shape_refusal") {
                Some(refused) => assert_eq!(met(&shape.unwrap_err()), expected(refused)),
                None => assert_eq!(shape, Ok(())),
            }
        }
        let with = |args: Value| {
            let binding = value(&given["valid"][index]["binding"]);
            let mut binding = binding.as_object().unwrap().clone();
            binding.insert("args".to_owned(), args);
            Binding::read(&Value::Object(binding))
        };
        for case in cases(&bounds["args"]["valid"]) {
            assert!(with(sized(case, "args")).is_ok());
        }
        for case in cases(&bounds["args"]["invalid"]) {
            let refused = with(sized(case, "args")).unwrap_err();
            assert_eq!(met(&refused), expected(case));
        }
    }

    #[test]
    fn a_functions_name_is_one_the_component_model_has() {
        for name in [
            "status",
            "api#quote",
            "api#read-text",
            "local:markets/api#quote",
            "model:chat/chat@1.0.0#chat",
            "a:b:c/d@1.0.0-rc.1+build.5#HTTP-get2",
        ] {
            assert!(is_function(name), "{name}");
        }
        for name in [
            "",
            "#quote",
            "api#",
            "api#read_text",
            "api#Read",
            "api#read--text",
            "2d#read",
            "local/api#quote",
            "local:markets/api@1.0#quote",
            "local:markets/api@1.0.0-#quote",
            "api#quote#more",
            "api# quote",
        ] {
            assert!(!is_function(name), "{name}");
        }
    }
}
