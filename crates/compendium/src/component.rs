// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A reagent's bytes, read whole before they are stored and never run.
//!
//! ```text
//! bytes -> component -> features -> imports -> WIT -> functions
//! ```
//!
//! Each step refuses what the next would trust. What is stored is a
//! WebAssembly component of the features the runner's engine turns on, that
//! imports what the runner links for it: CYFR's own interfaces as
//! `wit/host.wit` declares them, and those of WASI that a language's standard
//! library is built on. Its functions are those its WIT describes.

use std::collections::BTreeMap;

use prima::json::{self, Value, object};
use prima::{Class, Reason, Refusal};
use wasmparser::{Validator, WasmFeatures};
use wit_parser::decoding::{self, DecodedWasm};
use wit_parser::{
    Docs, Function, FunctionKind, Handle, InterfaceId, Resolve, Type, TypeDefKind, TypeId,
    UnresolvedPackageGroup, WorldId, WorldItem, WorldKey,
};

use crate::bundle::Files;

/// The most bytes a reagent's component spans.
pub(crate) const MAX_REAGENT_BYTES: usize = 16 * 1024 * 1024;
/// The most a version's WIT comes to: so many files, of so many bytes.
pub(crate) const WIT_BOUNDS: crate::bundle::Bounds = crate::bundle::Bounds {
    files: 64,
    file_bytes: 256 * 1024,
    bytes: 1024 * 1024,
};
/// The most a reagent's functions span as their document, which one answer
/// has whole.
pub(crate) const MAX_FUNCTIONS_BYTES: usize = 220 * 1024;
/// A type is written out wherever it is used, so a few lines of WIT can
/// name more than any memory holds.
const MAX_NODES: usize = 50_000;
/// The most types nested in one another, which is WebAssembly's own bound.
const MAX_DEPTH: usize = 100;

/// What a component begins with: the magic, then the version and the layer
/// of a component.
const COMPONENT: [u8; 8] = [0x00, 0x61, 0x73, 0x6d, 0x0d, 0x00, 0x01, 0x00];

const INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("reagent_invalid"),
    "The reagent is not a WebAssembly component.",
);
const FEATURE_REFUSED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("reagent_feature_refused"),
    "The reagent uses a WebAssembly feature this runtime does not admit.",
);
const IMPORT_REFUSED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("reagent_import_refused"),
    "The reagent imports something CYFR does not offer a reagent.",
);
const WIT_INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("wit_invalid"),
    "The reagent's WIT does not read.",
);
const TOO_LARGE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("entry_too_large"),
    "The entry is too large.",
);

/// The features no reagent may use, by wasmparser's names: each one its
/// defaults admit and the runner's engine does not turn on
/// (`tests/fixtures/reagent_features.json`).
const REFUSED: [(&str, WasmFeatures); 13] = [
    ("cm-async-stackful", WasmFeatures::CM_ASYNC_STACKFUL),
    (
        "cm-more-async-builtins",
        WasmFeatures::CM_MORE_ASYNC_BUILTINS,
    ),
    ("cm-error-context", WasmFeatures::CM_ERROR_CONTEXT),
    ("cm-threading", WasmFeatures::CM_THREADING),
    ("gc", WasmFeatures::GC),
    ("gc-types", WasmFeatures::GC_TYPES),
    ("exceptions", WasmFeatures::EXCEPTIONS),
    ("legacy-exceptions", WasmFeatures::LEGACY_EXCEPTIONS),
    ("threads", WasmFeatures::THREADS),
    ("memory64", WasmFeatures::MEMORY64),
    ("cm-map", WasmFeatures::CM_MAP),
    ("cm-implements", WasmFeatures::CM_IMPLEMENTS),
    ("compact-imports", WasmFeatures::COMPACT_IMPORTS),
];

/// CYFR's own interfaces, the one world a reagent imports from.
const HOST_WIT: &str = include_str!("../../../wit/host.wit");
const HOST_WORLD: &str = "reagent";
/// The packages of WASI 0.2 a reagent may import from. The runner links them
/// and grants nothing through them: no folder, no variable, no input. It
/// links `sockets` too and refuses each call of it, so a reagent that means
/// to use one is told here: `cyfr:host/http` is its one way out.
const WASI: [&str; 5] = ["cli", "clocks", "filesystem", "io", "random"];

/// Valid WebAssembly of the features that are admitted, or why not. What is
/// invalid without the refused ones and valid with them uses one.
fn admitted(bytes: &[u8]) -> Result<(), Refusal> {
    let none = WasmFeatures::empty();
    let refused = REFUSED
        .iter()
        .fold(none, |all, (_, feature)| all | *feature);
    let valid = |features: WasmFeatures| {
        let mut validator = Validator::new_with_features(features);
        validator.validate_all(bytes).is_ok()
    };
    if valid(WasmFeatures::default() - refused) {
        Ok(())
    } else if valid(WasmFeatures::default()) {
        Err(FEATURE_REFUSED)
    } else {
        Err(INVALID)
    }
}

/// The functions of a reagent whose bytes are `bytes` and whose WIT is
/// `wit`, as their document: what `prima::form` reads a call by.
pub(crate) fn read(bytes: &[u8], wit: &Files) -> Result<Value, Refusal> {
    if bytes.len() > MAX_REAGENT_BYTES {
        return Err(TOO_LARGE);
    }
    // A core module validates too, and is no component.
    if !bytes.starts_with(&COMPONENT) {
        return Err(INVALID);
    }
    admitted(bytes)?;
    let decoded = decoding::decode(bytes).map_err(|_| INVALID)?;
    // A WIT package encoded as WebAssembly has nothing to run.
    let DecodedWasm::Component(resolve, world) = decoded else {
        return Err(INVALID);
    };
    imports(&resolve, world)?;
    let functions = functions(&folder(wit)?, &resolve, world)?;
    if prima::json::write(&functions).len() > MAX_FUNCTIONS_BYTES {
        return Err(TOO_LARGE);
    }
    Ok(functions)
}

/// Fails unless every import is one the runner links: WASI's, or one of
/// `wit/host.wit`'s, each function of which is there with the types it is
/// declared with.
fn imports(resolve: &Resolve, world: WorldId) -> Result<(), Refusal> {
    let mut host = Resolve::default();
    let package = host.push_source("host.wit", HOST_WIT);
    let package = package.map_err(|_| IMPORT_REFUSED)?;
    let offered = &host.packages[package];
    let offers = offered.worlds.get(HOST_WORLD).ok_or(IMPORT_REFUSED)?;
    let declared = |id: InterfaceId| {
        let interface = &resolve.interfaces[id];
        let of = resolve.packages.get(interface.package?)?;
        let ours = of.name == offered.name;
        let named = interface.name.as_ref().filter(|_| ours)?;
        offered.interfaces.get(named).copied()
    };
    for (key, item) in &resolve.worlds[world].imports {
        let WorldItem::Interface { id, .. } = item else {
            return Err(IMPORT_REFUSED);
        };
        let asked = matches!(key, WorldKey::Interface(_)).then_some(*id);
        let asked = asked.ok_or(IMPORT_REFUSED)?;
        if is_wasi(resolve, asked) {
            continue;
        }
        let at = declared(asked).ok_or(IMPORT_REFUSED)?;
        let imported =
            |item: &WorldItem| matches!(item, WorldItem::Interface { id, .. } if *id == at);
        if !host.worlds[*offers].imports.values().any(imported) {
            return Err(IMPORT_REFUSED);
        }
        for (name, function) in &resolve.interfaces[*id].functions {
            let there = host.interfaces[at].functions.get(name);
            let there = there.ok_or(IMPORT_REFUSED)?;
            // A component carries none of its WIT's docs.
            let plain = |(params, result)| (undocumented(&params), undocumented(&result));
            let same = there.kind == function.kind
                && plain(signature(&host, there)?) == plain(signature(resolve, function)?);
            same.then_some(()).ok_or(IMPORT_REFUSED)?;
        }
    }
    Ok(())
}

fn is_wasi(resolve: &Resolve, id: InterfaceId) -> bool {
    let package = resolve.interfaces[id].package;
    let package = package.and_then(|id| resolve.packages.get(id));
    package.is_some_and(|it| {
        let version = it.name.version.as_ref();
        it.name.namespace == "wasi"
            && WASI.contains(&&*it.name.name)
            && version.is_some_and(|at| (at.major, at.minor) == (0, 2) && at.pre.is_empty())
    })
}

/// Every package of a WIT folder: the files at its root are one, and each
/// folder of `deps/` is another.
fn folder(files: &Files) -> Result<Resolve, Refusal> {
    WIT_BOUNDS.hold(files)?;
    let mut packages: BTreeMap<&str, Vec<(&str, &str)>> = BTreeMap::new();
    for (path, bytes) in files {
        let text = std::str::from_utf8(bytes).map_err(|_| WIT_INVALID)?;
        let package = match path.strip_prefix("deps/") {
            Some(below) => below.split_once('/').map_or(below, |(package, _)| package),
            None => "",
        };
        if !path.ends_with(".wit") || (package.is_empty() && path.contains('/')) {
            return Err(WIT_INVALID);
        }
        packages.entry(package).or_default().push((path, text));
    }
    let mut groups = packages.into_iter().map(|(name, files)| {
        let mut map = wit_parser::SourceMap::default();
        for (path, text) in files {
            map.push(path.as_ref(), text);
        }
        let group = map.parse().map_err(|_| WIT_INVALID)?;
        Ok::<(&str, UnresolvedPackageGroup), Refusal>((name, group))
    });
    // The root's own sorts first: its name is no text.
    let (_, main) = groups.next().ok_or(WIT_INVALID)??;
    let deps = groups.map(|group| group.map(|(_, group)| group));
    let deps = deps.collect::<Result<Vec<_>, _>>()?;
    let mut resolve = Resolve::default();
    resolve.push_groups(main, deps).map_err(|_| WIT_INVALID)?;
    Ok(resolve)
}

/// One function as its document has it, without its docs: what two spellings
/// of it agree in.
type Described = BTreeMap<String, BTreeMap<String, Value>>;

/// The functions document of the component `binary`, from the exports of its
/// one world, with the docs `described` has of each. Fails at a function the
/// two do not have alike. A world of `cyfr:host` is never the reagent's.
fn functions(described: &Resolve, binary: &Resolve, world: WorldId) -> Result<Value, Refusal> {
    let shipped = exported(binary, world)?;
    let ours = |id: WorldId| {
        let package = described.worlds[id].package;
        let package = package.and_then(|id| described.packages.get(id));
        !package.is_some_and(|it| it.name.namespace == "cyfr" && it.name.name == "host")
    };
    let worlds = described
        .worlds
        .iter()
        .map(|(id, _)| id)
        .filter(|id| ours(*id));
    let mut same = None;
    for id in worlds {
        let found = exported(described, id)?;
        if found.keys().eq(shipped.keys()) {
            same = Some(found);
            break;
        }
    }
    const NO_WORLD: &str = "no world of the WIT exports what the reagent does";
    let same = same.ok_or_else(|| mismatch(NO_WORLD))?;
    let flat =
        |found: Described| -> BTreeMap<String, Value> { found.into_values().flatten().collect() };
    let (described, shipped) = (flat(same), flat(shipped));
    for name in described.keys().chain(shipped.keys()) {
        let sides = (described.get(name), shipped.get(name));
        let (Some(said), Some(does)) = sides else {
            return Err(mismatch(name));
        };
        if undocumented(said) != undocumented(does) {
            return Err(mismatch(name));
        }
    }
    Ok(Value::List(described.into_values().collect()))
}

/// The reagent's WIT is not of its bytes, first at `at`: a function's name,
/// which its author wrote.
fn mismatch(at: &str) -> Refusal {
    let shown: String = at.chars().filter(|c| !c.is_control()).take(120).collect();
    Refusal {
        message: format!("The reagent's WIT does not describe it: {shown}.").into(),
        ..Refusal::new(
            Class::InvalidArgument,
            Reason::new("wit_mismatch"),
            "The reagent's WIT does not describe it.",
        )
    }
}

fn exported(resolve: &Resolve, world: WorldId) -> Result<Described, Refusal> {
    let mut exports = Described::new();
    for (key, item) in &resolve.worlds[world].exports {
        match item {
            WorldItem::Function(function) => {
                let name = function.name.clone();
                let entry = entry(resolve, &name, function)?;
                exports.insert(name.clone(), BTreeMap::from([(name, entry)]));
            }
            WorldItem::Interface { id, .. } => {
                let export = match key {
                    WorldKey::Name(name) => name.clone(),
                    WorldKey::Interface(id) => resolve.id_of(*id).ok_or(WIT_INVALID)?,
                };
                let mut held = BTreeMap::new();
                for (name, function) in &resolve.interfaces[*id].functions {
                    let free = matches!(
                        function.kind,
                        FunctionKind::Freestanding | FunctionKind::AsyncFreestanding
                    );
                    if free {
                        let name = format!("{export}#{name}");
                        let entry = entry(resolve, &name, function)?;
                        held.insert(name, entry);
                    }
                }
                exports.insert(export, held);
            }
            WorldItem::Type { .. } => {}
        }
    }
    Ok(exports)
}

fn docs(docs: &Docs) -> Value {
    docs.contents.as_deref().unwrap_or_default().into()
}

/// What a function takes and answers.
fn signature(resolve: &Resolve, function: &Function) -> Result<(Value, Value), Refusal> {
    let mut writes = Notation { resolve, nodes: 0 };
    let params = function.params.iter().map(|param| {
        let ty = writes.ty(&param.ty, 0)?;
        Ok(object([("name", param.name.as_str().into()), ("type", ty)]))
    });
    let params = Value::List(params.collect::<Result<_, Refusal>>()?);
    let result = writes.maybe(function.result.as_ref(), 0)?;
    Ok((params, result))
}

fn entry(resolve: &Resolve, name: &str, function: &Function) -> Result<Value, Refusal> {
    let (params, result) = signature(resolve, function)?;
    let formed = |ty: &Value| prima::form::Type::read(ty).is_ok();
    let takes = params.as_list().unwrap_or_default().iter();
    let takes = takes.filter_map(|param| param.get("type")).all(formed);
    let json = takes && (result == Value::Null || formed(&result));
    Ok(object([
        ("name", name.into()),
        ("docs", docs(&function.docs)),
        ("params", params),
        ("result", result),
        ("json", Value::Bool(json)),
    ]))
}

/// Writes types out: each inline, an alias as what it names.
struct Notation<'r> {
    resolve: &'r Resolve,
    nodes: usize,
}

impl Notation<'_> {
    fn maybe(&mut self, ty: Option<&Type>, depth: usize) -> Result<Value, Refusal> {
        ty.map_or(Ok(Value::Null), |ty| self.ty(ty, depth))
    }

    fn ty(&mut self, ty: &Type, depth: usize) -> Result<Value, Refusal> {
        self.nodes += 1;
        if self.nodes > MAX_NODES || depth > MAX_DEPTH {
            return Err(TOO_LARGE);
        }
        Ok(match ty {
            Type::Bool => "bool".into(),
            Type::U8 => "u8".into(),
            Type::U16 => "u16".into(),
            Type::U32 => "u32".into(),
            Type::U64 => "u64".into(),
            Type::S8 => "s8".into(),
            Type::S16 => "s16".into(),
            Type::S32 => "s32".into(),
            Type::S64 => "s64".into(),
            Type::F32 => "f32".into(),
            Type::F64 => "f64".into(),
            Type::Char => "char".into(),
            Type::String => "string".into(),
            Type::ErrorContext => "error-context".into(),
            Type::Id(id) => return self.defined(*id, depth + 1),
        })
    }

    fn defined(&mut self, id: TypeId, depth: usize) -> Result<Value, Refusal> {
        let resolve = self.resolve;
        let of = &resolve.types[id];
        let named = |key: &str, members: Vec<Value>| {
            object([
                ("name", of.name.as_deref().unwrap_or_default().into()),
                ("docs", docs(&of.docs)),
                (key, Value::List(members)),
            ])
        };
        let label = |name: &str, said: &Docs| object([("name", name.into()), ("docs", docs(said))]);
        let (kind, value) = match &of.kind {
            TypeDefKind::Type(target) => return self.ty(target, depth),
            TypeDefKind::Resource => {
                let name = of.name.as_deref().unwrap_or_default();
                ("resource", name.into())
            }
            TypeDefKind::Handle(Handle::Own(id)) => ("own", self.resource(*id, depth)?),
            TypeDefKind::Handle(Handle::Borrow(id)) => ("borrow", self.resource(*id, depth)?),
            TypeDefKind::List(of) => ("list", self.ty(of, depth)?),
            TypeDefKind::Option(of) => ("option", self.ty(of, depth)?),
            TypeDefKind::Stream(of) => ("stream", self.maybe(of.as_ref(), depth)?),
            TypeDefKind::Future(of) => ("future", self.maybe(of.as_ref(), depth)?),
            TypeDefKind::Tuple(of) => {
                let types = of.types.iter().map(|ty| self.ty(ty, depth));
                ("tuple", Value::List(types.collect::<Result<_, _>>()?))
            }
            TypeDefKind::Result(of) => {
                let ok = self.maybe(of.ok.as_ref(), depth)?;
                let err = self.maybe(of.err.as_ref(), depth)?;
                ("result", object([("ok", ok), ("err", err)]))
            }
            TypeDefKind::Record(of) => {
                let fields = of.fields.iter().map(|field| {
                    Ok(object([
                        ("name", field.name.as_str().into()),
                        ("type", self.ty(&field.ty, depth)?),
                        ("docs", docs(&field.docs)),
                    ]))
                });
                let fields = fields.collect::<Result<_, Refusal>>()?;
                ("record", named("fields", fields))
            }
            TypeDefKind::Variant(of) => {
                let cases = of.cases.iter().map(|case| {
                    Ok(object([
                        ("name", case.name.as_str().into()),
                        ("type", self.maybe(case.ty.as_ref(), depth)?),
                        ("docs", docs(&case.docs)),
                    ]))
                });
                let cases = cases.collect::<Result<_, Refusal>>()?;
                ("variant", named("cases", cases))
            }
            TypeDefKind::Enum(of) => {
                let cases = of.cases.iter().map(|case| label(&case.name, &case.docs));
                ("enum", named("cases", cases.collect()))
            }
            TypeDefKind::Flags(of) => {
                let flags = of.flags.iter().map(|flag| label(&flag.name, &flag.docs));
                ("flags", named("flags", flags.collect()))
            }
            // Neither has a notation, and no engine here admits the first.
            TypeDefKind::Map(..) | TypeDefKind::FixedLengthList(..) | TypeDefKind::Unknown => {
                return Err(WIT_INVALID);
            }
        };
        Ok(object([(kind, value)]))
    }

    /// The name of the resource a handle holds, through any alias of it.
    fn resource(&self, id: TypeId, depth: usize) -> Result<Value, Refusal> {
        let of = &self.resolve.types[id];
        match &of.kind {
            TypeDefKind::Type(Type::Id(target)) if depth <= MAX_DEPTH => {
                self.resource(*target, depth + 1)
            }
            TypeDefKind::Resource => Ok(of.name.as_deref().unwrap_or_default().into()),
            _ => Err(WIT_INVALID),
        }
    }
}

/// `value` without what its docs say. A notation's own members are never a
/// name WIT spells, so every `docs` is a comment.
fn undocumented(value: &Value) -> Value {
    match value {
        Value::Object(members) => {
            let said = members.iter().map(|(name, value)| {
                let value = if name == "docs" {
                    Value::Null
                } else {
                    undocumented(value)
                };
                (name.to_owned(), value)
            });
            Value::Object(said.collect())
        }
        Value::List(items) => Value::List(items.iter().map(undocumented).collect()),
        Value::Null | Value::Bool(_) | Value::Integer(_) | Value::Float(_) | Value::Text(_) => {
            value.clone()
        }
    }
}

/// A functions document that came with a component, held to the one made
/// from it.
pub(crate) fn same_functions(document: &[u8], made: &Value) -> Result<(), Refusal> {
    let read = json::read(document).map_err(|_| WIT_INVALID)?;
    let canonical = |value| prima::jcs::canonical(value).map_err(|_| WIT_INVALID);
    if canonical(&read)? == canonical(made)? {
        Ok(())
    } else {
        Err(mismatch("its functions are not those of its bytes"))
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use std::path::Path;

    use prima::testkit::{unhex, vectors};
    use wit_component::{ComponentEncoder, StringEncoding, dummy_module, embed_component_metadata};
    use wit_parser::ManglingAndAbi;

    use super::*;

    fn root() -> &'static Path {
        Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/../.."))
    }

    /// A component of `world` that does nothing.
    fn made(resolve: &Resolve, world: WorldId) -> Vec<u8> {
        let mangling = ManglingAndAbi::Legacy(wit_parser::LiftLowerAbi::Sync);
        let mut module = dummy_module(resolve, world, mangling);
        embed_component_metadata(&mut module, resolve, world, StringEncoding::UTF8, false).unwrap();
        let mut encoder = ComponentEncoder::default();
        encoder.module(&module).unwrap().validate(true);
        encoder.encode().unwrap()
    }

    /// The component that exports what the world `named` of `wit` does.
    pub(crate) fn component(wit: &Files, named: &str) -> Vec<u8> {
        let resolve = folder(wit).unwrap();
        let world = resolve.worlds.iter().find(|(_, world)| world.name == named);
        made(&resolve, world.unwrap().0)
    }

    pub(crate) fn wit(text: &str) -> Files {
        Files::from([("world.wit".to_owned(), text.as_bytes().to_vec())])
    }

    fn read_folder(path: &Path, below: &str, files: &mut Files) {
        for entry in std::fs::read_dir(path).unwrap() {
            let entry = entry.unwrap();
            let name = format!("{below}{}", entry.file_name().to_str().unwrap());
            if entry.path().is_dir() {
                read_folder(&entry.path(), &format!("{name}/"), files);
            } else {
                files.insert(name, std::fs::read(entry.path()).unwrap());
            }
        }
    }

    #[test]
    fn every_feature_is_admitted_or_refused_as_the_runner_does() {
        let vectors = vectors("reagent_features");
        let names: Vec<_> = REFUSED.iter().map(|(name, _)| *name).collect();
        assert_eq!(vectors.texts("refused"), names);
        let mut met = BTreeMap::new();
        for case in vectors.cases("cases") {
            let bytes = match case["path"].as_str() {
                Some(path) => std::fs::read(root().join(path)).unwrap(),
                None => unhex(&case["hex"]),
            };
            let outcome = match admitted(&bytes) {
                Ok(()) => "admitted".to_owned(),
                Err(why) => why.reason.as_str().to_owned(),
            };
            assert_eq!(
                outcome,
                case["outcome"].as_str().unwrap(),
                "{}",
                case["why"]
            );
            *met.entry(outcome).or_insert(0) += 1;
        }
        assert_eq!(met.len(), 3, "{met:?}");
    }

    /// A document as a test compares it: `serde_json`'s, whatever the order
    /// of its members.
    fn plain(value: &Value) -> serde_json::Value {
        serde_json::from_str(&json::write(value)).unwrap()
    }

    #[test]
    fn a_functions_document_is_the_one_every_reader_is_held_to() {
        let vectors = vectors("json_form");
        for case in vectors.cases("functions") {
            let files = match case["wit_folder"].as_str() {
                Some(path) => {
                    let mut files = Files::new();
                    read_folder(&root().join(path), "", &mut files);
                    files
                }
                None => wit(case["wit"].as_str().unwrap()),
            };
            let resolve = folder(&files).unwrap();
            // The one of its worlds that is not the host's.
            let world = resolve.worlds.iter().find(|(_, world)| {
                let package = &resolve.packages[world.package.unwrap()];
                package.name.namespace != "cyfr" && !world.exports.is_empty()
            });
            let bytes = made(&resolve, world.unwrap().0);
            let DecodedWasm::Component(binary, world) = decoding::decode(&bytes).unwrap() else {
                panic!("a component")
            };
            let document = functions(&resolve, &binary, world).unwrap();
            assert_eq!(plain(&document), case["functions"], "{}", case["why"]);
        }
    }

    #[test]
    fn a_wit_that_is_not_the_reagents_is_refused_where_it_first_differs() {
        let mut met = 0;
        for case in vectors("json_form").cases("mismatches") {
            let detail = case["detail"].as_str().unwrap();
            // A WIT package encoded as WebAssembly is no component, and is
            // refused before its functions are looked for.
            if detail.starts_with("exports: the binary holds") {
                continue;
            }
            let (Some(said), Some(does)) =
                (case["folder_wit"].as_str(), case["binary_wit"].as_str())
            else {
                continue;
            };
            let (Ok(described), Ok(binary)) = (folder(&wit(said)), folder(&wit(does))) else {
                continue;
            };
            let Some((world, _)) = binary.worlds.iter().next() else {
                continue;
            };
            let refused = functions(&described, &binary, world).unwrap_err();
            assert_eq!(refused.reason.as_str(), "wit_mismatch", "{detail}");
            if let Some((function, _)) = detail.split_once(": ").filter(|(at, _)| *at != "exports")
            {
                assert!(
                    refused.message.contains(function),
                    "{detail}: {}",
                    refused.message
                );
            }
            met += 1;
        }
        assert_eq!(met, 10);
    }

    #[test]
    fn a_reagent_imports_the_hosts_interfaces_as_they_are_declared() {
        let host = |body: &str| {
            Files::from([
                ("world.wit".to_owned(), body.as_bytes().to_vec()),
                (
                    "deps/cyfr-host/host.wit".to_owned(),
                    HOST_WIT.as_bytes().to_vec(),
                ),
            ])
        };
        let good = host(
            "package local:good@1.0.0;\nworld good { import cyfr:host/clock@1.0.0; \
             import cyfr:host/http@1.0.0; export ready: func() -> bool; }",
        );
        let functions = read(&component(&good, "good"), &good).unwrap();
        assert_eq!(functions.as_list().unwrap().len(), 1);

        // Another host's, one of the reagent's own, and a bare function.
        let own = wit(
            "package other:host@1.0.0;\ninterface clock { now: func() -> u64; }\n\
             world bad { import clock; export ready: func() -> bool; }",
        );
        let bare =
            wit("package a:b;\nworld bad { import f: func(); export ready: func() -> bool; }");
        // CYFR's own name, and not what CYFR declares under it.
        let forged = wit(
            "package cyfr:host@1.0.0;\ninterface clock { now: func(at: string) -> string; }\n\
             world bad { import clock; export ready: func() -> bool; }",
        );
        let unheard = wit(
            "package cyfr:host@1.0.0;\ninterface root { shell: func(line: string); }\n\
             world bad { import root; export ready: func() -> bool; }",
        );
        let newer = wit(
            "package cyfr:host@2.0.0;\ninterface clock { now: func() -> u64; }\n\
             world bad { import clock; export ready: func() -> bool; }",
        );
        // WASI's way out, and a WASI the runner does not link.
        let wasi = |package: &str| {
            let text = format!(
                "package {package};\ninterface i {{ f: func(); }}\n\
                 world bad {{ import i; export ready: func() -> bool; }}"
            );
            wit(&text)
        };
        let linked = wasi("wasi:cli@0.2.6");
        assert!(read(&component(&linked, "bad"), &linked).is_ok());
        let (sockets, later) = (wasi("wasi:sockets@0.2.6"), wasi("wasi:cli@0.3.0"));
        for files in [own, bare, forged, unheard, newer, sockets, later] {
            let refused = read(&component(&files, "bad"), &files).unwrap_err();
            assert_eq!(refused.reason.as_str(), "reagent_import_refused");
        }
    }

    #[test]
    fn a_few_lines_of_wit_do_not_write_out_more_than_any_memory_holds() {
        let mut text = "package a:b;\ninterface api {\nrecord t0 { a: u8, b: u8 }\n".to_owned();
        for n in 1..40 {
            text += &format!("record t{n} {{ a: t{p}, b: t{p} }}\n", p = n - 1);
        }
        text += "f: func(of: t39);\n}\nworld w { export api; }";
        let resolve = folder(&wit(&text)).unwrap();
        let world = resolve.worlds.iter().next().unwrap().0;
        assert_eq!(exported(&resolve, world).unwrap_err(), TOO_LARGE);
    }

    #[test]
    fn what_is_no_component_is_refused() {
        let module = b"\0asm\x01\0\0\0";
        let cut = component(&wit("package a:b;\nworld w { export f: func(); }"), "w");
        for bytes in [&b""[..], module, &COMPONENT[..7], &cut[..cut.len() - 1]] {
            let refused = read(bytes, &Files::new()).unwrap_err();
            assert_eq!(refused.reason.as_str(), "reagent_invalid");
        }
        // Whole, and with no WIT.
        let refused = read(&cut, &Files::new()).unwrap_err();
        assert_eq!(refused.reason.as_str(), "wit_invalid");
    }
}
