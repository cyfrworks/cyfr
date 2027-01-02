// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `crates/<owner>/src/gen/<family>.rs`: what the owner answers with, and
//! the trait it implements to answer.

use std::collections::{BTreeMap, BTreeSet};

use crate::model::{ComesTo, Family, Field, Object, Operation, Stream, Type, halves, pascal};
use crate::refuse::thread_type;

/// Words Rust keeps for itself that a catalog may use as a name. The four it
/// lets nobody use, `self` among them, are refused by the catalog's schema.
const KEYWORDS: [&str; 48] = [
    "abstract", "as", "async", "await", "become", "box", "break", "const", "continue", "do", "dyn",
    "else", "enum", "extern", "false", "final", "fn", "for", "gen", "if", "impl", "in", "let",
    "loop", "macro", "match", "mod", "move", "mut", "override", "priv", "pub", "ref", "return",
    "static", "struct", "trait", "true", "try", "type", "typeof", "unsafe", "unsized", "use",
    "virtual", "where", "while", "yield",
];

pub fn ident(name: &str) -> String {
    if KEYWORDS.contains(&name) {
        format!("r#{name}")
    } else {
        name.to_owned()
    }
}

/// Formats `code`, which says that it parses.
pub fn formatted(family: &Family, code: &str) -> Result<String, String> {
    let file = syn::parse_file(code)
        .map_err(|why| format!("{}.yaml does not make Rust: {why}\n{code}", family.name))?;
    Ok(format!(
        "{}\n{}",
        super::family_header(family),
        prettyplease::unparse(&file)
    ))
}

pub fn fragment(family: &Family) -> Result<String, String> {
    let mut writer = Writer {
        family,
        items: Vec::new(),
        named: BTreeMap::new(),
        problems: Vec::new(),
    };
    let mut names = Vec::new();
    for op in &family.operations {
        writer.operation(op);
        let name = pascal(&op.name);
        names.extend([format!("{name}Answer"), format!("{name}Args"), name]);
    }
    for stream in &family.streams {
        writer.stream(stream);
        let name = pascal(&stream.name);
        names.extend([format!("{name}Subject"), name]);
    }
    for (name, kind) in &family.defs {
        writer.def(name, kind);
    }
    writer.handlers();
    names.push(format!("{}Handlers", pascal(&family.name)));
    names.sort_unstable();
    if !writer.problems.is_empty() {
        return Err(format!(
            "{}.yaml does not make Rust\n{}",
            family.name,
            writer.problems.join("\n")
        ));
    }

    let code = format!(
        "pub mod {module} {{\n{items}\n}}\npub use {module}::{{{names}}};\n",
        module = ident(&family.name),
        items = writer.items.join("\n"),
        names = names.join(", "),
    );
    formatted(family, &code)
}

/// Where a value to check is.
#[derive(Clone, Copy)]
enum Place<'a> {
    /// `self.name`: the value itself.
    Held(&'a str),
    /// A name bound to a reference to it.
    Reference(&'a str),
}

impl Place<'_> {
    fn at(self) -> String {
        match self {
            Self::Held(at) | Self::Reference(at) => at.to_owned(),
        }
    }

    fn by_ref(self) -> String {
        match self {
            Self::Held(at) => format!("&{at}"),
            Self::Reference(at) => at.to_owned(),
        }
    }

    fn copied(self) -> String {
        match self {
            Self::Held(at) => at.to_owned(),
            Self::Reference(at) => format!("*{at}"),
        }
    }
}

struct Writer<'a> {
    family: &'a Family,
    items: Vec<String>,
    /// What each name is of: a type, or nothing for one the generated code
    /// has of its own.
    named: BTreeMap<String, Option<Type>>,
    problems: Vec<String>,
}

/// The two traits are `object_only!`'s, over what these derive.
const DERIVES: &str = "#[derive(Clone, PartialEq, ::serde::Deserialize, ::serde::Serialize)]\n\
                       #[serde(remote = \"Self\", deny_unknown_fields)]";

impl Writer<'_> {
    /// Takes `name` for `kind`, and whether it is to be written now: one that
    /// is of the same type already is written once.
    fn takes(&mut self, name: &str, kind: Option<&Type>) -> bool {
        match self.named.insert(name.to_owned(), kind.cloned()) {
            None => true,
            Some(held) if held.is_some() && held.as_ref() == kind => false,
            Some(_) => {
                self.problems.push(format!("two types are both {name}"));
                false
            }
        }
    }

    /// Notes each name that two of `words` are in Rust.
    fn apart<'w>(&mut self, of: &str, words: impl Iterator<Item = &'w String>) {
        let mut seen = BTreeSet::new();
        for word in words {
            let case = pascal(&word.to_ascii_lowercase());
            if !seen.insert(case.clone()) {
                self.problems.push(format!(
                    "two words of {of} are both {case}, {word} one of them"
                ));
            }
        }
    }

    /// Notes each method that two of the family's operations and streams are
    /// answered by: a repeat is answered by one of its own.
    fn apart_methods(&mut self) {
        let operations = self.family.operations.iter().flat_map(|op| {
            let action = halves(&op.name).1;
            let repeat = op.is_keyed().then(|| format!("{action}_repeat"));
            [Some(action.to_owned()), repeat]
        });
        let streams = self.family.streams.iter();
        let streams = streams.map(|stream| Some(halves(&stream.name).1.to_owned()));
        let mut seen = BTreeSet::new();
        for method in operations.chain(streams).flatten() {
            if !seen.insert(method.clone()) {
                self.problems
                    .push(format!("two handlers are both {method}"));
            }
        }
    }

    /// The Rust type of `kind`. One written in place of a reference is
    /// named `name`, and declared.
    fn kind(&mut self, name: &str, kind: &Type) -> String {
        match kind {
            // Prima's own type is itself wherever it is named: in place, by a
            // reference, in a list or as an answer.
            Type::Object(Object {
                rust: Some(rust), ..
            })
            | Type::Text {
                rust: Some(rust), ..
            } => format!("::{rust}"),
            Type::Ref(def) => match self.family.def(def) {
                Type::Object(Object { rust: None, .. }) | Type::Enum { .. } | Type::OneOf(_) => {
                    def.clone()
                }
                other => {
                    let other = other.clone();
                    self.kind(def, &other)
                }
            },
            Type::Text { .. } => "String".to_owned(),
            Type::Integer { min, .. } if *min >= 0 => "u64".to_owned(),
            Type::Integer { .. } => "i64".to_owned(),
            Type::Boolean => "bool".to_owned(),
            Type::Document { .. } => "::prima::json::Document".to_owned(),
            Type::List { items, .. } => {
                let item = self.kind(&format!("{name}Item"), items);
                format!("Vec<{item}>")
            }
            Type::Object(_) | Type::Enum { .. } | Type::OneOf(_) => {
                self.declare(name, kind);
                name.to_owned()
            }
        }
    }

    fn def(&mut self, name: &str, kind: &Type) {
        match kind {
            // Prima's own, or a name for a plain value.
            Type::Object(Object { rust: Some(_), .. })
            | Type::Text { .. }
            | Type::Integer { .. }
            | Type::Boolean
            | Type::Document { .. }
            | Type::List { .. }
            | Type::Ref(_) => {}
            Type::Object(_) | Type::Enum { .. } | Type::OneOf(_) => self.declare(name, kind),
        }
    }

    fn declare(&mut self, name: &str, kind: &Type) {
        if !self.takes(name, Some(kind)) {
            return;
        }
        match kind {
            Type::Object(object) => {
                let fields = self.fields(name, object, "pub ");
                self.items
                    .push(format!("{DERIVES}\npub struct {name} {{ {fields} }}"));
                self.reads(name, "object_only");
                self.closed_debug(name);
                self.bounded(name, object);
            }
            Type::Enum { values, words } => {
                self.apart(name, values.iter());
                let case = |value: &str| pascal(&value.to_ascii_lowercase());
                let cases: Vec<String> = values
                    .iter()
                    .map(|value| format!("#[serde(rename = {value:?})] {},", case(value)))
                    .collect();
                self.items.push(format!(
                    "#[derive(Clone, Copy, Debug, Eq, PartialEq, ::serde::Deserialize, ::serde::Serialize)]\n\
                     #[serde(remote = \"Self\")]\n\
                     pub enum {name} {{ {} }}",
                    cases.join("\n")
                ));
                self.reads(name, "name_only");
                if !words.is_empty() {
                    let said = words
                        .iter()
                        .map(|(value, said)| format!("Self::{} => {said:?},", case(value)));
                    self.items.push(format!(
                        "impl {name} {{\n\
                             /// What a person is shown for it.\n\
                             pub const fn said(self) -> &'static str {{ match self {{ {} }} }}\n\
                         }}",
                        said.collect::<Vec<_>>().join("\n")
                    ));
                }
            }
            Type::OneOf(cases) => {
                self.apart(name, cases.iter().map(|(case, _)| case));
                let declared: Vec<String> = cases
                    .iter()
                    .map(|(case, kind)| {
                        let case_name = pascal(case);
                        let held = self.kind(&format!("{name}{case_name}"), kind);
                        format!("#[serde(rename = {case:?})] {case_name}({held}),")
                    })
                    .collect();
                self.items.push(format!(
                    "{DERIVES}\npub enum {name} {{ {} }}",
                    declared.join("\n")
                ));
                self.reads(name, "object_only");
                self.closed_debug(name);
                let arms: Vec<String> = cases
                    .iter()
                    .map(|(case, kind)| {
                        let case_name = pascal(case);
                        match self.check(case, Place::Reference("held"), kind) {
                            Some(check) => format!("Self::{case_name}(held) => {{ {check} }}"),
                            None => format!("Self::{case_name}(_) => {{}}"),
                        }
                    })
                    .collect();
                self.bounded_by(name, &format!("match self {{ {} }}", arms.join("\n")));
            }
            other => unreachable!("{other:?} is not declared"),
        }
    }

    /// Has `name` read in the one form its schema has.
    fn reads(&mut self, name: &str, by: &str) {
        self.items.push(format!("::prima::{by}!({name});"));
    }

    /// `Debug` that names the type and shows nothing in it: what a call
    /// carries is its person's, and a log is not.
    fn closed_debug(&mut self, name: &str) {
        self.items.push(format!(
            "impl ::std::fmt::Debug for {name} {{\n\
                 fn fmt(&self, f: &mut ::std::fmt::Formatter<'_>) -> ::std::fmt::Result {{\n\
                     f.write_str({name:?})\n\
                 }}\n\
             }}"
        ));
    }

    fn fields(&mut self, name: &str, object: &Object, visibility: &str) -> String {
        let field = |field: &crate::model::Field| {
            let kind = self.kind(&format!("{name}{}", pascal(&field.name)), &field.kind);
            let ident = ident(&field.name);
            if field.required {
                return format!("{visibility}{ident}: {kind},");
            }
            format!(
                "#[serde(default, deserialize_with = \"::prima::op::present\", \
                 skip_serializing_if = \"Option::is_none\")]\n\
                 {visibility}{ident}: Option<{kind}>,"
            )
        };
        object
            .fields
            .iter()
            .map(field)
            .collect::<Vec<_>>()
            .join("\n")
    }

    fn bounded(&mut self, name: &str, object: &Object) {
        let mut checks: Vec<String> = object
            .fields
            .iter()
            .filter_map(|field| {
                let place = format!("self.{}", ident(&field.name));
                if field.required {
                    return self.check(&field.name, Place::Held(&place), &field.kind);
                }
                let inner = self.check(&field.name, Place::Reference("value"), &field.kind)?;
                Some(format!("if let Some(value) = &{place} {{ {inner} }}"))
            })
            .collect();
        if let Some(rule) = &object.message_content {
            let (words, files) = (ident(&rule.words), ident(&rule.attachments));
            let ranges = &rule.blank_ranges;
            self.items.push(format!(
                "impl {name} {{\n\
                    pub fn has_words(text: &str) -> bool {{\n\
                        ::prima::op::has_words(text, &{ranges:?})\n\
                    }}\n\
                }}"
            ));
            checks.push(format!(
                "::prima::op::check_message_content({:?}, Self::has_words(&self.{words}), self.{files}.as_ref().is_some_and(|files| !files.is_empty()))?;",
                rule.words
            ));
        }
        self.bounded_by(name, &checks.join("\n"));
    }

    fn bounded_by(&mut self, name: &str, checks: &str) {
        self.items.push(format!(
            "impl ::prima::op::Bounded for {name} {{\n\
                 fn check(&self) -> Result<(), ::prima::op::OutOfBounds> {{\n\
                     {checks}\n\
                     Ok(())\n\
                 }}\n\
             }}"
        ));
    }

    /// The statement that holds what is at `place` to its bounds, or none
    /// when its type already does.
    fn check(&self, field: &str, place: Place<'_>, kind: &Type) -> Option<String> {
        let (at, by_ref, copied) = (place.at(), place.by_ref(), place.copied());
        match self.family.resolved(kind) {
            Type::Enum { .. } | Type::Boolean => None,
            Type::Text {
                rust: Some(_),
                min,
                max,
                ..
            } => Some(format!(
                "::prima::op::check_written({field:?}, {by_ref}, {min}, {max})?;"
            )),
            Type::Text {
                is_base64url: true,
                min,
                max,
                ..
            } => Some(format!(
                "::prima::op::check_base64url({field:?}, {by_ref}, {min}, {max})?;"
            )),
            Type::Text { min, max, .. } => Some(format!(
                "::prima::op::check_text({field:?}, {by_ref}, {min}, {max})?;"
            )),
            Type::Integer { min, max, .. } => Some(format!(
                "::prima::op::check_integer({field:?}, i128::from({copied}), {min}, {max})?;"
            )),
            Type::Document { max_bytes } => Some(format!(
                "::prima::op::check_document({field:?}, {by_ref}, {max_bytes})?;"
            )),
            Type::Object(_) | Type::OneOf(_) => {
                Some(format!("::prima::op::check_within({field:?}, {by_ref})?;"))
            }
            Type::List { items, min, max } => {
                let own = format!("::prima::op::check_len({field:?}, {at}.len(), {min}, {max})?;");
                Some(match self.check(field, Place::Reference("item"), items) {
                    None => own,
                    Some(each) => format!(
                        "{own}\n::prima::op::check_each({field:?}, {by_ref}, |item| {{\n\
                             {each}\n\
                             Ok(())\n\
                         }})?;"
                    ),
                })
            }
            Type::Ref(_) => unreachable!("a resolved type is no reference"),
        }
    }

    fn operation(&mut self, op: &Operation) {
        let name = pascal(&op.name);
        self.takes(&name, None);
        self.items
            .push(format!("/// {}\npub struct {name};", op.summary));
        self.declare(&format!("{name}Args"), &Type::Object(op.args.clone()));
        self.answer(&name, op);
        let resource = match &op.resource {
            None => "None".to_owned(),
            Some((arg, kind)) => {
                format!("Some(::prima::op::Resource {{ arg: {arg:?}, kind: {kind:?} }})")
            }
        };
        let fresh = match &op.fresh {
            None => "None".to_owned(),
            Some(row) => format!("Some(::prima::op::Fresh::{})", pascal(row)),
        };
        let turn_card = match &op.turn_card {
            None => "None".to_owned(),
            Some(asked) => format!("Some(::prima::op::TurnCard::{})", pascal(asked)),
        };
        let labels: Vec<String> = op
            .words
            .labels
            .iter()
            .map(|(arg, label)| format!("({arg:?}, {label:?})"))
            .collect();
        let labels = labels.join(", ");
        let whether: Vec<String> = op
            .words
            .whether
            .iter()
            .map(|(name, (of, label))| format!("({name:?}, {of:?}, {label:?})"))
            .collect();
        let whether = whether.join(", ");
        let worded: Vec<String> = self
            .family
            .worded(op)
            .into_iter()
            .filter(|(_, words)| !words.is_empty())
            .map(|(path, words)| {
                let words = words
                    .iter()
                    .map(|(value, said)| format!("({value:?}, {said:?})"));
                format!("({path:?}, &[{}])", words.collect::<Vec<_>>().join(", "))
            })
            .collect();
        let worded = worded.join(", ");
        let as_written = self.family.as_written(op);
        let args_schema = if op.planes.iter().any(|plane| plane == "turn") {
            let schema = super::schema::arguments(self.family, op).to_string();
            format!("Some({schema:?})")
        } else {
            "None".to_owned()
        };
        let reduces = match op.reduces_authority.as_str() {
            "false" => "No",
            "true" => "Yes",
            "by_arguments" => "ByArguments",
            _ => "ByCard",
        };
        self.items.push(format!(
            "impl ::prima::Operation for {name} {{\n\
                 const NAME: ::prima::OpName = ::prima::OpName::declared({name_text:?});\n\
                 const DECL: &'static ::prima::OpDecl = &::prima::OpDecl {{\n\
                     name: Self::NAME,\n\
                     owner: {owner:?},\n\
                     effect: ::prima::op::Effect::{effect},\n\
                     planes: {planes},\n\
                     turn_card: {turn_card},\n\
                     caller: ::prima::op::CallerClass::{caller},\n\
                     scope: ::prima::op::ScopeClass::{scope},\n\
                     kernel_only: {kernel_only},\n\
                     door: ::prima::op::Door::{door},\n\
                     fresh: {fresh},\n\
                     replay: ::prima::op::Replay::{replay},\n\
                     reduces_authority: ::prima::op::Reduces::{reduces},\n\
                     gives_room: {gives_room},\n\
                     recorded: {recorded},\n\
                     resource: {resource},\n\
                     labels: &[{labels}],\n\
                     whether: &[{whether}],\n\
                     worded: &[{worded}],\n\
                     as_written: &{as_written:?},\n\
                     summary: {summary:?},\n\
                     args_schema: {args_schema},\n\
                     title: {title:?},\n\
                     sentence: {sentence},\n\
                 }};\n\
                 type Args = {name}Args;\n\
                 type Answer = {name}Answer;\n\
                 {comes_to}\n\
                 {thread}\n\
             }}",
            name_text = op.name,
            owner = self.family.owner,
            effect = pascal(&op.effect),
            planes = planes(&op.planes),
            caller = pascal(&op.caller),
            scope = pascal(&op.scope),
            kernel_only = op.kernel_only,
            door = pascal(&op.door),
            replay = pascal(&op.replay),
            gives_room = op.gives_room,
            recorded = op.recorded,
            summary = op.summary,
            title = op.words.title,
            sentence = match &op.words.sentence {
                None => "None".to_owned(),
                Some(sentence) => format!("Some({sentence:?})"),
            },
            thread = self.thread("args", "Args", &op.args),
            comes_to = comes_to(&name, op),
        ));
        if op.is_keyed() {
            self.items
                .push(format!("impl ::prima::op::Keyed for {name} {{}}"));
        }
    }

    /// The method that says which thread the arguments name.
    fn thread(&self, held: &str, kind: &str, object: &Object) -> String {
        let named = object.fields.iter().find_map(|field| {
            let kind = thread_type(self.family, &field.kind)?;
            Some(named_thread(held, field, kind))
        });
        let (held, named) = match named {
            Some(named) => (held.to_owned(), named),
            None => (format!("_{held}"), "None".to_owned()),
        };
        format!("fn thread({held}: &Self::{kind}) -> Option<::prima::ThreadRef> {{ {named} }}")
    }

    fn answer(&mut self, name: &str, op: &Operation) {
        self.takes(&format!("{name}Answer"), None);
        self.apart(&op.name, op.answers.iter().map(|(case, _)| case));
        let mut cases = Vec::new();
        for (case, kind) in &op.answers {
            let case_name = pascal(case);
            let held = match kind {
                Type::Object(object) if object.rust.is_none() => {
                    let fields = self.fields(&format!("{name}{case_name}"), object, "");
                    format!("{{ {fields} }}")
                }
                other => format!("({})", self.kind(&format!("{name}{case_name}"), other)),
            };
            cases.push(format!("#[serde(rename = {case:?})] {case_name} {held},"));
        }
        let name = format!("{name}Answer");
        self.items.push(format!(
            "{DERIVES}\npub enum {name} {{ {} }}",
            cases.join("\n")
        ));
        self.reads(&name, "object_only");
        self.closed_debug(&name);
    }

    /// The type of what whoever reads `stream` is sent.
    fn sent(&mut self, stream: &Stream) -> String {
        let item = self.kind(&stream.item, &Type::Ref(stream.item.clone()));
        match stream.is_projection() {
            true => format!("::prima::op::Projected<{item}>"),
            false => item,
        }
    }

    fn stream(&mut self, stream: &Stream) {
        let name = pascal(&stream.name);
        self.takes(&name, None);
        self.items
            .push(format!("/// {}\npub struct {name};", stream.summary));
        self.declare(
            &format!("{name}Subject"),
            &Type::Object(stream.subject.clone()),
        );
        let item = self.sent(stream);
        self.items.push(format!(
            "impl ::prima::Stream for {name} {{\n\
                 const NAME: ::prima::StreamName = ::prima::StreamName::declared({name_text:?});\n\
                 const DECL: &'static ::prima::StreamDecl = &::prima::StreamDecl {{\n\
                     name: Self::NAME,\n\
                     owner: {owner:?},\n\
                     lane: ::prima::op::Lane::{lane},\n\
                     kind: ::prima::op::StreamKind::{kind},\n\
                     replay_items: {replay_items},\n\
                     planes: {planes},\n\
                     caller: ::prima::op::CallerClass::{caller},\n\
                     scope: ::prima::op::ScopeClass::{scope},\n\
                     kernel_only: {kernel_only},\n\
                 }};\n\
                 type Subject = {name}Subject;\n\
                 type Item = {item};\n\
                 {thread}\n\
             }}",
            name_text = stream.name,
            owner = self.family.owner,
            lane = pascal(&stream.lane),
            kind = pascal(&stream.kind),
            replay_items = stream.replay_items,
            planes = planes(&stream.planes),
            caller = pascal(&stream.caller),
            scope = pascal(&stream.scope),
            kernel_only = stream.kernel_only,
            thread = self.thread("subject", "Subject", &stream.subject),
        ));
    }

    fn handlers(&mut self) {
        let family = &self.family.name;
        self.takes(&format!("{}Handlers", pascal(family)), None);
        self.apart_methods();
        let mut methods = Vec::new();
        for op in &self.family.operations {
            let name = pascal(&op.name);
            methods.push(format!(
                "/// {}\nfn {}(&self, call: ::sanctum::Admitted<{name}>)\n\
                 -> ::prima::task::BoxFuture<'_, Result<{name}Answer, ::prima::Refusal>>;",
                op.summary,
                ident(halves(&op.name).1),
            ));
            if op.is_keyed() {
                let action = halves(&op.name).1;
                methods.push(format!(
                    "/// What `{action}` answered the same call before, from the caller's own rows.\n\
                     fn {action}_repeat(&self, call: ::sanctum::Repeat<{name}>)\n\
                     -> ::prima::task::BoxFuture<'_, Result<{name}Answer, ::prima::Refusal>>;",
                ));
            }
        }
        for stream in &self.family.streams {
            let name = pascal(&stream.name);
            // As the stream itself says it: a text or a list of its own has no
            // type of that name.
            let item = self.sent(stream);
            methods.push(format!(
                "/// {}\nfn {}(&self, grant: ::sanctum::Grant<{name}>, after: Option<::prima::Seq>)\n\
                 -> ::prima::task::BoxFuture<'_, Result<::sanctum::Source<::sanctum::Event<{item}>>, ::prima::Refusal>>;",
                stream.summary,
                ident(halves(&stream.name).1),
            ));
        }
        self.items.push(format!(
            "/// What answers for `{family}`. `cyfrd` binds each method to its name.\n\
             pub trait {}Handlers: Send + Sync + 'static {{ {} }}",
            pascal(family),
            methods.join("\n")
        ));
        let operations = self.family.operations.iter().map(|op| ("with", &op.name));
        let streams = self.family.streams.iter();
        let declared: Vec<String> = operations
            .chain(streams.map(|stream| ("with_stream", &stream.name)))
            .map(|(with, name)| format!(".{with}::<{}>()", pascal(name)))
            .collect();
        self.items.push(format!(
            "/// Adds every operation and stream of `{family}`.\n\
             pub fn declare(catalog: ::prima::Catalog) -> ::prima::Catalog {{ catalog{} }}",
            declared.join("")
        ));
    }
}

/// `field` of `held`, as whichever thread it names.
fn named_thread(held: &str, field: &Field, kind: &str) -> String {
    let at = format!("{held}.{}", ident(&field.name));
    let named = match kind {
        "prima::ThreadId" => "::prima::ThreadRef::Own",
        "prima::SharedThreadId" => "::prima::ThreadRef::Shared",
        _ if field.required => return format!("Some({at})"),
        _ => return at,
    };
    if field.required {
        format!("Some({named}({at}))")
    } else {
        format!("{at}.map({named})")
    }
}

fn planes(planes: &[String]) -> String {
    let named: Vec<String> = planes
        .iter()
        .map(|plane| format!("::prima::Plane::{}", pascal(plane)))
        .collect();
    format!("&[{}]", named.join(", "))
}

/// What says what came of a call of `op`, for one that is recorded: of each
/// answer, and of a transaction that changed something before there is one. The
/// second is said only where every answer that says so says the same.
fn comes_to(name: &str, op: &Operation) -> String {
    let word = |word: &str| format!("::prima::op::CameTo::{}", pascal(word));
    let Some((_, first)) = op.comes_to.first() else {
        return String::new();
    };
    let mut changed = op
        .comes_to
        .iter()
        .filter_map(|(_, comes_to)| match comes_to {
            ComesTo::Word(it) if ["asked", "nothing"].contains(&&**it) => None,
            ComesTo::Word(it) => Some(Some(it)),
            ComesTo::DoneUnless(_) => Some(None),
        });
    let one = changed.next().flatten();
    let if_changed = one.filter(|one| changed.all(|other| other == Some(one)));
    let if_changed = if_changed.map(|it| {
        format!(
            "const IF_CHANGED: Option<::prima::op::CameTo> = Some({});\n",
            word(it)
        )
    });
    let (takes, body) = match first {
        ComesTo::Word(one) if op.comes_to.iter().all(|(_, it)| it == first) => {
            ("_answer", word(one))
        }
        ComesTo::Word(_) | ComesTo::DoneUnless(_) => {
            let arms = op.comes_to.iter().map(|(answer, comes_to)| {
                let kind = op.answers.iter().find(|(name, _)| name == answer);
                let has_fields = kind.is_some_and(
                    |(_, kind)| matches!(kind, Type::Object(object) if object.rust.is_none()),
                );
                let at = format!("{name}Answer::{}", pascal(answer));
                match comes_to {
                    ComesTo::Word(it) if has_fields => format!("{at} {{ .. }} => {},", word(it)),
                    ComesTo::Word(it) => format!("{at}(..) => {},", word(it)),
                    ComesTo::DoneUnless(failed) => format!(
                        "{at} {{ {failed}, .. }} if *{failed} => {},\n{at} {{ .. }} => {},",
                        word("failed"),
                        word("done"),
                        failed = ident(failed),
                    ),
                }
            });
            let arms: Vec<_> = arms.collect();
            ("answer", format!("match answer {{ {} }}", arms.join("\n")))
        }
    };
    format!(
        "{}fn comes_to({takes}: &Self::Answer) -> Option<::prima::op::CameTo> {{ Some({body}) }}",
        if_changed.unwrap_or_default()
    )
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    /// A stream whose subject is `subject`, as its owner's crate has it.
    fn of_subject(subject: serde_json::Value) -> String {
        let family = Family::read(&json!({
            "family": "thread", "owner": "aqua",
            "streams": { "thread.events": {
                "summary": "What happens.", "subject": subject, "item": { "$ref": "#/$defs/Event" },
                "lane": "bulk", "kind": "journal", "replay_window": { "items": 1 },
                "planes": ["external"], "caller": "any", "scope": "thread", "kernel_only": false
            } },
            "$defs": { "Event": { "type": "object", "properties": {} } }
        }));
        fragment(&family).unwrap()
    }

    #[test]
    fn a_type_of_primas_is_held_to_its_schemas_length_too() {
        let entry = json!({ "type": "string", "minLength": 5, "maxLength": 50,
            "x-rust": "prima::EntryRef", "examples": ["r:local.http"] });
        let whole = of_subject(json!({
            "type": "object", "required": ["entry", "each"], "properties": {
                "entry": entry, "last": entry, "each": { "type": "array", "maxItems": 3, "items": entry }
            }
        }));
        let whole: String = whole.split_whitespace().collect();
        for check in [
            r#"check_written("entry",&self.entry,5,50)?;"#,
            r#"ifletSome(value)=&self.last{::prima::op::check_written("last",value,5,50)?;}"#,
            r#"check_each("each",&self.each,|item|{::prima::op::check_written("each",item,5,50)?;Ok(())}"#,
        ] {
            assert!(whole.contains(check), "{check}\n{whole}");
        }
    }

    #[test]
    fn a_subject_says_which_thread_it_names() {
        for (rust, required, said) in [
            ("ThreadRef", true, "Some(subject.at)"),
            ("ThreadRef", false, "subject.at"),
            (
                "ThreadId",
                true,
                "Some(::prima::ThreadRef::Own(subject.at))",
            ),
            (
                "SharedThreadId",
                false,
                "subject.at.map(::prima::ThreadRef::Shared)",
            ),
        ] {
            let required = if required { json!(["at"]) } else { json!([]) };
            let whole = of_subject(json!({
                "type": "object", "required": required, "properties": { "at": {
                    "type": "string", "maxLength": 40, "x-rust": format!("prima::{rust}")
                } }
            }));
            let whole: String = whole.split_whitespace().collect();
            let said = format!("->Option<::prima::ThreadRef>{{{said}}}");
            assert!(whole.contains(&said), "{said}\n{whole}");
        }
        let none = of_subject(json!({ "type": "object", "properties": {} }));
        assert!(
            none.contains("fn thread(_subject: &Self::Subject)"),
            "{none}"
        );
    }
}
