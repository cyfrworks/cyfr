// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `crates/<owner>/src/gen/<family>.rs`: what the owner answers with, and
//! the trait it implements to answer.

use crate::model::{Family, Object, Operation, Stream, Type, halves, pascal};

/// Words Rust keeps for itself that a catalog may use as a name.
const KEYWORDS: [&str; 12] = [
    "as", "enum", "fn", "for", "gen", "in", "match", "move", "ref", "type", "use", "where",
];

fn ident(name: &str) -> String {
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
        super::header(family),
        prettyplease::unparse(&file)
    ))
}

pub fn fragment(family: &Family) -> Result<String, String> {
    let mut writer = Writer {
        family,
        items: Vec::new(),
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
}

const DERIVES: &str = "#[derive(Clone, PartialEq, ::serde::Deserialize, ::serde::Serialize)]";

impl Writer<'_> {
    /// The Rust type of `kind`. One written in place of a reference is
    /// named `name`, and declared.
    fn kind(&mut self, name: &str, kind: &Type) -> String {
        match kind {
            Type::Ref(def) => match self.family.def(def) {
                Type::Object(Object {
                    rust: Some(rust), ..
                })
                | Type::Text {
                    rust: Some(rust), ..
                } => format!("::{rust}"),
                Type::Object(_) | Type::Enum(_) | Type::OneOf(_) => def.clone(),
                other => {
                    let other = other.clone();
                    self.kind(def, &other)
                }
            },
            Type::Text {
                rust: Some(rust), ..
            } => format!("::{rust}"),
            Type::Text { .. } => "String".to_owned(),
            Type::Integer { min, .. } if *min >= 0 => "u64".to_owned(),
            Type::Integer { .. } => "i64".to_owned(),
            Type::Boolean => "bool".to_owned(),
            Type::Document { .. } => "::prima::json::Document".to_owned(),
            Type::List { items, .. } => {
                let item = self.kind(&format!("{name}Item"), items);
                format!("Vec<{item}>")
            }
            Type::Object(_) | Type::Enum(_) | Type::OneOf(_) => {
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
            Type::Object(_) | Type::Enum(_) | Type::OneOf(_) => self.declare(name, kind),
        }
    }

    fn declare(&mut self, name: &str, kind: &Type) {
        match kind {
            Type::Object(object) => {
                let fields = self.fields(name, object, "pub ");
                self.items.push(format!(
                    "{DERIVES}\n#[serde(deny_unknown_fields)]\npub struct {name} {{ {fields} }}"
                ));
                self.closed_debug(name);
                self.bounded(name, object);
            }
            Type::Enum(values) => {
                let cases: Vec<String> = values
                    .iter()
                    .map(|value| {
                        let case = pascal(&value.to_ascii_lowercase());
                        format!("#[serde(rename = {value:?})] {case},")
                    })
                    .collect();
                self.items.push(format!(
                    "#[derive(Clone, Copy, Debug, Eq, PartialEq, ::serde::Deserialize, ::serde::Serialize)]\n\
                     pub enum {name} {{ {} }}",
                    cases.join("\n")
                ));
            }
            Type::OneOf(cases) => {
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
        let checks: Vec<String> = object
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
            Type::Text { rust: Some(_), .. } | Type::Enum(_) | Type::Boolean => None,
            Type::Text { min, max, .. } => Some(format!(
                "::prima::op::check_text({field:?}, {by_ref}, {min}, {max})?;"
            )),
            Type::Integer { min, max } => Some(format!(
                "::prima::op::check_integer({field:?}, i128::from({copied}), {min}, {max})?;"
            )),
            Type::Document { max_bytes } => Some(format!(
                "::prima::op::check_len({field:?}, {at}.bytes(), 0, {max_bytes})?;"
            )),
            Type::Object(_) | Type::OneOf(_) => {
                Some(format!("::prima::op::Bounded::check({by_ref})?;"))
            }
            Type::List { items, min, max } => {
                let own = format!("::prima::op::check_len({field:?}, {at}.len(), {min}, {max})?;");
                Some(match self.check(field, Place::Reference("item"), items) {
                    None => own,
                    Some(each) => format!("{own}\nfor item in {by_ref} {{ {each} }}"),
                })
            }
            Type::Ref(_) => unreachable!("a resolved type is no reference"),
        }
    }

    fn operation(&mut self, op: &Operation) {
        let name = pascal(&op.name);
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
        let reduces = match op.reduces_authority.as_str() {
            "false" => "No",
            "true" => "Yes",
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
                     caller: ::prima::op::CallerClass::{caller},\n\
                     scope: ::prima::op::ScopeClass::{scope},\n\
                     kernel_only: {kernel_only},\n\
                     requestable: {requestable},\n\
                     fresh: {fresh},\n\
                     replay: ::prima::op::Replay::{replay},\n\
                     reduces_authority: ::prima::op::Reduces::{reduces},\n\
                     recorded: {recorded},\n\
                     cli: {cli},\n\
                     mcp: {mcp},\n\
                     resource: {resource},\n\
                 }};\n\
                 type Args = {name}Args;\n\
                 type Answer = {name}Answer;\n\
             }}",
            name_text = op.name,
            owner = self.family.owner,
            effect = pascal(&op.effect),
            planes = planes(&op.planes),
            caller = pascal(&op.caller),
            scope = pascal(&op.scope),
            kernel_only = op.kernel_only,
            requestable = op.requestable,
            replay = pascal(&op.replay),
            recorded = op.recorded,
            cli = op.cli,
            mcp = op.mcp,
        ));
    }

    fn answer(&mut self, name: &str, op: &Operation) {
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
            "{DERIVES}\n#[serde(deny_unknown_fields)]\npub enum {name} {{ {} }}",
            cases.join("\n")
        ));
        self.closed_debug(&name);
    }

    fn stream(&mut self, stream: &Stream) {
        let name = pascal(&stream.name);
        self.items
            .push(format!("/// {}\npub struct {name};", stream.summary));
        self.declare(
            &format!("{name}Subject"),
            &Type::Object(stream.subject.clone()),
        );
        let item = self.kind(&stream.item, &Type::Ref(stream.item.clone()));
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
        ));
    }

    fn handlers(&mut self) {
        let family = &self.family.name;
        let mut methods = Vec::new();
        for op in &self.family.operations {
            let name = pascal(&op.name);
            methods.push(format!(
                "/// {}\nfn {}(&self, call: ::sanctum::Admitted<{name}>)\n\
                 -> ::prima::task::BoxFuture<'_, Result<{name}Answer, ::prima::Refusal>>;",
                op.summary,
                ident(halves(&op.name).1),
            ));
        }
        for stream in &self.family.streams {
            let (name, item) = (pascal(&stream.name), &stream.item);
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
    }
}

fn planes(planes: &[String]) -> String {
    let named: Vec<String> = planes
        .iter()
        .map(|plane| format!("::prima::Plane::{}", pascal(plane)))
        .collect();
    format!("&[{}]", named.join(", "))
}
