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

use std::collections::{BTreeMap, BTreeSet};
use std::sync::LazyLock;

use prima::digest::Digest;
use prima::json::{self, Value, object};
use prima::{Class, Reason, Refusal};
use serde::{Deserialize, Serialize};
use wasmparser::{Encoding, Parser, Payload, Validator, WasmFeatures};
use wit_parser::decoding::{self, DecodedWasm};
use wit_parser::{
    Docs, Function, FunctionKind, Handle, InterfaceId, Resolve, Type, TypeDefKind, TypeId,
    UnresolvedPackage, UnresolvedPackageGroup, WorldId, WorldItem, WorldKey,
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
/// has whole. A type is written out wherever it is used, so a few lines of
/// WIT can name more than any memory holds.
pub(crate) const MAX_FUNCTIONS_BYTES: usize = 220 * 1024;
/// The most a WIT folder names, over all its packages. Its reader copies
/// what a world holds into every world that includes it, and once more for
/// each name an include gives it, so a folder is counted before it is
/// resolved.
const MAX_WORLDS: usize = 32;
const MAX_INTERFACES: usize = 512;
/// Of functions with what they take, types with their members, imports,
/// exports and includes.
const MAX_ITEMS: usize = 4_096;
/// Of all the copies there can be: of its items, and of its text, which is
/// where every name and all docs are from. A folder that has every package of
/// WASI 0.2 beside its own is within both.
const MAX_COPIED_ITEMS: usize = 2 * MAX_WORLDS * MAX_ITEMS;
const MAX_COPIED_BYTES: usize = 32 * 1024 * 1024;
/// The most a function takes. The reader holds each name to all before it.
const MAX_ARGUMENTS: usize = 256;
/// The most types nested in one another, which is WebAssembly's own bound.
const MAX_DEPTH: usize = 100;

/// What a component begins with: the magic, then the version and the layer
/// of a component.
const COMPONENT: [u8; 8] = [0x00, 0x61, 0x73, 0x6d, 0x0d, 0x00, 0x01, 0x00];

const INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("reagent_invalid"),
    "The reagent isn't a WebAssembly component.",
);
const FEATURE_REFUSED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("reagent_feature_refused"),
    "The reagent uses a WebAssembly feature that CYFR doesn't support.",
);
const IMPORT_REFUSED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("reagent_import_refused"),
    "The reagent imports something that CYFR doesn't provide.",
);
const WIT_INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("wit_invalid"),
    "The reagent's WIT couldn't be read.",
);
const TOO_LARGE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("entry_too_large"),
    "The entry is too large.",
);

const NAME_TOO_LONG: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("wit_invalid"),
    "A function's name, with the interface it is in, can have at most 200 characters.",
);

/// The features no reagent may use, by wasmparser's names: each one its
/// defaults admit and the runner's engine does not turn on
/// (`contracts/vectors/reagent_features.json`).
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
/// The interfaces of WASI 0.2 a reagent may import: every one the runner
/// links, each of its functions with what it takes and answers. The runner
/// grants nothing through them: no folder, no variable, no input. It links
/// `sockets` too and refuses each call of it, so a reagent that means to use
/// one is told here: `cyfr:host/http` is its one way out.
static WASI: LazyLock<Linked> = LazyLock::new(|| {
    let written: WrittenWasi = serde_json::from_str(include_str!("wasi.json")).unwrap_or_default();
    written.interfaces
});

/// Each interface, by `wasi:package/interface`.
type Linked = BTreeMap<String, LinkedInterface>;

/// What the runner links of one interface.
#[derive(Debug, Serialize, Deserialize)]
struct LinkedInterface {
    /// The digest of each function's signature, by its name.
    functions: BTreeMap<String, Digest>,
    /// The resources it defines.
    resources: BTreeSet<String>,
}

/// `wasi.json`. One that does not read links nothing.
#[derive(Default, Deserialize)]
struct WrittenWasi {
    interfaces: Linked,
}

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
/// `wit`, as their document: what a call is read by (`json_form.json`).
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

/// How many reagents are built into the one whose bytes are `bytes`, counted
/// from them alone. Each part of a composed reagent is a component with a
/// memory of its own, the reagent itself among them.
pub(crate) fn libraries(bytes: &[u8]) -> Result<u64, Refusal> {
    let mut parts = 0;
    // What the reader is in, from the outermost: each component with whether
    // a module of its own has a memory, and none for a module.
    let mut within: Vec<Option<bool>> = Vec::new();
    for payload in Parser::new(0).parse_all(bytes) {
        match payload.map_err(|_| INVALID)? {
            Payload::Version { encoding, .. } => {
                within.push((encoding == Encoding::Component).then_some(false));
            }
            Payload::MemorySection(memories) if memories.count() > 0 => {
                if let Some(Some(has_memory)) = within.iter_mut().rev().nth(1) {
                    *has_memory = true;
                }
            }
            Payload::End(_) => parts += u64::from(within.pop() == Some(Some(true))),
            _ => {}
        }
    }
    Ok(parts.saturating_sub(1))
}

/// Fails unless every import is one the runner links: of WASI's interfaces or
/// of `wit/host.wit`'s, each function of which is there with the types it is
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
        if let Some(linked) = wasi(resolve, asked) {
            supplied(resolve, asked, &|name| {
                if linked.functions.contains_key(name) {
                    Some(Supplied::Function)
                } else {
                    linked.resources.get(name).map(|_| Supplied::Resource)
                }
            })?;
            for (name, function) in &resolve.interfaces[asked].functions {
                let there = linked.functions.get(name).ok_or(IMPORT_REFUSED)?;
                let same = spelt(resolve, function)? == *there;
                same.then_some(()).ok_or(IMPORT_REFUSED)?;
            }
            continue;
        }
        let at = declared(asked).ok_or(IMPORT_REFUSED)?;
        let imported =
            |item: &WorldItem| matches!(item, WorldItem::Interface { id, .. } if *id == at);
        if !host.worlds[*offers].imports.values().any(imported) {
            return Err(IMPORT_REFUSED);
        }
        supplied(resolve, asked, &|name| {
            let there = &host.interfaces[at];
            if there.functions.contains_key(name) {
                return Some(Supplied::Function);
            }
            let defined = there.types.get(name)?;
            matches!(host.types[*defined].kind, TypeDefKind::Resource).then_some(Supplied::Resource)
        })?;
        for (name, function) in &resolve.interfaces[*id].functions {
            let there = host.interfaces[at].functions.get(name);
            let there = there.ok_or(IMPORT_REFUSED)?;
            // A component carries none of its WIT's docs.
            let plain = |(params, result)| (undocumented(&params), undocumented(&result));
            let same = there.kind == function.kind
                && plain(signature(&host, there, &mut Room::new())?)
                    == plain(signature(resolve, function, &mut Room::new())?);
            same.then_some(()).ok_or(IMPORT_REFUSED)?;
        }
    }
    Ok(())
}

/// What the runner has in an interface under one name.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Supplied {
    Function,
    Resource,
}

/// Fails unless every resource the interface `id` defines is one the runner
/// has there. One it only uses is another import's, and is held to that:
/// under a name the runner has anything by, it would be held to that thing.
/// Any other type is no more than a name for one.
fn supplied(
    resolve: &Resolve,
    id: InterfaceId,
    there: &dyn Fn(&str) -> Option<Supplied>,
) -> Result<(), Refusal> {
    for (name, id) in &resolve.interfaces[id].types {
        let is_met = match resolve.types[*id].kind {
            TypeDefKind::Resource => there(name) == Some(Supplied::Resource),
            TypeDefKind::Type(Type::Id(of)) if is_resource(resolve, of) => there(name).is_none(),
            _ => true,
        };
        is_met.then_some(()).ok_or(IMPORT_REFUSED)?;
    }
    Ok(())
}

/// Whether `id` is a resource, by whatever name it is used.
fn is_resource(resolve: &Resolve, mut id: TypeId) -> bool {
    while let TypeDefKind::Type(Type::Id(of)) = resolve.types[id].kind {
        id = of;
    }
    matches!(resolve.types[id].kind, TypeDefKind::Resource)
}

/// What the runner links of the interface `id`, if it is one of WASI 0.2's
/// that it links: whichever 0.2 a reagent was built for is met by its own.
fn wasi(resolve: &Resolve, id: InterfaceId) -> Option<&'static LinkedInterface> {
    let interface = &resolve.interfaces[id];
    let package = &resolve.packages.get(interface.package?)?.name;
    let at = package.version.as_ref()?;
    let is_linked = package.namespace == "wasi" && (at.major, at.minor) == (0, 2);
    let named = format!("wasi:{}/{}", package.name, interface.name.as_ref()?);
    (is_linked && at.pre.is_empty())
        .then(|| WASI.get(&named))
        .flatten()
}

/// The digest of what kind of function it is, what it takes and what it
/// answers, without its docs.
fn spelt(resolve: &Resolve, function: &Function) -> Result<Digest, Refusal> {
    let kind = match function.kind {
        FunctionKind::Freestanding => "function",
        FunctionKind::Method(_) => "method",
        FunctionKind::Static(_) => "static",
        FunctionKind::Constructor(_) => "constructor",
        // None of WASI 0.2's is asynchronous.
        _ => return Err(IMPORT_REFUSED),
    };
    let (params, result) = signature(resolve, function, &mut Room::new())?;
    let written = object([
        ("kind", kind.into()),
        ("params", undocumented(&params)),
        ("result", undocumented(&result)),
    ]);
    Digest::of_json(&written).map_err(|_| IMPORT_REFUSED)
}

/// How much a WIT folder names, counted as each of its packages is parsed and
/// before any is resolved.
#[derive(Default)]
struct Named {
    /// All the text of the folder.
    bytes: usize,
    worlds: usize,
    interfaces: usize,
    items: usize,
    /// Its includes, and the names they give.
    includes: usize,
}

impl Named {
    fn package(&mut self, package: &UnresolvedPackage) -> Result<(), Refusal> {
        self.worlds += package.worlds.len();
        self.interfaces += package.interfaces.len();
        for (_, defined) in package.types.iter() {
            let members = match &defined.kind {
                TypeDefKind::Record(of) => of.fields.len(),
                TypeDefKind::Variant(of) => of.cases.len(),
                TypeDefKind::Enum(of) => of.cases.len(),
                TypeDefKind::Flags(of) => of.flags.len(),
                TypeDefKind::Tuple(of) => of.types.len(),
                _ => 0,
            };
            self.items += 1 + members;
        }
        let takes = |function: &Function| 1 + function.params.len();
        for (_, interface) in package.interfaces.iter() {
            self.items += interface.functions.values().map(takes).sum::<usize>();
        }
        for (_, world) in package.worlds.iter() {
            for item in world.imports.values().chain(world.exports.values()) {
                self.items += match item {
                    WorldItem::Function(function) => takes(function),
                    // What either is was counted where it is defined.
                    WorldItem::Interface { .. } | WorldItem::Type { .. } => 1,
                };
            }
            let includes = world.includes.iter().map(|it| 1 + it.names.len());
            let includes: usize = includes.sum();
            self.includes += includes;
            self.items += includes;
        }
        let copies = self.worlds.saturating_mul(1 + self.includes);
        let is_held = self.worlds <= MAX_WORLDS
            && self.interfaces <= MAX_INTERFACES
            && self.items <= MAX_ITEMS
            && copies.saturating_mul(self.items) <= MAX_COPIED_ITEMS
            && copies.saturating_mul(self.bytes) <= MAX_COPIED_BYTES;
        is_held.then_some(()).ok_or(TOO_LARGE)
    }
}

/// Whether each list between parentheses in `text`, which are what functions
/// take, is no longer than one may be. A comma within a type parts none of
/// them, and one after the last begins no other. What its reader takes for a
/// comment or a string is in none.
fn lists_are_short(text: &str) -> bool {
    let mut rest = text.chars().peekable();
    let (mut in_list, mut arguments) = (false, 0);
    // Within the arguments of a type, and within one of the function's.
    let (mut angles, mut in_one) = (0_usize, false);
    while let Some(next) = rest.next() {
        match next {
            '(' => (in_list, arguments, angles, in_one) = (true, 0, 0, false),
            ')' => in_list = false,
            ',' if angles == 0 => in_one = false,
            '"' => {
                while let Some(next) = rest.next().filter(|next| *next != '"') {
                    if next == '\\' {
                        rest.next();
                    }
                }
            }
            '/' if rest.next_if_eq(&'/').is_some() => {
                while rest.next().is_some_and(|next| next != '\n') {}
            }
            '/' if rest.next_if_eq(&'*').is_some() => {
                let mut depth = 1;
                while depth > 0
                    && let Some(next) = rest.next()
                {
                    if next == '/' && rest.next_if_eq(&'*').is_some() {
                        depth += 1;
                    } else if next == '*' && rest.next_if_eq(&'/').is_some() {
                        depth -= 1;
                    }
                }
            }
            _ if next.is_whitespace() => {}
            _ => {
                match next {
                    '<' => angles += 1,
                    '>' => angles = angles.saturating_sub(1),
                    _ => {}
                }
                if in_list && !in_one {
                    (arguments, in_one) = (arguments + 1, true);
                }
            }
        }
        if arguments > MAX_ARGUMENTS {
            return false;
        }
    }
    true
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
        if !lists_are_short(text) {
            return Err(TOO_LARGE);
        }
        packages.entry(package).or_default().push((path, text));
    }
    let mut named = Named {
        bytes: files.values().map(Vec::len).sum(),
        ..Named::default()
    };
    let mut groups = packages.into_iter().map(|(name, files)| {
        let mut map = wit_parser::SourceMap::default();
        for (path, text) in files {
            map.push(path.as_ref(), text);
        }
        let group = map.parse().map_err(|_| WIT_INVALID)?;
        for package in [&group.main].into_iter().chain(&group.nested) {
            named.package(package)?;
        }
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
    let ships = exports(binary, world)?;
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
    // Found by what each exports is called, before a type of any is written
    // out: a folder can have more worlds than there is room for.
    let mut same = None;
    for id in worlds {
        if exports(described, id)? == ships {
            same = Some(id);
            break;
        }
    }
    const NO_WORLD: &str = "no world of the WIT exports what the reagent does";
    let same = same.ok_or_else(|| mismatch(NO_WORLD))?;
    let shipped = exported(binary, world, &mut Room::new())?;
    let same = exported(described, same, &mut Room::new())?;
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
        message: format!("The reagent's WIT doesn't match it: {shown}.").into(),
        ..Refusal::new(
            Class::InvalidArgument,
            Reason::new("wit_mismatch"),
            "The reagent's WIT doesn't match it.",
        )
    }
}

/// What an export is called in its document.
fn called(resolve: &Resolve, key: &WorldKey) -> Result<String, Refusal> {
    match key {
        WorldKey::Name(name) => Ok(name.clone()),
        WorldKey::Interface(id) => resolve.id_of(*id).ok_or(WIT_INVALID),
    }
}

/// What each function and each interface a world exports is called.
fn exports(resolve: &Resolve, world: WorldId) -> Result<BTreeSet<String>, Refusal> {
    let exports = resolve.worlds[world].exports.iter();
    let named = exports.filter_map(|(key, item)| match item {
        WorldItem::Function(function) => Some(Ok(function.name.clone())),
        WorldItem::Interface { .. } => Some(called(resolve, key)),
        WorldItem::Type { .. } => None,
    });
    named.collect()
}

/// Every function a world exports, within what `room` has left.
fn exported(resolve: &Resolve, world: WorldId, room: &mut Room) -> Result<Described, Refusal> {
    let mut exports = Described::new();
    for (key, item) in &resolve.worlds[world].exports {
        match item {
            WorldItem::Function(function) => {
                let name = function.name.clone();
                let entry = entry(resolve, &name, function, room)?;
                exports.insert(name.clone(), BTreeMap::from([(name, entry)]));
            }
            WorldItem::Interface { id, .. } => {
                let export = called(resolve, key)?;
                let mut held = BTreeMap::new();
                for (name, function) in &resolve.interfaces[*id].functions {
                    let free = matches!(
                        function.kind,
                        FunctionKind::Freestanding | FunctionKind::AsyncFreestanding
                    );
                    if free {
                        let name = format!("{export}#{name}");
                        let entry = entry(resolve, &name, function, room)?;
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

/// What a document has room for still. All that is written into it is
/// counted before it is made, at no more than it takes there, so one that
/// has too much is refused having made no more than fits.
struct Room {
    bytes: usize,
}

impl Room {
    const fn new() -> Self {
        Self {
            bytes: MAX_FUNCTIONS_BYTES,
        }
    }

    fn takes(&mut self, bytes: usize) -> Result<(), Refusal> {
        self.bytes = self.bytes.checked_sub(bytes).ok_or(TOO_LARGE)?;
        Ok(())
    }

    /// One thing that has a name and docs, with the words around them.
    fn named(&mut self, name: &str, docs: &Docs) -> Result<(), Refusal> {
        const AROUND: usize = r#"{"docs":"","name":""}"#.len();
        let said = docs.contents.as_ref().map_or(0, String::len);
        self.takes(AROUND + name.len() + said)
    }
}

/// What a function takes and answers.
fn signature(
    resolve: &Resolve,
    function: &Function,
    room: &mut Room,
) -> Result<(Value, Value), Refusal> {
    let mut writes = Notation { resolve, room };
    let params = function.params.iter().map(|param| {
        writes.room.takes(param.name.len())?;
        let ty = writes.ty(&param.ty, 0)?;
        Ok(object([("name", param.name.as_str().into()), ("type", ty)]))
    });
    let params = Value::List(params.collect::<Result<_, Refusal>>()?);
    let result = writes.maybe(function.result.as_ref(), 0)?;
    Ok((params, result))
}

/// The most types nested in one another, which is WebAssembly's own bound.
const MAX_TYPE_DEPTH: usize = 100;

/// Whether a value of the type that `ty` notes can be written as JSON: none of a
/// resource, a stream, a future or an error context can, nor of what holds one.
fn has_json_form(ty: &Value, depth: usize) -> bool {
    let Some(depth) = depth.checked_sub(1) else {
        return false;
    };
    let Some(members) = ty.as_object() else {
        return ty.as_text().is_some_and(|name| name != "error-context");
    };
    let within = |ty: &Value| *ty == Value::Null || has_json_form(ty, depth);
    let each = |of: &Value, member: &str| {
        let items = of.get(member).and_then(Value::as_list).unwrap_or_default();
        items.iter().filter_map(|item| item.get("type")).all(within)
    };
    members.iter().all(|(kind, of)| match kind {
        "list" | "option" => within(of),
        "tuple" => of.as_list().unwrap_or_default().iter().all(within),
        "record" => each(of, "fields"),
        "variant" => each(of, "cases"),
        "result" => ["ok", "err"].iter().filter_map(|it| of.get(it)).all(within),
        "enum" | "flags" => true,
        _ => false,
    })
}

fn entry(
    resolve: &Resolve,
    name: &str,
    function: &Function,
    room: &mut Room,
) -> Result<Value, Refusal> {
    if !prima::entry::is_function_name(name) {
        return Err(NAME_TOO_LONG);
    }
    room.named(name, &function.docs)?;
    let (params, result) = signature(resolve, function, room)?;
    let formed = |ty: &Value| has_json_form(ty, MAX_TYPE_DEPTH);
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
    room: &'r mut Room,
}

impl Notation<'_> {
    fn maybe(&mut self, ty: Option<&Type>, depth: usize) -> Result<Value, Refusal> {
        ty.map_or(Ok(Value::Null), |ty| self.ty(ty, depth))
    }

    fn ty(&mut self, ty: &Type, depth: usize) -> Result<Value, Refusal> {
        if depth > MAX_DEPTH {
            return Err(TOO_LARGE);
        }
        if let Type::Id(id) = ty {
            return self.defined(*id, depth + 1);
        }
        // The shortest word there is for one, between its quotes.
        self.room.takes(r#""u8""#.len())?;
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
            Type::Id(_) => return Err(WIT_INVALID),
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
        if let TypeDefKind::Type(target) = &of.kind {
            return self.ty(target, depth);
        }
        // The shortest there is of any other.
        self.room.takes(r#"{"own":""}"#.len() - r#""""#.len())?;
        let (kind, value) = match &of.kind {
            TypeDefKind::Resource => {
                let name = of.name.as_deref().unwrap_or_default();
                self.room.takes(name.len())?;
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
            TypeDefKind::Record(record) => {
                self.room
                    .named(of.name.as_deref().unwrap_or_default(), &of.docs)?;
                let fields = record.fields.iter().map(|field| {
                    self.room.named(&field.name, &field.docs)?;
                    Ok(object([
                        ("name", field.name.as_str().into()),
                        ("type", self.ty(&field.ty, depth)?),
                        ("docs", docs(&field.docs)),
                    ]))
                });
                let fields = fields.collect::<Result<_, Refusal>>()?;
                ("record", named("fields", fields))
            }
            TypeDefKind::Variant(variant) => {
                self.room
                    .named(of.name.as_deref().unwrap_or_default(), &of.docs)?;
                let cases = variant.cases.iter().map(|case| {
                    self.room.named(&case.name, &case.docs)?;
                    Ok(object([
                        ("name", case.name.as_str().into()),
                        ("type", self.maybe(case.ty.as_ref(), depth)?),
                        ("docs", docs(&case.docs)),
                    ]))
                });
                let cases = cases.collect::<Result<_, Refusal>>()?;
                ("variant", named("cases", cases))
            }
            TypeDefKind::Enum(cases) => {
                self.room
                    .named(of.name.as_deref().unwrap_or_default(), &of.docs)?;
                let cases = cases.cases.iter().map(|case| {
                    self.room.named(&case.name, &case.docs)?;
                    Ok(label(&case.name, &case.docs))
                });
                (
                    "enum",
                    named("cases", cases.collect::<Result<_, Refusal>>()?),
                )
            }
            TypeDefKind::Flags(flags) => {
                self.room
                    .named(of.name.as_deref().unwrap_or_default(), &of.docs)?;
                let flags = flags.flags.iter().map(|flag| {
                    self.room.named(&flag.name, &flag.docs)?;
                    Ok(label(&flag.name, &flag.docs))
                });
                (
                    "flags",
                    named("flags", flags.collect::<Result<_, Refusal>>()?),
                )
            }
            // None of the last three has a notation, and no engine here admits
            // the first of them.
            TypeDefKind::Type(_)
            | TypeDefKind::Map(..)
            | TypeDefKind::FixedLengthList(..)
            | TypeDefKind::Unknown => {
                return Err(WIT_INVALID);
            }
        };
        Ok(object([(kind, value)]))
    }

    /// The name of the resource a handle holds, through any alias of it.
    fn resource(&mut self, id: TypeId, depth: usize) -> Result<Value, Refusal> {
        let resolve = self.resolve;
        let of = &resolve.types[id];
        match &of.kind {
            TypeDefKind::Type(Type::Id(target)) if depth <= MAX_DEPTH => {
                self.resource(*target, depth + 1)
            }
            TypeDefKind::Resource => {
                let name = of.name.as_deref().unwrap_or_default();
                self.room.takes(name.len())?;
                Ok(name.into())
            }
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
    use wit_component::{
        ComponentEncoder, IndexType, StringEncoding, dummy_module, embed_component_metadata,
    };
    use wit_parser::ManglingAndAbi;

    use super::*;

    fn root() -> &'static Path {
        Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/../.."))
    }

    /// A component of `world` that does nothing.
    fn made(resolve: &Resolve, world: WorldId) -> Vec<u8> {
        let mangling = ManglingAndAbi::Legacy(wit_parser::LiftLowerAbi::Sync);
        let mut module = dummy_module(resolve, world, mangling, IndexType::I32);
        embed_component_metadata(&mut module, resolve, world, StringEncoding::UTF8, false).unwrap();
        let mut encoder = ComponentEncoder::default();
        encoder.module(&module).unwrap().validate(true);
        encoder.encode().unwrap()
    }

    /// Every package that the scroll which ships shows whole is one a reagent
    /// can be built from, beside `cyfr:host`: whoever reads it copies it.
    #[test]
    fn the_worlds_the_shipped_scroll_shows_are_read() {
        let builder = root().join("seed/entries/local/s/cyfr/1.2.9/skills/builder");
        // One that has another shown before it built in is read beside that.
        let read = |shown: &str, before: &[&str]| {
            let host = ("deps/cyfr-host/host.wit".to_owned(), HOST_WIT.into());
            let world = ("world.wit".to_owned(), shown.into());
            let mut files = Files::from([host, world]);
            let library = before.iter().find(|it| {
                let package = it.split([' ', '@']).nth(1).unwrap();
                shown.contains(&format!("import {package}/"))
            });
            if let Some(library) = library {
                files.insert("deps/embeds-1/world.wit".into(), (*library).into());
            }
            folder(&files).map(drop)
        };
        for (path, worlds) in [("SKILL.md", 1), ("references/reagent-guide.md", 4)] {
            let text = std::fs::read_to_string(builder.join(path)).unwrap();
            let shown = text.split("```wit\n").skip(1);
            let shown = shown.map(|it| it.split_once("\n```").unwrap().0);
            let shown: Vec<_> = shown.filter(|it| it.starts_with("package ")).collect();
            assert_eq!(shown.len(), worlds, "{path}");
            for (nth, world) in shown.iter().enumerate() {
                let before = &shown[..nth];
                assert_eq!(read(world, before), Ok(()), "{path}: {world}");
                // A type and a function of one interface are not called alike.
                let begins = ["api: interface {", "interface api {"].iter();
                let begins = begins.filter_map(|it| Some(world.find(it)? + it.len()));
                let mut twice = (*world).to_owned();
                twice.insert_str(
                    begins.min().unwrap(),
                    "\n        type api = u8;\n        api: func();",
                );
                assert_eq!(read(&twice, before), Err(WIT_INVALID), "{path}: {twice}");
            }
        }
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

    /// The components that the proofs publish (`tests/teller-proof/registry.mjs`)
    /// are kept beside the documents of their functions, and a home takes
    /// neither where the two are not alike.
    #[test]
    fn the_proofs_documents_are_those_of_their_components() {
        for name in ["probe", "question_probe"] {
            let kept = root().join("tests/wasm").join(name);
            let mut wit = Files::new();
            read_folder(&kept.join("wit"), "", &mut wit);
            let bytes = std::fs::read(kept.join(format!("{name}.wasm"))).unwrap();
            let made = read(&bytes, &wit).unwrap();
            let document = root().join(format!("tests/teller-proof/{name}.json"));
            let document = std::fs::read(document).unwrap();
            assert_eq!(same_functions(&document, &made), Ok(()), "{name}");
        }
    }

    /// A module that is `memory` pages large, or has none.
    fn module(memory: Option<u8>) -> Vec<u8> {
        let memory = memory.map(|pages| vec![5, 3, 1, 0, pages]);
        [&b"\0asm\x01\0\0\0"[..], &memory.unwrap_or_default()].concat()
    }

    /// A component of these modules and components.
    fn composed(modules: &[Vec<u8>], components: &[Vec<u8>]) -> Vec<u8> {
        let section =
            |id: u8| move |of: &Vec<u8>| [&[id, u8::try_from(of.len()).unwrap()][..], of].concat();
        let mut bytes = b"\0asm\x0d\0\x01\0".to_vec();
        bytes.extend(modules.iter().flat_map(section(1)));
        bytes.extend(components.iter().flat_map(section(4)));
        bytes
    }

    #[test]
    fn what_is_built_in_is_counted_from_the_bytes() {
        let kept = |path: &str| std::fs::read(root().join("tests/wasm").join(path)).unwrap();
        for (path, count) in [
            ("embed/embedder.wasm", 2),
            ("embed/indicators.wasm", 0),
            ("embed/stats.wasm", 0),
            ("probe/probe.wasm", 0),
        ] {
            assert_eq!(libraries(&kept(path)).unwrap(), count, "{path}");
        }
        let one = composed(&[module(Some(1))], &[]);
        let none = composed(&[module(None)], &[]);
        let with_one = composed(&[module(Some(1))], std::slice::from_ref(&one));
        for (bytes, count) in [
            (composed(&[], &[]), 0),
            // Two memories of one component's own are nothing built in.
            (composed(&[module(Some(1)), module(Some(1))], &[]), 0),
            (with_one.clone(), 1),
            (composed(&[], &[one.clone(), one.clone(), none]), 1),
            // One that has one of its own built in.
            (composed(&[], &[with_one, one]), 2),
        ] {
            assert_eq!(libraries(&bytes).unwrap(), count);
        }
    }

    /// Every interface of WASI 0.2 that the runner's
    /// `wasmtime_wasi::p2::add_to_linker_async` links, but `sockets`.
    const LINKED: [&str; 20] = [
        "wasi:cli/environment",
        "wasi:cli/exit",
        "wasi:cli/stderr",
        "wasi:cli/stdin",
        "wasi:cli/stdout",
        "wasi:cli/terminal-input",
        "wasi:cli/terminal-output",
        "wasi:cli/terminal-stderr",
        "wasi:cli/terminal-stdin",
        "wasi:cli/terminal-stdout",
        "wasi:clocks/monotonic-clock",
        "wasi:clocks/wall-clock",
        "wasi:filesystem/preopens",
        "wasi:filesystem/types",
        "wasi:io/error",
        "wasi:io/poll",
        "wasi:io/streams",
        "wasi:random/insecure",
        "wasi:random/insecure-seed",
        "wasi:random/random",
    ];

    /// `wasi.json` is written from the WIT the runner's bindings are made of:
    /// `WASI_WIT=<wasmtime-wasi's src/p2/wit> cargo test -p compendium --lib
    /// linked_interface`.
    #[test]
    fn every_linked_interface_of_wasi_is_written_down_and_no_other() {
        const COMMENT: &str = "The interfaces of WASI 0.2 the runner links for a reagent (apps/locus/runner/src/engine.rs, wasmtime_wasi::p2::add_to_linker_async), without sockets. functions are each one's with the SHA-256 of its kind, what it takes and what it answers, as crates/compendium/src/component.rs spells them without docs, and resources those it defines, which it does not only use of another. Its test writes this file from the WIT folder of the wasmtime-wasi that Cargo.lock names: WASI_WIT=<src/p2/wit> cargo test -p compendium --lib linked_interface.";
        let path = Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/src/wasi.json"));
        if let Ok(from) = std::env::var("WASI_WIT") {
            let mut files = Files::new();
            read_folder(Path::new(&from), "", &mut files);
            let resolve = folder(&files).unwrap();
            let mut linked = Linked::new();
            for (id, interface) in resolve.interfaces.iter() {
                let package = &resolve.packages[interface.package.unwrap()].name;
                let name = interface.name.as_deref().unwrap_or_default();
                let named = format!("{}:{}/{name}", package.namespace, package.name);
                if LINKED.contains(&&*named) {
                    let functions = resolve.interfaces[id].functions.iter();
                    let functions = functions
                        .map(|(name, function)| (name.clone(), spelt(&resolve, function).unwrap()));
                    let types = resolve.interfaces[id].types.iter();
                    let resources = types.filter(|(_, id)| {
                        matches!(resolve.types[**id].kind, TypeDefKind::Resource)
                    });
                    let of = LinkedInterface {
                        functions: functions.collect(),
                        resources: resources.map(|(name, _)| name.clone()).collect(),
                    };
                    linked.insert(named, of);
                }
            }
            let written = serde_json::json!({ "comment": COMMENT, "interfaces": linked });
            let text = serde_json::to_string_pretty(&written).unwrap() + "\n";
            std::fs::write(path, text).unwrap();
        }
        let text = std::fs::read_to_string(path).unwrap();
        let written: WrittenWasi = serde_json::from_str(&text).unwrap();
        assert!(written.interfaces.keys().eq(LINKED));
        assert_eq!(written.interfaces["wasi:io/error"].functions.len(), 1);
        let defined = |named: &str| -> Vec<&str> {
            let resources = &written.interfaces[named].resources;
            resources.iter().map(String::as_str).collect()
        };
        assert_eq!(defined("wasi:io/poll"), ["pollable"]);
        assert_eq!(
            defined("wasi:io/streams"),
            ["input-stream", "output-stream"]
        );
        assert_eq!(defined("wasi:cli/terminal-input"), ["terminal-input"]);
        assert!(defined("wasi:cli/environment").is_empty());
    }

    /// An import of WASI's, in a reagent that exports nothing.
    fn importing(package: &str, interface: &str) -> Result<(), Refusal> {
        let (name, version) = package.split_once('@').unwrap();
        let named = interface.split_whitespace().next().unwrap();
        let files = Files::from([
            (
                "world.wit".to_owned(),
                format!("package local:asks;\nworld asks {{ import {name}/{named}@{version}; }}\n")
                    .into_bytes(),
            ),
            (
                "deps/it/it.wit".to_owned(),
                format!("package {package};\ninterface {interface}\n").into_bytes(),
            ),
        ]);
        read(&component(&files, "asks"), &files).map(drop)
    }

    #[test]
    fn an_import_of_wasi_is_one_the_runner_links_with_the_types_it_has() {
        let environment = "environment { get-environment: func() -> list<tuple<string, string>>; }";
        let poll = "poll { resource pollable { ready: func() -> bool; block: func(); } }";
        // Whichever 0.2 it was built for, and as many of its functions as it
        // uses.
        for (package, interface) in [
            ("wasi:cli@0.2.0", environment),
            ("wasi:cli@0.2.77", environment),
            ("wasi:io@0.2.6", poll),
            (
                "wasi:random@0.2.3",
                "random { get-random-u64: func() -> u64; }",
            ),
        ] {
            assert_eq!(
                importing(package, interface),
                Ok(()),
                "{package} {interface}"
            );
        }
        for (package, interface) in [
            ("wasi:cli@0.2.6", "fictional { it: func(); }"),
            ("wasi:io@0.2.77", "shell { run: func(it: string); }"),
            (
                "wasi:cli@0.2.6",
                "environment { get-environment: func() -> u8; }",
            ),
            (
                "wasi:cli@0.2.6",
                "environment { get-environment: func(all: bool) -> list<tuple<string, string>>; }",
            ),
            ("wasi:cli@0.2.6", "environment { set-environment: func(); }"),
            (
                "wasi:io@0.2.6",
                "poll { resource pollable { ready: static func() -> bool; } }",
            ),
            ("wasi:clocks@0.2.6", "timezone { display: func(); }"),
            ("wasi:sockets@0.2.6", "instance-network { it: func(); }"),
            ("wasi:http@0.2.6", "types { it: func(); }"),
            ("wasi:cli@0.3.0", environment),
            ("wasi:cli@0.2.0-rc", environment),
            ("other:cli@0.2.0", environment),
        ] {
            let refused = importing(package, interface);
            assert_eq!(refused, Err(IMPORT_REFUSED), "{package} {interface}");
        }
    }

    /// A resource is imported by its name alone, whether or not a function of
    /// its interface is.
    #[test]
    fn an_imported_resource_is_one_the_runner_has() {
        let of = |package: &str, interface: &str| importing(package, interface);
        for (package, interface) in [
            ("wasi:io@0.2.6", "poll { resource pollable; }"),
            (
                "wasi:cli@0.2.6",
                "terminal-input { resource terminal-input; }",
            ),
            ("wasi:io@0.2.6", "streams { resource input-stream; }"),
        ] {
            assert_eq!(of(package, interface), Ok(()), "{interface}");
        }
        for (package, interface) in [
            ("wasi:cli@0.2.6", "environment { resource foreign; }"),
            ("wasi:io@0.2.6", "poll { resource other; }"),
            (
                "wasi:io@0.2.6",
                "poll { resource pollable; resource other; }",
            ),
            // Another interface's is not this one's.
            ("wasi:cli@0.2.6", "environment { resource pollable; }"),
            ("cyfr:host@1.0.0", "clock { resource foreign; }"),
        ] {
            assert_eq!(of(package, interface), Err(IMPORT_REFUSED), "{interface}");
        }
        // What an interface uses of another is met where that one defines it,
        // and not under a name the runner has something else by.
        let uses = |named: &str| {
            let text = format!(
                "package wasi:io@0.2.6;\ninterface poll {{ resource pollable; }}\ninterface streams {{ use poll.{{pollable{named}}}; }}\n"
            );
            let world = "package local:asks;\nworld asks { import wasi:io/streams@0.2.6; }\n";
            let files = Files::from([
                ("world.wit".to_owned(), world.as_bytes().to_vec()),
                ("deps/io/io.wit".to_owned(), text.into_bytes()),
            ]);
            // As it is declared: an encoder leaves out what nothing uses.
            let resolve = folder(&files).unwrap();
            let world = resolve.worlds.iter().find(|(_, it)| it.name == "asks");
            imports(&resolve, world.unwrap().0)
        };
        for named in ["", " as mine"] {
            assert_eq!(uses(named), Ok(()), "{named}");
        }
        for named in ["input-stream", "output-stream"] {
            assert_eq!(uses(&format!(" as {named}")), Err(IMPORT_REFUSED));
        }
    }

    /// Whatever the runner has under a name is what an import by that name is
    /// held to, so a resource by a function's is no resource there.
    #[test]
    fn a_resource_is_used_under_no_name_the_runner_has_a_function_by() {
        // As it is declared: an encoder leaves out what nothing uses.
        let uses = |package: &str, interface: &str, named: &str| {
            let (name, version) = package.split_once('@').unwrap();
            let files = [
                (
                    "world.wit",
                    format!(
                        "package local:asks;\n\
                         world asks {{ import {name}/{interface}@{version}; }}\n"
                    ),
                ),
                (
                    "deps/io/io.wit",
                    "package wasi:io@0.2.6;\ninterface poll { resource pollable; }\n".to_owned(),
                ),
                (
                    "deps/it/it.wit",
                    format!(
                        "package {package};\ninterface {interface} {{\n\
                         use wasi:io/poll@0.2.6.{{pollable as {named}}};\n}}\n"
                    ),
                ),
            ];
            let files = files.map(|(path, text)| (path.to_owned(), text.into_bytes()));
            let resolve = folder(&files.into()).unwrap();
            let world = resolve.worlds.iter().find(|(_, it)| it.name == "asks");
            imports(&resolve, world.unwrap().0)
        };
        for (package, interface, named) in [
            ("wasi:cli@0.2.6", "environment", "get-environment"),
            ("wasi:cli@0.2.6", "exit", "exit"),
            ("cyfr:host@1.0.0", "clock", "sleep"),
        ] {
            let came = uses(package, interface, named);
            assert_eq!(came, Err(IMPORT_REFUSED), "{package} {interface} {named}");
            assert_eq!(uses(package, interface, "mine"), Ok(()), "{interface}");
        }
    }

    #[test]
    fn a_long_name_counts_wherever_a_handle_holds_it() {
        let name = "r".repeat(2_048);
        for (handle, held) in [("own", "own<t>"), ("borrow", "borrow<t>")] {
            let mut text = format!("resource {name};\nuse-it: func(it: {handle}<{name}>);\n");
            text += &format!(
                "type t0 = tuple<{}>;\n",
                held.replace("<t>", &format!("<{name}>"))
            );
            for n in 1..=10 {
                let before = n - 1;
                text += &format!("type t{n} = tuple<t{before}, t{before}>;\n");
            }
            text += "wide: func(it: t10);\n";
            let text = format!(
                "package local:named;\ninterface it {{\n{text}}}\nworld named {{ export it; }}\n"
            );
            assert!(text.len() < 16 * 1024);
            let resolve = folder(&wit(&text)).unwrap();
            let world = resolve.worlds.iter().next().unwrap().0;
            let mut room = Room::new();
            let refused = exported(&resolve, world, &mut room).map(drop);
            assert_eq!(refused, Err(TOO_LARGE), "{handle}");
            // Refused at the first there was no room for: with each name
            // counted, no more of them were written than fit.
            assert!(room.bytes < 2 * name.len(), "{handle}: {}", room.bytes);
        }
    }

    /// `count` worlds that each hold `line`, beside `more`.
    fn worlds(count: usize, line: &str, more: &str) -> Files {
        let mut text = format!("package local:many;\n{more}");
        for n in 0..count {
            text += &format!("world w{n} {{ {line} }}\n");
        }
        wit(&text)
    }

    #[test]
    fn a_folder_that_names_too_much_is_refused_before_it_is_resolved() {
        let exports = |count: usize| -> String {
            let lines = (0..count).map(|n| format!("export go{n}: func();\n"));
            format!("world base {{\n{}}}\n", lines.collect::<String>())
        };
        let mut chain = "interface i0 { type t = u8; }\n".to_owned();
        for n in 1..800 {
            chain += &format!("interface i{n} {{ use i{}.{{t}}; }}\n", n - 1);
        }
        // Each file within what one may be, and every world of all of them.
        let mut long = worlds(
            MAX_WORLDS - 3,
            "include base0; include base1; include base2;",
            "",
        );
        for n in 0..3 {
            let name = format!("a{n}").repeat(100_000);
            let text = format!("package local:many;\nworld base{n} {{ export {name}: func(); }}\n");
            long.insert(format!("base{n}.wit"), text.into_bytes());
        }
        let params = |functions: usize, count: usize| -> String {
            let params: Vec<_> = (0..count).map(|n| format!("p{n}: u8")).collect();
            let line = |n: usize| format!("export go{n}: func({});\n", params.join(", "));
            let lines: String = (0..functions).map(line).collect();
            format!("world base {{\n{lines}}}\n")
        };
        for (label, files) in [
            (
                "many worlds",
                worlds(2_000, "include base;", &exports(3_000)),
            ),
            ("a chain of uses", worlds(800, "import i799;", &chain)),
            ("a chain in few worlds", worlds(2, "import i799;", &chain)),
            ("many worlds of nothing", worlds(MAX_WORLDS + 1, "", "")),
            (
                "many exports",
                worlds(1, "include base;", &exports(MAX_ITEMS)),
            ),
            (
                "many arguments",
                worlds(1, "include base;", &params(MAX_ITEMS / 128, 128)),
            ),
            ("long names in each", long),
            (
                "many includes",
                worlds(1, &"include base;".repeat(MAX_ITEMS), &exports(1)),
            ),
        ] {
            assert_eq!(folder(&files).map(drop), Err(TOO_LARGE), "{label}");
        }
        // Over several packages as in one.
        let mut apart = worlds(MAX_WORLDS / 2, "", "");
        for n in 0..2 {
            let text = String::from_utf8(worlds(MAX_WORLDS / 2, "", "")["world.wit"].clone());
            let text = text
                .unwrap()
                .replace("local:many", &format!("local:dep{n}"));
            apart.insert(format!("deps/d{n}/it.wit"), text.into_bytes());
        }
        assert_eq!(folder(&apart).map(drop), Err(TOO_LARGE));
        // What there is room for is read.
        // Every package of WASI 0.2 comes to as many copies of as many items.
        let most = worlds(8, "include base;", &exports(1_990));
        assert!(folder(&most).is_ok());
    }

    /// One world includes another once for each name it gives what is in it,
    /// and each is a copy of all there is to it.
    #[test]
    fn a_folder_is_counted_with_every_copy_its_includes_make() {
        let renames = |count: usize| -> String {
            let lines = (0..count).map(|n| format!("include base with {{ go as go{n} }}\n"));
            lines.collect()
        };
        let at_once = |count: usize| -> String {
            let names = (0..count).map(|n| format!("go as go{n}"));
            format!(
                "include base with {{ {} }}\n",
                names.collect::<Vec<_>>().join(", ")
            )
        };
        let fields: Vec<_> = (0..10_000).map(|n| format!("a{n}: u8")).collect();
        let fields = |count: usize| fields[..count].join(", ");
        let cases: Vec<_> = (0..5_000).map(|n| format!("a{n}")).collect();
        let cases = cases.join(", ");
        let docs = format!("/// {}\n", "a".repeat(100_000));
        let holds = |what: &str| format!("world base {{\n{what}\n}}\n");
        let takes = |functions: usize| -> String {
            let line = |n: usize| format!("import go{n}: func({});\n", fields(200));
            (0..functions).map(line).collect::<String>() + "import go: func();"
        };
        for (label, base, lines) in [
            (
                "a record",
                holds(&format!("record go {{ {} }}", fields(10_000))),
                renames(3_900),
            ),
            (
                "a shorter record",
                holds(&format!("record go {{ {} }}", fields(3_000))),
                renames(90),
            ),
            (
                "a variant",
                holds(&format!("variant go {{ {cases} }}")),
                renames(9),
            ),
            (
                "an enum",
                holds(&format!("enum go {{ {cases} }}")),
                renames(9),
            ),
            (
                "docs",
                holds(&format!("{docs}export go: func();")),
                renames(3_900),
            ),
            // Few items and few copies, and too much text in them.
            (
                "docs that few names copy",
                holds(&format!("{docs}{docs}export go: func();")),
                renames(80),
            ),
            (
                "an interface's docs",
                holds(&format!("import go: interface {{\n{docs}it: func();\n}}")),
                renames(3_900),
            ),
            ("arguments", holds(&takes(10)), renames(1_500)),
            (
                "names given at once",
                holds(&format!("{docs}export go: func();")),
                at_once(3_900),
            ),
        ] {
            let files = worlds(1, &lines, &base);
            // Nothing before the count refuses it, its reader neither.
            assert!(WIT_BOUNDS.hold(&files).is_ok(), "{label}");
            let text = std::str::from_utf8(&files["world.wit"]).unwrap();
            assert!(lists_are_short(text), "{label}");
            assert_eq!(folder(&files).map(drop), Err(TOO_LARGE), "{label}");
        }
        // A few are what somebody writes.
        let few = worlds(2, &renames(5), &holds("export go: func(it: string);"));
        let resolve = folder(&few).unwrap();
        let world = resolve
            .worlds
            .iter()
            .find(|(_, it)| it.name == "w1")
            .unwrap();
        assert_eq!(world.1.exports.len(), 5);
    }

    /// One that is longer could be started by nobody but another reagent, and no
    /// answer could name it.
    #[test]
    fn a_function_is_called_as_every_call_can_name_it() {
        for (letters, fits) in [(200, true), (201, false)] {
            // With the `api#` before it.
            let name = "a".repeat(letters - 4);
            let text =
                format!("package a:b;\nworld w {{ export api: interface {{ {name}: func(); }} }}");
            let resolve = folder(&wit(&text)).unwrap();
            let world = resolve.worlds.iter().next().unwrap().0;
            let written = exported(&resolve, world, &mut Room::new()).map(drop);
            assert_eq!(written, if fits { Ok(()) } else { Err(NAME_TOO_LONG) });
        }
    }

    #[test]
    fn a_function_takes_no_more_than_its_reader_can_look_through() {
        let list = |count: usize| vec!["a: u8"; count].join(", ");
        for (text, short) in [
            (format!("go: func({});", list(MAX_ARGUMENTS)), true),
            (format!("go: func({});", list(MAX_ARGUMENTS + 1)), false),
            // Each by itself, and only what a function takes.
            (format!("go: func({0}); no: func({0});", list(200)), true),
            (
                format!("enum e {{ {} }}", vec!["a"; 3_000].join(", ")),
                true,
            ),
            // What looks like a comment, a string or an end and is none.
            (format!("go: func(// )\n{});", list(300)), false),
            (format!("go: func(/* /* ) */ ) */ {});", list(300)), false),
            (format!("@is(\"//\") go: func({});", list(300)), false),
            (format!("@is(\"\\\"/*\") go: func({});", list(300)), false),
            (format!("/* {}", list(300)), true),
            (format!("go: func(a: u8 /* {} */);", list(300)), true),
        ] {
            assert_eq!(
                lists_are_short(&text),
                short,
                "{}",
                &text[..40.min(text.len())]
            );
        }
        let text = format!(
            "package a:b;\nworld w {{ export go: func({}); }}",
            list(20_000)
        );
        assert_eq!(folder(&wit(&text)).map(drop), Err(TOO_LARGE));
    }

    #[test]
    fn what_a_function_takes_is_counted_whatever_each_is_made_of() {
        for (count, ty, after, expected) in [
            (256, "u8", "", Ok(())),
            (256, "u8", ",", Ok(())),
            (257, "u8", "", Err(TOO_LARGE)),
            (257, "u8", ",", Err(TOO_LARGE)),
            (129, "tuple<u8, u8>", "", Ok(())),
            (90, "result<u8, tuple<u8, u8>>", "", Ok(())),
            (257, "result<u8, tuple<u8, u8>>", "", Err(TOO_LARGE)),
        ] {
            let list: Vec<_> = (0..count).map(|n| format!("a{n}: {ty}")).collect();
            let text = format!(
                "package a:b;\nworld w {{ export go: func({}{after}); }}",
                list.join(", ")
            );
            // Its reader takes each that is let through.
            let read = folder(&wit(&text)).map(drop);
            assert_eq!(read, expected, "{count} {ty}{after}");
        }
    }

    /// A type written out doubles with each line, and so does every function
    /// that takes it.
    fn doubling(functions: usize) -> String {
        let mut text = "record t0 { a: u8 }\n".to_owned();
        for n in 1..=12 {
            let before = n - 1;
            text += &format!("record t{n} {{ a: t{before}, b: t{before} }}\n");
        }
        for n in 0..functions {
            text += &format!("go{n}: func(it: t12);\n");
        }
        text
    }

    #[test]
    fn a_few_lines_that_name_more_than_there_is_room_for_make_no_more_than_fits() {
        // No function is past what one may be, and all of them are.
        let of = |functions| {
            let text = format!(
                "package local:wide;\ninterface it {{\n{}}}\nworld wide {{ export it; }}\n",
                doubling(functions)
            );
            assert!(text.len() < 8 * 1024);
            wit(&text)
        };
        let small = of(1);
        assert_eq!(read(&component(&small, "wide"), &small), Err(TOO_LARGE));
        for functions in [1, 60] {
            let resolve = folder(&of(functions)).unwrap();
            let world = resolve.worlds.iter().find(|(_, it)| it.name == "wide");
            let mut room = Room::new();
            let refused = exported(&resolve, world.unwrap().0, &mut room);
            assert_eq!(refused.map(drop), Err(TOO_LARGE));
            // It was refused as soon as there was no room for the next.
            assert!(room.bytes < 1024, "{}", room.bytes);
        }
    }

    #[test]
    fn a_world_that_is_not_the_reagents_is_never_written_out() {
        // Nothing of the first is what the component exports.
        let text = format!(
            "package local:two;\ninterface wide {{\n{}}}\nworld aside {{ export wide; }}\nworld its {{ export plain: func(); }}\n",
            doubling(60)
        );
        let files = wit(&text);
        let read = read(&component(&files, "its"), &files).unwrap();
        assert_eq!(read.as_list().unwrap().len(), 1);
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
    fn a_type_has_a_form_in_json_exactly_when_it_has_a_schema() {
        let types = vectors("json_form");
        for case in types.cases("types") {
            let ty = json::read(case["type"].to_string().as_bytes()).unwrap();
            let formed = has_json_form(&ty, MAX_TYPE_DEPTH);
            assert_eq!(formed, !case["schema"].is_null(), "{}", case["wit"]);
        }
        let nested = |depth: usize| {
            let list = |ty: Value, _| object([("list", ty)]);
            has_json_form(&(0..depth).fold("bool".into(), list), MAX_TYPE_DEPTH)
        };
        assert!(nested(MAX_TYPE_DEPTH - 1));
        assert!(!nested(MAX_TYPE_DEPTH));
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
        assert_eq!(
            exported(&resolve, world, &mut Room::new()).unwrap_err(),
            TOO_LARGE
        );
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
