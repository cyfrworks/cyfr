// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A catalog file, once it is known to say what one may.

use std::collections::BTreeMap;

use serde_json::Value;

/// One family's file.
#[derive(Debug, Clone)]
pub struct Family {
    pub name: String,
    pub owner: String,
    pub operations: Vec<Operation>,
    pub streams: Vec<Stream>,
    pub defs: BTreeMap<String, Type>,
}

#[derive(Debug, Clone)]
pub struct Operation {
    /// `message.send`.
    pub name: String,
    pub summary: String,
    pub effect: String,
    pub planes: Vec<String>,
    /// `none`, `scoped` or `once_only`, for one that a turn may call.
    pub turn_card: Option<String>,
    pub caller: String,
    pub scope: String,
    pub kernel_only: bool,
    /// `sync` or `http`: whether a socket's call takes it too.
    pub door: String,
    pub fresh: Option<String>,
    pub replay: String,
    /// `false`, `true`, `by_card` or `by_arguments`.
    pub reduces_authority: String,
    pub gives_room: bool,
    pub recorded: bool,
    pub resource: Option<(String, String)>,
    pub args: Object,
    pub answers: Vec<(String, Type)>,
    /// What each of them says came of the call, for one that is recorded.
    pub comes_to: Vec<(String, ComesTo)>,
    pub words: Words,
    pub cases: Vec<Case>,
    /// The reasons of its own that its caller can do something about.
    pub refuses: Vec<String>,
}

/// What an answer says came of its call.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ComesTo {
    /// `done`, `begun`, `asked`, `nothing` or `failed`.
    Word(String),
    /// Done, unless this boolean of the answer is true: it failed then.
    DoneUnless(String),
}

/// A call written by hand, for what a type's own reader holds a value to and
/// no schema says.
#[derive(Debug, Clone)]
pub struct Case {
    pub why: String,
    pub args: Value,
    pub accepted: bool,
}

#[derive(Debug, Clone, Default)]
pub struct Words {
    pub title: String,
    pub sentence: Option<String>,
    pub labels: BTreeMap<String, String>,
    /// What a card says only by whether an argument came: under the name of
    /// each, that argument and what the card calls it.
    pub whether: BTreeMap<String, (String, String)>,
}

#[derive(Debug, Clone)]
pub struct Stream {
    pub name: String,
    pub summary: String,
    pub subject: Object,
    /// The name of the item's type.
    pub item: String,
    pub lane: String,
    pub kind: String,
    pub replay_items: u64,
    pub planes: Vec<String>,
    pub caller: String,
    pub scope: String,
    pub kernel_only: bool,
    pub cases: Vec<Case>,
}

/// A type of the part of JSON Schema a contract is written in.
#[derive(Debug, Clone, PartialEq)]
pub enum Type {
    /// A type of the family's `$defs`.
    Ref(String),
    Object(Object),
    Text {
        min: u64,
        max: u64,
        rust: Option<String>,
        /// Whether it is bytes, written in base64url.
        is_base64url: bool,
        examples: Vec<String>,
    },
    Enum {
        values: Vec<String>,
        /// What a person is shown for each of them, where one may be shown any.
        words: BTreeMap<String, String>,
    },
    Integer {
        min: i64,
        max: i64,
        /// One there may be, for one that its type holds to more than these.
        example: Option<i64>,
    },
    Boolean,
    List {
        items: Box<Type>,
        min: u64,
        max: u64,
    },
    Document {
        max_bytes: u64,
    },
    /// One case of several, each a name and what it holds.
    OneOf(Vec<(String, Type)>),
}

#[derive(Debug, Clone, PartialEq, Default)]
pub struct Object {
    pub fields: Vec<Field>,
    pub rust: Option<String>,
    pub sealed: bool,
    pub message_content: Option<MessageContent>,
}

#[derive(Debug, Clone, PartialEq, serde::Deserialize)]
pub struct MessageContent {
    pub words: String,
    pub attachments: String,
    pub blank_ranges: Vec<[u32; 2]>,
}

impl MessageContent {
    pub fn has_words(&self, text: &str) -> bool {
        text.chars().any(|ch| {
            let point = u32::from(ch);
            !self
                .blank_ranges
                .iter()
                .any(|&[first, last]| (first..=last).contains(&point))
        })
    }

    pub fn holds(&self, args: &Value) -> bool {
        args[&self.words]
            .as_str()
            .is_some_and(|text| self.has_words(text))
            || args[&self.attachments]
                .as_array()
                .is_some_and(|files| !files.is_empty())
    }

    pub fn words_pattern(&self) -> String {
        let mut class = String::from("[^");
        for &[first, last] in &self.blank_ranges {
            class.push_str(&format!(r"\u{{{first:x}}}"));
            if first != last {
                class.push_str(&format!(r"-\u{{{last:x}}}"));
            }
        }
        class.push(']');
        class
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Field {
    pub name: String,
    pub required: bool,
    pub kind: Type,
}

impl Stream {
    /// Whether it says how things stand, and what moves after that.
    pub fn is_projection(&self) -> bool {
        self.kind == "projection"
    }

    /// What whoever reads it is sent: its item, or for a projection what
    /// `prima::op::Projected` holds one in.
    pub fn sent(&self) -> Type {
        let item = Type::Ref(self.item.clone());
        if !self.is_projection() {
            return item;
        }
        let object = |fields: Vec<(&str, Type)>| {
            let field = |(name, kind): (&str, Type)| Field {
                name: name.to_owned(),
                required: true,
                kind,
            };
            Type::Object(Object {
                fields: fields.into_iter().map(field).collect(),
                ..Object::default()
            })
        };
        let whole = || Type::Integer {
            min: 0,
            max: 9_007_199_254_740_991,
            example: None,
        };
        let cases = [
            (
                "item",
                object(vec![("refresh", Type::Boolean), ("data", item)]),
            ),
            (
                "snapshot",
                object(vec![("at", whole()), ("revision", whole())]),
            ),
            ("resync", object(Vec::new())),
        ];
        let named = |(name, kind): (&str, Type)| (name.to_owned(), kind);
        Type::OneOf(cases.into_iter().map(named).collect())
    }
}

/// `message.send` as its two words.
pub fn halves(name: &str) -> (&str, &str) {
    name.split_once('.').unwrap_or((name, ""))
}

/// `shared_thread` as `SharedThread`.
pub fn pascal(words: &str) -> String {
    words
        .split(['.', '_'])
        .map(|word| {
            let (first, rest) = word.split_at(word.len().min(1));
            first.to_ascii_uppercase() + rest
        })
        .collect()
}

// The readers below take what the schema has passed, so a member they name
// is there and is of its kind.

fn text(value: &Value, name: &str) -> String {
    value[name].as_str().unwrap_or_default().to_owned()
}

fn flag(value: &Value, name: &str, default: bool) -> bool {
    value[name].as_bool().unwrap_or(default)
}

fn texts(value: &Value) -> Vec<String> {
    let items = value.as_array().into_iter().flatten();
    items.filter_map(Value::as_str).map(str::to_owned).collect()
}

fn cases(value: &Value) -> Vec<Case> {
    let cases = value["cases"].as_array().into_iter().flatten();
    let case = |case: &Value| Case {
        why: text(case, "why"),
        args: case["args"].clone(),
        accepted: case["expect"] == "accepted",
    };
    cases.map(case).collect()
}

/// What each name in `labels` is called to a person.
fn labelled(labels: &Value) -> BTreeMap<String, String> {
    members(labels)
        .filter_map(|(name, label)| Some((name.clone(), label.as_str()?.to_owned())))
        .collect()
}

fn members(value: &Value) -> impl Iterator<Item = (&String, &Value)> {
    value.as_object().into_iter().flatten()
}

impl Family {
    pub fn read(value: &Value) -> Self {
        Self {
            name: text(value, "family"),
            owner: text(value, "owner"),
            operations: members(&value["operations"])
                .map(|(name, value)| Operation::read(name, value))
                .collect(),
            streams: members(&value["streams"])
                .map(|(name, value)| Stream::read(name, value))
                .collect(),
            defs: members(&value["$defs"])
                .map(|(name, value)| (name.clone(), Type::read(value)))
                .collect(),
        }
    }

    pub fn def(&self, name: &str) -> &Type {
        &self.defs[name]
    }

    /// `kind`, or the type it names.
    /// The path of whatever a person is shown as JSON writes it, of a call of
    /// `op`: a document or a text that may be empty, which is an argument that
    /// has a label, or what one holds.
    pub fn as_written(&self, op: &Operation) -> Vec<String> {
        let mut found = Vec::new();
        let labelled = op.args.fields.iter();
        for field in labelled.filter(|field| op.words.labels.contains_key(&field.name)) {
            self.finds_as_written(&field.name, &field.kind, &mut found);
        }
        found
    }

    /// Those within a list are a part of its item, which is shown as it is
    /// written.
    fn finds_as_written(&self, path: &str, kind: &Type, found: &mut Vec<String>) {
        match self.resolved(kind) {
            Type::Document { .. } | Type::Text { min: 0, .. } => found.push(path.to_owned()),
            Type::Object(object) => {
                for field in &object.fields {
                    self.finds_as_written(&format!("{path}.{}", field.name), &field.kind, found);
                }
            }
            Type::OneOf(cases) => {
                for (name, kind) in cases {
                    self.finds_as_written(&format!("{path}.{name}"), kind, found);
                }
            }
            Type::Ref(_)
            | Type::Text { .. }
            | Type::Enum { .. }
            | Type::Integer { .. }
            | Type::Boolean
            | Type::List { .. } => {}
        }
    }

    /// The path of every value of an enumeration that a person is shown of a call
    /// of `op`, with the words for each that it may be: of an argument that has a
    /// label, or of what one holds, in a list too. A type of Prima's has its own.
    pub fn worded<'a>(&'a self, op: &'a Operation) -> Vec<(String, &'a BTreeMap<String, String>)> {
        let mut found = Vec::new();
        let labelled = op.args.fields.iter();
        for field in labelled.filter(|field| op.words.labels.contains_key(&field.name)) {
            self.finds_worded(&field.name, &field.kind, &mut found);
        }
        found
    }

    fn finds_worded<'a>(
        &'a self,
        path: &str,
        kind: &'a Type,
        found: &mut Vec<(String, &'a BTreeMap<String, String>)>,
    ) {
        match self.resolved(kind) {
            Type::Enum { words, .. } => found.push((path.to_owned(), words)),
            Type::Object(object) if object.rust.is_none() => {
                for field in &object.fields {
                    self.finds_worded(&format!("{path}.{}", field.name), &field.kind, found);
                }
            }
            Type::OneOf(cases) => {
                for (name, kind) in cases {
                    self.finds_worded(&format!("{path}.{name}"), kind, found);
                }
            }
            Type::List { items, .. } => self.finds_worded(path, items, found),
            Type::Ref(_)
            | Type::Text { .. }
            | Type::Object(_)
            | Type::Integer { .. }
            | Type::Boolean
            | Type::Document { .. } => {}
        }
    }

    pub fn resolved<'a>(&'a self, kind: &'a Type) -> &'a Type {
        match kind {
            Type::Ref(name) => self.resolved(self.def(name)),
            _ => kind,
        }
    }
}

impl Operation {
    /// Whether HTTP's door alone takes it, and no socket does.
    pub fn is_http_alone(&self) -> bool {
        self.door == "http"
    }

    /// Whether the same call under the same key is answered as it was
    /// before.
    pub fn is_keyed(&self) -> bool {
        self.replay == "keyed"
    }

    fn read(name: &str, value: &Value) -> Self {
        let words = &value["words"];
        let mut args = Object::read(&value["args"]);
        args.message_content = value.get("message_content").map(|rule| {
            serde_json::from_value(rule.clone())
                .expect("the catalog holds message_content to its schema")
        });
        Self {
            name: name.to_owned(),
            summary: text(value, "summary"),
            effect: text(value, "effect"),
            planes: texts(&value["planes"]),
            turn_card: value["turn_card"].as_str().map(str::to_owned),
            caller: text(value, "caller"),
            scope: text(value, "scope"),
            kernel_only: flag(value, "kernel_only", false),
            door: value["door"].as_str().unwrap_or("sync").to_owned(),
            fresh: value["fresh"].as_str().map(str::to_owned),
            replay: text(value, "replay"),
            reduces_authority: match &value["reduces_authority"] {
                Value::String(by_card) => by_card.clone(),
                other => other.as_bool().unwrap_or(false).to_string(),
            },
            gives_room: flag(value, "gives_room", false),
            recorded: flag(value, "recorded", true),
            resource: value
                .get("resource")
                .map(|resource| (text(resource, "arg"), text(resource, "kind"))),
            args,
            answers: members(&value["answers"])
                .map(|(name, value)| (name.clone(), Type::read(value)))
                .collect(),
            comes_to: members(&value["comes_to"])
                .map(|(name, value)| {
                    let word = |word: &str| ComesTo::Word(word.to_owned());
                    let unless = || ComesTo::DoneUnless(text(value, "done_unless"));
                    (name.clone(), value.as_str().map_or_else(unless, word))
                })
                .collect(),
            words: Words {
                title: text(words, "title"),
                sentence: words["sentence"].as_str().map(str::to_owned),
                labels: labelled(&words["labels"]),
                whether: members(&words["whether"])
                    .map(|(name, said)| (name.clone(), (text(said, "of"), text(said, "label"))))
                    .collect(),
            },
            cases: cases(value),
            refuses: texts(&value["refuses"]),
        }
    }
}

impl Stream {
    fn read(name: &str, value: &Value) -> Self {
        let Type::Ref(item) = Type::read(&value["item"]) else {
            unreachable!("the schema holds an item to a reference")
        };
        Self {
            name: name.to_owned(),
            summary: text(value, "summary"),
            subject: Object::read(&value["subject"]),
            item,
            lane: text(value, "lane"),
            kind: text(value, "kind"),
            replay_items: value["replay_window"]["items"].as_u64().unwrap_or(0),
            planes: texts(&value["planes"]),
            caller: text(value, "caller"),
            scope: text(value, "scope"),
            kernel_only: flag(value, "kernel_only", false),
            cases: cases(value),
        }
    }
}

impl Object {
    fn read(value: &Value) -> Self {
        let required = texts(&value["required"]);
        Self {
            fields: members(&value["properties"])
                .map(|(name, kind)| Field {
                    name: name.clone(),
                    required: required.contains(name),
                    kind: Type::read(kind),
                })
                .collect(),
            rust: value["x-rust"].as_str().map(str::to_owned),
            sealed: flag(value, "x-sealed", false),
            message_content: None,
        }
    }

    pub fn field(&self, name: &str) -> Option<&Field> {
        self.fields.iter().find(|field| field.name == name)
    }
}

impl Type {
    fn read(value: &Value) -> Self {
        if let Some(name) = value["$ref"].as_str() {
            return Self::Ref(name.trim_start_matches("#/$defs/").to_owned());
        }
        if let Some(document) = value.get("x-document") {
            return Self::Document {
                max_bytes: document["maxBytes"].as_u64().unwrap_or(0),
            };
        }
        if let Some(cases) = value["oneOf"].as_array() {
            let case = |case: &Value| {
                let object = Object::read(case);
                object
                    .fields
                    .into_iter()
                    .next()
                    .map(|field| (field.name, field.kind))
            };
            return Self::OneOf(cases.iter().filter_map(case).collect());
        }
        match value["type"].as_str() {
            Some("object") => Self::Object(Object::read(value)),
            Some("array") => Self::List {
                items: Box::new(Self::read(&value["items"])),
                min: value["minItems"].as_u64().unwrap_or(0),
                max: value["maxItems"].as_u64().unwrap_or(0),
            },
            Some("integer") => Self::Integer {
                min: value["minimum"].as_i64().unwrap_or(0),
                max: value["maximum"].as_i64().unwrap_or(0),
                example: value["examples"][0].as_i64(),
            },
            Some("boolean") => Self::Boolean,
            Some("string") if value.get("enum").is_some() => Self::Enum {
                values: texts(&value["enum"]),
                words: labelled(&value["x-words"]),
            },
            Some("string") => Self::Text {
                min: value["minLength"].as_u64().unwrap_or(0),
                max: value["maxLength"].as_u64().unwrap_or(0),
                rust: value["x-rust"].as_str().map(str::to_owned),
                is_base64url: value["contentEncoding"] == "base64url",
                examples: texts(&value["examples"]),
            },
            other => unreachable!("the schema has no type {other:?}"),
        }
    }

    /// Every type named directly inside this one.
    pub fn refs(&self) -> Vec<&str> {
        match self {
            Self::Ref(name) => vec![name],
            Self::Object(object) => object.refs(),
            Self::List { items, .. } => items.refs(),
            Self::OneOf(cases) => cases.iter().flat_map(|(_, kind)| kind.refs()).collect(),
            Self::Text { .. }
            | Self::Enum { .. }
            | Self::Integer { .. }
            | Self::Boolean
            | Self::Document { .. } => Vec::new(),
        }
    }
}

impl Object {
    pub fn refs(&self) -> Vec<&str> {
        self.fields
            .iter()
            .flat_map(|field| field.kind.refs())
            .collect()
    }
}
