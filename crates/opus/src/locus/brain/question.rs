// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a program asks its person while it works, and what a reply to it
//! may say.
//!
//! The words and the options are the program's own, in its order. Nothing
//! but the person answers one. No reply authorises a call of the home's own
//! tools: the Gate decides each of those.

use prima::json::{Members, Value};

use super::MAX_OPTIONS;
use super::value::{Detail, Id, Text};
use crate::locus::members::{Made, Record, Taken, Typed, records, unsaid, words};

words! {
    /// What a run of a program's own tool does, as its driver reads the
    /// tool.
    ToolKind {
        Read = "read",
        Edit = "edit",
        Run = "run",
        Search = "search",
        /// A read from the web.
        Fetch = "fetch",
        /// A tool the driver does not know.
        Other = "other",
    }

    /// What a question is.
    QuestionKind {
        Permission = "permission",
        Choice = "choice",
        Form = "form",
    }

    /// What an option is, as the program says it.
    Offered {
        AllowOnce = "allow_once",
        AllowAlways = "allow_always",
        RejectOnce = "reject_once",
        RejectAlways = "reject_always",
        Other = "other",
    }

    /// The types of a form's field.
    FieldType {
        String = "string",
        Number = "number",
        Integer = "integer",
        Boolean = "boolean",
        Enum = "enum",
        Enums = "enums",
    }

    /// What a string is to be spelled as.
    Format {
        /// One `@`, with a dot after it.
        Email = "email",
        /// With its scheme.
        Uri = "uri",
        /// `2026-12-22`.
        Date = "date",
        /// RFC 3339, with its offset.
        DateTime = "date-time",
    }

    /// What a reply does.
    OutcomeKind {
        Chosen = "chosen",
        Submitted = "submitted",
        Declined = "declined",
    }
}

/// One question. Its driver carries it once, under an id unique in its own
/// process.
#[derive(Clone, PartialEq)]
pub(crate) struct Question {
    pub(crate) id: Id,
    /// Whether the program documents a way to decline it beside its options.
    pub(crate) decline: bool,
    pub(crate) asks: Asks,
}

#[derive(Clone, PartialEq)]
pub(crate) enum Asks {
    /// Leave to run a tool of the program's own.
    Permission {
        text: Text,
        options: Vec<Choice>,
        /// The tool, where the program names it.
        about: Option<About>,
    },
    Choice {
        text: Text,
        options: Vec<Choice>,
    },
    Form(Form),
}

records! {
    /// An option of a question.
    Choice {
        id: Id,
        label: Text,
        is: Offered,
    }

    /// The program's own tool a permission is for.
    About {
        name: String,
        kind: ToolKind,
        detail: Option<Detail>,
    }

    /// An option of a field.
    Pick {
        value: Text,
        label: Text,
    }
}

#[derive(Clone, PartialEq)]
pub(crate) struct Form {
    /// What the program says beyond its fields, each of which says its own
    /// question as its title.
    pub(crate) text: Option<Text>,
    pub(crate) fields: Vec<Field>,
}

#[derive(Clone, PartialEq)]
pub(crate) struct Field {
    pub(crate) name: Id,
    pub(crate) title: Text,
    pub(crate) description: Option<Text>,
    pub(crate) required: bool,
    pub(crate) takes: Takes,
}

/// What a field's value is, within the limits the program documents.
#[derive(Clone, PartialEq)]
pub(crate) enum Takes {
    String {
        /// Whether the value is the person's secret, which no side keeps or
        /// logs.
        secret: bool,
        /// In characters.
        length: Limits<u64>,
        format: Option<Format>,
    },
    Number(Limits<Number>),
    Integer(Limits<Number>),
    Boolean,
    /// One of its options.
    One {
        options: Vec<Pick>,
        other: bool,
    },
    /// Several of its options.
    Several {
        options: Vec<Pick>,
        /// Whether it takes words of the person's own in place of an option.
        other: bool,
        count: Limits<u64>,
    },
}

/// A least and a most, each left open where the program says none.
#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) struct Limits<T> {
    pub(crate) least: Option<T>,
    pub(crate) most: Option<T>,
}

/// A number of JSON, whole or not.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Number(Value);

/// What a reply says to a question.
#[derive(Clone, PartialEq)]
pub(crate) enum Outcome {
    /// The option of this id.
    Chosen(Id),
    /// A form's values by its fields' names: a string, a number, a boolean,
    /// or a list of picks. One can be the person's secret, so they are
    /// written once and kept nowhere.
    Submitted(Members),
    Declined,
}

unsaid!(Question, Asks, Form, Field, Takes, Outcome);

/// Why a reply does not answer its question.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Unfit {
    /// The question offers no such answer.
    NotOffered,
    /// This field's value is not one it takes, or is required and not there.
    Field(Id),
}

impl Question {
    /// Whether `outcome` is an answer this question takes. It is the one
    /// place a person's values are held to a form.
    pub(crate) fn takes(&self, outcome: &Outcome) -> Result<(), Unfit> {
        let offered = |is_one: bool| is_one.then_some(()).ok_or(Unfit::NotOffered);
        match (outcome, &self.asks) {
            (Outcome::Declined, _) => offered(self.decline),
            (
                Outcome::Chosen(id),
                Asks::Permission { options, .. } | Asks::Choice { options, .. },
            ) => offered(options.iter().any(|option| option.id == *id)),
            (Outcome::Submitted(values), Asks::Form(form)) => form.takes(values),
            (Outcome::Chosen(_), Asks::Form(_)) | (Outcome::Submitted(_), _) => offered(false),
        }
    }
}

impl Form {
    fn takes(&self, values: &Members) -> Result<(), Unfit> {
        let is_field = |name: &str| self.fields.iter().any(|field| field.name.as_str() == name);
        if !values.names().all(is_field) {
            return Err(Unfit::NotOffered);
        }
        let fits = |field: &&Field| match values.get(field.name.as_str()) {
            Some(value) => field.takes.takes(value),
            None => !field.required,
        };
        match self.fields.iter().find(|field| !fits(field)) {
            Some(field) => Err(Unfit::Field(field.name.clone())),
            None => Ok(()),
        }
    }
}

impl Takes {
    fn takes(&self, value: &Value) -> bool {
        match self {
            Self::String { length, format, .. } => value.as_text().is_some_and(|text| {
                let characters = text.chars().count() as u64;
                length.hold(&characters) && format.is_none_or(|format| format.is_of(text))
            }),
            Self::Number(limits) => Number::of(value).is_some_and(|number| limits.hold(&number)),
            Self::Integer(limits) => {
                let whole = matches!(value, Value::Integer(_));
                whole && limits.hold(&Number(value.clone()))
            }
            Self::Boolean => value.as_bool().is_some(),
            Self::One { options, other } => is_pick(options, *other, value),
            Self::Several {
                options,
                other,
                count,
            } => value.as_list().is_some_and(|picks| {
                let once = |(at, pick): (usize, &Value)| !picks[..at].contains(pick);
                !picks.is_empty()
                    && count.hold(&(picks.len() as u64))
                    && picks.iter().all(|pick| is_pick(options, *other, pick))
                    && picks.iter().enumerate().all(once)
            }),
        }
    }
}

fn is_pick(options: &[Pick], other: bool, value: &Value) -> bool {
    value
        .as_text()
        .is_some_and(|text| other || options.iter().any(|option| option.value.as_str() == text))
}

impl<T: PartialOrd> Limits<T> {
    fn hold(&self, value: &T) -> bool {
        self.least.as_ref().is_none_or(|least| least <= value)
            && self.most.as_ref().is_none_or(|most| value <= most)
    }

    /// The limits, where the least is no more than the most.
    fn of(least: Option<T>, most: Option<T>) -> Option<Self> {
        let stands = match (&least, &most) {
            (Some(least), Some(most)) => least <= most,
            (None, _) | (_, None) => true,
        };
        stands.then_some(Self { least, most })
    }
}

impl Number {
    fn of(value: &Value) -> Option<Self> {
        let is_one = matches!(value, Value::Integer(_) | Value::Float(_));
        is_one.then(|| Self(value.clone()))
    }

    fn whole(&self) -> Option<i128> {
        if let Value::Integer(whole) = &self.0 {
            whole.as_str().parse().ok()
        } else {
            None
        }
    }

    fn nearest(&self) -> Option<f64> {
        match &self.0 {
            Value::Integer(whole) => whole.as_str().parse().ok(),
            Value::Float(float) => Some(float.get()),
            Value::Null | Value::Bool(_) | Value::Text(_) | Value::List(_) | Value::Object(_) => {
                None
            }
        }
    }
}

/// Two whole numbers compare exactly, and any others as doubles.
impl PartialOrd for Number {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        match (self.whole(), other.whole()) {
            (Some(one), Some(other)) => Some(one.cmp(&other)),
            (None, _) | (_, None) => self.nearest()?.partial_cmp(&other.nearest()?),
        }
    }
}

impl Typed for Number {
    fn read(value: Value) -> Option<Self> {
        Self::of(&value)
    }

    fn write(&self) -> Value {
        self.0.clone()
    }
}

impl Format {
    /// Whether `text` is spelled so.
    pub(crate) fn is_of(self, text: &str) -> bool {
        match self {
            Self::Email => is_email(text),
            Self::Uri => is_uri(text),
            Self::Date => is_date(text.as_bytes()),
            Self::DateTime => is_date_time(text.as_bytes()),
        }
    }
}

fn is_email(text: &str) -> bool {
    let Some((name, host)) = text.split_once('@') else {
        return false;
    };
    let dotted = |at: usize| at > 0 && at + 1 < host.len();
    !name.is_empty()
        && !host.contains('@')
        && !text.contains(char::is_whitespace)
        && host.match_indices('.').any(|(at, _)| dotted(at))
}

/// RFC 3986: a scheme, and no character that is not written `%XX`.
fn is_uri(text: &str) -> bool {
    let Some((scheme, rest)) = text.split_once(':') else {
        return false;
    };
    let in_scheme = |byte: u8| byte.is_ascii_alphanumeric() || b"+-.".contains(&byte);
    let bytes = rest.as_bytes();
    let stands = |(at, byte): (usize, &u8)| match byte {
        b'%' => {
            let digits = bytes.get(at + 1..at + 3);
            digits.is_some_and(|digits| digits.iter().all(u8::is_ascii_hexdigit))
        }
        byte => byte.is_ascii_alphanumeric() || b"-._~:/?#[]@!$&'()*+,;=".contains(byte),
    };
    scheme.starts_with(|first: char| first.is_ascii_alphabetic())
        && scheme.bytes().all(in_scheme)
        && bytes.iter().enumerate().all(stands)
}

/// The number the digits of `text` spell, where they are all digits.
fn digits(text: &[u8]) -> Option<u32> {
    let is_number = !text.is_empty() && text.iter().all(u8::is_ascii_digit);
    is_number.then(|| {
        let step = |number: u32, digit: &u8| number * 10 + u32::from(digit - b'0');
        text.iter().fold(0, step)
    })
}

/// A day there is, as `YYYY-MM-DD`.
fn is_date(text: &[u8]) -> bool {
    let &[y0, y1, y2, y3, b'-', m0, m1, b'-', d0, d1] = text else {
        return false;
    };
    let numbers = (
        digits(&[y0, y1, y2, y3]),
        digits(&[m0, m1]),
        digits(&[d0, d1]),
    );
    let (Some(year), Some(month), Some(day)) = numbers else {
        return false;
    };
    let is_leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
    let days = match month {
        2 => 28 + u32::from(is_leap),
        4 | 6 | 9 | 11 => 30,
        1..=12 => 31,
        _ => return false,
    };
    (1..=days).contains(&day)
}

/// A day, `T`, a time of it with any fraction of a second, and an offset.
fn is_date_time(text: &[u8]) -> bool {
    let Some((date, [b'T' | b't', time @ ..])) = text.split_at_checked(10) else {
        return false;
    };
    let clock = |hour: [u8; 2], minute: [u8; 2]| {
        digits(&hour).is_some_and(|hour| hour < 24)
            && digits(&minute).is_some_and(|minute| minute < 60)
    };
    let &[h0, h1, b':', m0, m1, b':', s0, s1, ref rest @ ..] = time else {
        return false;
    };
    let offset = match rest {
        [b'.', fraction @ ..] => {
            let digits = fraction.iter().take_while(|byte| byte.is_ascii_digit());
            let digits = digits.count();
            if digits == 0 {
                return false;
            }
            &fraction[digits..]
        }
        rest => rest,
    };
    let is_offset = match *offset {
        [b'Z' | b'z'] => true,
        [b'+' | b'-', h0, h1, b':', m0, m1] => clock([h0, h1], [m0, m1]),
        _ => false,
    };
    is_date(date)
        && clock([h0, h1], [m0, m1])
        && digits(&[s0, s1]).is_some_and(|second| second < 60)
        && is_offset
}

/// `items`, where there are 1 to `MAX_OPTIONS` and `key` names each once.
fn few<T, K: PartialEq>(items: Vec<T>, key: impl Fn(&T) -> &K) -> Option<Vec<T>> {
    let once = |(at, item): (usize, &T)| !items[..at].iter().any(|one| key(one) == key(item));
    let stands = (1..=MAX_OPTIONS).contains(&items.len()) && items.iter().enumerate().all(once);
    stands.then_some(items)
}

/// The options of a question, or of a field, each once.
fn options<T: Typed, K: PartialEq>(members: &mut Taken, key: impl Fn(&T) -> &K) -> Option<Vec<T>> {
    few(members.take("options")?, key)
}

fn flag(members: &mut Taken, name: &str) -> Option<bool> {
    members
        .take::<Option<bool>>(name)
        .map(Option::unwrap_or_default)
}

/// The limits `members` name as `least` and `most`.
fn limits<T: Typed + PartialOrd>(
    members: &mut Taken,
    [least, most]: [&str; 2],
) -> Option<Limits<T>> {
    Limits::of(members.take(least)?, members.take(most)?)
}

const LENGTH: [&str; 2] = ["min_length", "max_length"];
const VALUE: [&str; 2] = ["minimum", "maximum"];
const COUNT: [&str; 2] = ["min_items", "max_items"];

fn give_limits<T: Typed>(made: Made, limits: &Limits<T>, [least, most]: [&str; 2]) -> Made {
    made.with(least, &limits.least).with(most, &limits.most)
}

/// Each kind takes what may stand beside it, so that what may not is left
/// over.
impl Record for Question {
    fn take(members: &mut Taken) -> Option<Self> {
        let asks = match members.take("kind")? {
            QuestionKind::Permission => Asks::Permission {
                text: members.take("text")?,
                options: options(members, |it: &Choice| &it.id)?,
                about: members.take("about")?,
            },
            QuestionKind::Choice => Asks::Choice {
                text: members.take("text")?,
                options: options(members, |it: &Choice| &it.id)?,
            },
            QuestionKind::Form => {
                let form = Taken::of(members.take("form")?);
                Asks::Form(Form {
                    text: members.take("text")?,
                    fields: few(form.one("fields")?, |it: &Field| &it.name)?,
                })
            }
        };
        Some(Self {
            id: members.take("question")?,
            decline: members.take("decline")?,
            asks,
        })
    }

    fn give(&self, made: Made) -> Made {
        let made = made
            .with("question", &self.id)
            .with("decline", &self.decline);
        match &self.asks {
            Asks::Permission {
                text,
                options,
                about,
            } => made
                .with("kind", &QuestionKind::Permission)
                .with("text", text)
                .with("options", options)
                .with("about", about),
            Asks::Choice { text, options } => made
                .with("kind", &QuestionKind::Choice)
                .with("text", text)
                .with("options", options),
            Asks::Form(form) => made
                .with("kind", &QuestionKind::Form)
                .with("text", &form.text)
                .with(
                    "form",
                    &Members::from([("fields".to_owned(), form.fields.write())]),
                ),
        }
    }
}

impl Record for Field {
    fn take(members: &mut Taken) -> Option<Self> {
        let picks = |members: &mut Taken| options(members, |it: &Pick| &it.value);
        let takes = match members.take("type")? {
            FieldType::String => Takes::String {
                secret: flag(members, "secret")?,
                length: limits(members, LENGTH)?,
                format: members.take("format")?,
            },
            FieldType::Number => Takes::Number(limits(members, VALUE)?),
            FieldType::Integer => Takes::Integer(limits(members, VALUE)?),
            FieldType::Boolean => Takes::Boolean,
            FieldType::Enum => Takes::One {
                options: picks(members)?,
                other: flag(members, "other")?,
            },
            FieldType::Enums => Takes::Several {
                options: picks(members)?,
                other: flag(members, "other")?,
                count: limits(members, COUNT)?,
            },
        };
        Some(Self {
            name: members.take("name")?,
            title: members.take("title")?,
            description: members.take("description")?,
            required: flag(members, "required")?,
            takes,
        })
    }

    fn give(&self, made: Made) -> Made {
        let made = made
            .with("name", &self.name)
            .with("title", &self.title)
            .with("description", &self.description)
            .flag("required", self.required);
        match &self.takes {
            Takes::String {
                secret,
                length,
                format,
            } => {
                let made = made.with("type", &FieldType::String);
                let made = made.flag("secret", *secret).with("format", format);
                give_limits(made, length, LENGTH)
            }
            Takes::Number(limits) => {
                give_limits(made.with("type", &FieldType::Number), limits, VALUE)
            }
            Takes::Integer(limits) => {
                give_limits(made.with("type", &FieldType::Integer), limits, VALUE)
            }
            Takes::Boolean => made.with("type", &FieldType::Boolean),
            Takes::One { options, other } => made
                .with("type", &FieldType::Enum)
                .with("options", options)
                .flag("other", *other),
            Takes::Several {
                options,
                other,
                count,
            } => {
                let made = made.with("type", &FieldType::Enums);
                let made = made.with("options", options).flag("other", *other);
                give_limits(made, count, COUNT)
            }
        }
    }
}

impl Record for Outcome {
    fn take(members: &mut Taken) -> Option<Self> {
        Some(match members.take("outcome")? {
            OutcomeKind::Chosen => Self::Chosen(members.take("choice")?),
            OutcomeKind::Submitted => Self::Submitted(members.take("form")?),
            OutcomeKind::Declined => Self::Declined,
        })
    }

    fn give(&self, made: Made) -> Made {
        match self {
            Self::Chosen(option) => made
                .with("outcome", &OutcomeKind::Chosen)
                .with("choice", option),
            Self::Submitted(values) => made
                .with("outcome", &OutcomeKind::Submitted)
                .with("form", values),
            Self::Declined => made.with("outcome", &OutcomeKind::Declined),
        }
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    fn value(json: &serde_json::Value) -> Value {
        prima::json::read(json.to_string().as_bytes()).unwrap()
    }

    /// Whether a field that is `like` takes `answer`.
    fn takes(like: &serde_json::Value, answer: &serde_json::Value) -> bool {
        let mut field = json!({"name": "f", "title": "F"});
        for (name, member) in like.as_object().unwrap() {
            field[name] = member.clone();
        }
        let field = Field::read(value(&field)).unwrap();
        field.takes.takes(&value(answer))
    }

    #[test]
    fn a_value_is_taken_within_its_field_s_type_and_limits() {
        let options = json!([{"value": "s", "label": "S"}, {"value": "l", "label": "L"}]);
        let pick = |more: serde_json::Value| {
            let mut field = json!({"options": options});
            for (name, member) in more.as_object().unwrap() {
                field[name] = member.clone();
            }
            field
        };
        for (field, taken, refused) in [
            (
                json!({"type": "string", "min_length": 2, "max_length": 3}),
                // A character is one, however many bytes it takes.
                vec![json!("ab"), json!("ééé")],
                vec![json!("a"), json!("abcd"), json!(12), json!(null)],
            ),
            (
                json!({"type": "integer", "minimum": -1, "maximum": 2.5}),
                vec![json!(-1), json!(2)],
                vec![json!(-2), json!(3), json!(1.0), json!("1")],
            ),
            (
                json!({"type": "number", "minimum": 0.5}),
                vec![json!(0.5), json!(1), json!(1e300)],
                vec![json!(0.4), json!(0), json!("1"), json!(true)],
            ),
            (
                json!({"type": "boolean"}),
                vec![json!(true), json!(false)],
                vec![json!("true"), json!(0)],
            ),
            (
                pick(json!({"type": "enum"})),
                vec![json!("s")],
                vec![json!("m"), json!(["s"]), json!("S")],
            ),
            (
                pick(json!({"type": "enum", "other": true})),
                vec![json!("s"), json!("words of my own")],
                vec![json!(1)],
            ),
            (
                pick(json!({"type": "enums", "max_items": 2})),
                vec![json!(["s"]), json!(["l", "s"])],
                vec![json!([]), json!(["s", "s"]), json!(["m"]), json!("s")],
            ),
            (
                pick(json!({"type": "enums", "min_items": 2, "max_items": 2, "other": true})),
                vec![json!(["s", "mine"])],
                vec![json!(["s"]), json!(["s", "l", "mine"]), json!(["s", 1])],
            ),
        ] {
            for answer in taken {
                assert!(takes(&field, &answer), "{field} {answer}");
            }
            for answer in refused {
                assert!(!takes(&field, &answer), "{field} {answer}");
            }
        }
    }

    /// Whole numbers are compared as they are, past what a double holds.
    #[test]
    fn a_limit_is_exact_for_whole_numbers() {
        let field = json!({"type": "integer", "maximum": 9_007_199_254_740_992_u64});
        assert!(takes(&field, &json!(9_007_199_254_740_992_u64)));
        assert!(!takes(&field, &json!(9_007_199_254_740_993_u64)));
        let long = format!("1{}", "0".repeat(60));
        let long: serde_json::Value = serde_json::from_str(&long).unwrap();
        assert!(!takes(&field, &long));
    }

    #[test]
    fn a_string_is_spelled_as_its_format_says() {
        for (format, is, is_not) in [
            (
                Format::Email,
                &["a@b.c", "first.last+tag@mail.example.org"][..],
                &[
                    "", "a", "a@b", "@b.c", "a@.c", "a@b.", "a@b@c.d", "a b@c.d", "a@b .c",
                ][..],
            ),
            (
                Format::Uri,
                &[
                    "https://example.org/a?b=c#d",
                    "mailto:a@b.c",
                    "x-y+z.1:",
                    "http://[::1]/%20",
                ],
                &[
                    "",
                    "example.org",
                    ":a",
                    "1a:b",
                    "a b:c",
                    "http://a b",
                    "http://é",
                    "a:%2",
                    "a:%zz",
                ],
            ),
            (
                Format::Date,
                &["2026-12-22", "2024-02-29", "2000-02-29", "0001-01-31"],
                &[
                    "",
                    "2026-2-3",
                    "2026-02-29",
                    "1900-02-29",
                    "2026-04-31",
                    "2026-13-01",
                    "2026-00-01",
                    "2026-01-00",
                    "2026-01-01T",
                    "2026/01/01",
                    "+026-01-01",
                ],
            ),
            (
                Format::DateTime,
                &[
                    "2026-12-22T10:00:00Z",
                    "2026-12-22t23:59:59.123456z",
                    "2026-12-22T00:00:00+05:30",
                    "2026-12-22T00:00:00.5-23:59",
                ],
                &[
                    "",
                    "2026-12-22",
                    "2026-12-22T10:00:00",
                    "2026-12-22 10:00:00Z",
                    "2026-12-22T24:00:00Z",
                    "2026-12-22T10:60:00Z",
                    "2026-12-22T10:00:60Z",
                    "2026-12-22T10:00:00.Z",
                    "2026-12-22T10:00:00+0530",
                    "2026-02-30T10:00:00Z",
                    "2026-12-22T10:00Z",
                    "2026-12-22T10:00:00ZZ",
                    "é026-12-22T10:00:00Z",
                ],
            ),
        ] {
            for text in is {
                assert!(format.is_of(text), "{format:?} {text}");
            }
            for text in is_not {
                assert!(!format.is_of(text), "{format:?} {text}");
            }
        }
    }
}
