// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A scroll's files: a pack that a program reads, kept exactly as its author
//! made it. What one may come to, where a program finds it, how much of them
//! a person has at once, and what in one would run.
//!
//! Nothing of a scroll runs here. What would run where a program reads it is
//! named for whoever is asked whether it may be used.

use std::collections::BTreeSet;

use arca::{BlobRef, Record, Row, ScopedRead, StoreError};
use prima::digest::Digest;
use prima::json::{self, Value};
use prima::{Class, EntryRef, Reason, Refusal, ScopeSet};
use saphyr_parser::{Event, Parser, Tag};
use serde::{Deserialize, Serialize};

use crate::bundle::{self, Bounds, Files};
use crate::registry::LOCAL;
use crate::rows::{CORRUPT, Columns};
use crate::sources::TREE_BOUNDS;
use crate::tables::ACTIVE_SCROLLS;

/// The most one scroll's files come to. One within `TREE_BOUNDS` can be made
/// one's own and changed; a larger one is used as it is.
pub(crate) const SCROLL_BOUNDS: Bounds = Bounds {
    files: 1_024,
    file_bytes: 1024 * 1024,
    bytes: 16 * 1024 * 1024,
};
/// The most bytes of a path within its pack, as the keeper takes one.
pub const PATH_BYTES: usize = 255;
/// How many names a path has.
const DEPTH: usize = 8;

/// The most that every scroll a person uses comes to together, which is what
/// a program is given (`keeper_protocol.json`, `pack_bounds`).
pub const SET_FILES: usize = 8_192;
pub const SET_BYTES: u64 = 128 * 1024 * 1024;

const SKILL: &str = "SKILL.md";
/// The folder of a pack's scrolls, each in one of its own.
const SKILLS: &str = "skills";
/// Where each program has a pack say what it is.
const PLUGINS: [&str; 3] = [
    ".claude-plugin/plugin.json",
    ".codex-plugin/plugin.json",
    ".cursor-plugin/plugin.json",
];

/// What the keeper keeps of a pack at its top, and takes from nobody.
const RECORD: &str = ".cyfr-pack.json";

const PATH_INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("scroll_path_invalid"),
    "This scroll has a file with a path that programs can't use.",
);
const NAME_KEPT: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("scroll_name_reserved"),
    "A scroll can't have a file named .cyfr-pack.json: CYFR uses that name itself.",
);
const NO_PACK: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("scroll_empty"),
    "A scroll needs a SKILL.md, a skills/ folder with one in it, or a plugin's manifest.",
);
pub(crate) const TOO_MANY: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("scrolls_too_large"),
    "That would be more scrolls than a program can use. Switch some off first.",
);
pub(crate) const NOT_CHANGED_HERE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("scroll_too_large_to_change"),
    "This scroll is too large to change here. You can use it as it is.",
);

/// One file of a scroll, as its version's row has it. Its members stand in
/// the order canonical JSON has them in.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ScrollFile {
    pub digest: Digest,
    /// Whether it is one that is run by its name: it begins with `#!`.
    pub executable: bool,
    /// Below its pack.
    pub path: String,
    pub size: u64,
}

/// Fails unless `files` are a pack a program can be given.
pub(crate) fn check(files: &Files) -> Result<(), Refusal> {
    SCROLL_BOUNDS.hold(files)?;
    for path in files.keys() {
        let within = bundle::is_path(path)
            && path.len() <= PATH_BYTES
            && path.split('/').count() <= DEPTH
            // A file is no folder as well.
            && !path
                .match_indices('/')
                .any(|(at, _)| files.contains_key(&path[..at]));
        if !within {
            return Err(PATH_INVALID);
        }
    }
    if files.contains_key(RECORD) {
        return Err(NAME_KEPT);
    }
    let is_skill = |path: &String| {
        let mut parts = path.split('/');
        parts.next() == Some(SKILLS)
            && parts.next().is_some()
            && parts.next() == Some(SKILL)
            && parts.next().is_none()
    };
    let is_pack = files.contains_key(SKILL)
        || files.keys().any(is_skill)
        || PLUGINS.iter().any(|path| files.contains_key(*path));
    is_pack.then_some(()).ok_or(NO_PACK)
}

/// Fails where a scroll of `files`, its manifest among them, is more than a
/// source may be.
pub(crate) fn is_changed_here(files: &Files) -> Result<(), Refusal> {
    TREE_BOUNDS.hold(files).map_err(|_| NOT_CHANGED_HERE)
}

/// What a row says of each of `files`.
pub(crate) fn listed(files: &Files) -> Vec<ScrollFile> {
    let file = |(path, bytes): (&String, &Vec<u8>)| ScrollFile {
        digest: Digest::of(bytes),
        executable: is_run(bytes),
        path: path.clone(),
        size: bytes.len() as u64,
    };
    files.iter().map(file).collect()
}

pub(crate) fn text(files: &[ScrollFile]) -> Result<String, StoreError> {
    serde_json::to_string(files).map_err(|_| CORRUPT)
}

pub(crate) fn read(text: &str) -> Result<Vec<ScrollFile>, StoreError> {
    serde_json::from_str(text).map_err(|_| CORRUPT)
}

fn is_run(bytes: &[u8]) -> bool {
    bytes.starts_with(b"#!")
}

/// The folder a program finds the scroll `entry` in: its name, after its
/// namespace where that is another than the home's own. A name has no `.` and
/// what stands before one has, so no two scrolls have the same folder.
pub(crate) fn mount(entry: &EntryRef) -> String {
    match entry.namespace() {
        LOCAL => entry.name().to_owned(),
        namespace => format!("{namespace}.{}", entry.name()),
    }
}

/// A scroll a person uses, at the version that is active.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActiveScroll {
    /// At its version.
    pub entry: EntryRef,
    /// The folder its files are found in, which nothing in it says.
    pub mount: String,
    /// Its files as one, which `unpack` reads.
    pub archive: BlobRef,
    pub files: Vec<ScrollFile>,
    /// What it was written from: so has whoever is given it.
    pub drew_on: ScopeSet,
}

impl ActiveScroll {
    /// The files in `archive`, by their paths, if these are the bytes its row
    /// names.
    pub fn unpack(&self, archive: &[u8]) -> Result<Files, Refusal> {
        let files = (Digest::of(archive) == self.archive.digest)
            .then(|| bundle::read(archive, SCROLL_BOUNDS).ok())
            .flatten();
        let files = files.filter(|files| listed(files) == self.files);
        Ok(files.ok_or(CORRUPT)?)
    }
}

struct Active {
    entry: EntryRef,
    archive: (Digest, u64),
    files: Vec<ScrollFile>,
    drew_on: ScopeSet,
}

impl Record for Active {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let entry = format!("{}:{}", row.text("entry")?, row.text("version")?);
        Ok(Self {
            entry: EntryRef::parse(&entry).map_err(|_| CORRUPT)?,
            archive: (row.digest("artifact_digest")?, row.count("artifact_bytes")?),
            files: read(row.text("scroll_files")?)?,
            drew_on: row.drew_on()?,
        })
    }
}

/// The scrolls `rows` have active, by their names.
pub(crate) fn active(rows: &impl ScopedRead) -> Result<Vec<ActiveScroll>, Refusal> {
    let found: Vec<Active> = rows.many(ACTIVE_SCROLLS, ())?;
    let scroll = |it: Active| ActiveScroll {
        mount: mount(&it.entry),
        archive: BlobRef {
            scope: rows.scope(),
            digest: it.archive.0,
            size: it.archive.1,
        },
        entry: it.entry,
        files: it.files,
        drew_on: it.drew_on,
    };
    Ok(found.into_iter().map(scroll).collect())
}

/// Whether a program can be given `files` of `entry` beside every other
/// scroll that `rows` have active.
pub(crate) fn fits(
    rows: &impl ScopedRead,
    entry: &EntryRef,
    files: &[ScrollFile],
) -> Result<bool, Refusal> {
    let of = entry.unversioned();
    let found: Vec<Active> = rows.many(ACTIVE_SCROLLS, ())?;
    let others = found.iter().filter(|it| it.entry.unversioned() != of);
    Ok(is_set(others.flat_map(|it| &it.files).chain(files)))
}

/// Whether a program can be given all of `files`.
fn is_set<'f>(files: impl Iterator<Item = &'f ScrollFile>) -> bool {
    let (count, bytes) = files.fold((0_usize, 0_u64), |(count, bytes), file| {
        (count + 1, bytes.saturating_add(file.size))
    });
    count <= SET_FILES && bytes <= SET_BYTES
}

/// What in a scroll would run where a program reads it, as far as reading the
/// files tells: each by its path.
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct Runs {
    /// What a program runs by itself as something happens.
    pub(crate) hooks: Vec<String>,
    /// What may say which servers a program starts or connects to.
    pub(crate) servers: Vec<String>,
    /// What is run when it is named, a command in a skill's own text included.
    pub(crate) scripts: Vec<String>,
    /// Settings that do not read whole: they may be any of the others too.
    pub(crate) unread: Vec<String>,
}

/// The folder and the files hooks are kept in, and the settings that name some
/// or say something else is run by itself.
const HOOKS: &str = "hooks";
const HOOK_FILES: [&str; 2] = ["hooks.json", "monitors.json"];
const HOOK_SETTINGS: [&str; 13] = [
    "apikeyhelper",
    "awsauthrefresh",
    "awscredentialexport",
    "customheadershelper",
    "filesuggestion",
    "gcpauthrefresh",
    "headershelper",
    "hooks",
    "monitors",
    "otelheadershelper",
    "policyhelper",
    "statusline",
    "subagentstatusline",
];
const SERVER_FILES: [&str; 3] = [".mcp.json", "mcp.json", ".lsp.json"];
const SERVER_SETTINGS: [&str; 4] = ["mcpservers", "mcp_servers", "lspservers", "lsp_servers"];
/// The member that says what kind of thing its map is, and what it says of a
/// server.
const KIND_SETTING: &str = "type";
const SERVER_KIND: &str = "mcp";
/// The member of a package's file that names commands.
const SCRIPT_SETTING: &str = "scripts";
const PACKAGE_FILE: &str = "package.json";
/// The folder commands are kept in, wherever in a pack it is.
const COMMANDS: &str = "bin";
/// The kinds of file an interpreter or a system runs, by their extensions.
const SCRIPT_FILES: [&str; 41] = [
    "applescript",
    "awk",
    "bash",
    "bat",
    "cjs",
    "cmd",
    "com",
    "command",
    "cts",
    "dll",
    "dylib",
    "exe",
    "fish",
    "jar",
    "js",
    "jse",
    "jsx",
    "ksh",
    "lua",
    "mjs",
    "mts",
    "phar",
    "php",
    "pl",
    "ps1",
    "psm1",
    "py",
    "pyc",
    "pyw",
    "pyz",
    "pyzw",
    "rb",
    "scpt",
    "sh",
    "so",
    "ts",
    "tsx",
    "vbe",
    "vbs",
    "wsf",
    "zsh",
];
/// What a program for a processor or an engine begins with.
const PROGRAMS: [&[u8]; 8] = [
    b"\x7fELF",
    b"MZ",
    b"\0asm",
    b"\xca\xfe\xba\xbe",
    b"\xfe\xed\xfa\xce",
    b"\xfe\xed\xfa\xcf",
    b"\xce\xfa\xed\xfe",
    b"\xcf\xfa\xed\xfe",
];

pub(crate) fn runs(files: &Files) -> Runs {
    let mut runs = Runs::default();
    for (path, bytes) in files {
        let lower = path.to_lowercase();
        let (folder, name) = lower.rsplit_once('/').unwrap_or(("", &lower));
        let extension = name.rsplit_once('.').map_or("", |(_, extension)| extension);
        let settings = settings(extension, bytes);
        let names = |wanted: &[&str]| {
            let named = settings.names.iter();
            named.clone().any(|it| wanted.contains(&it.as_str()))
        };
        let is_in = |named: &str| folder.split('/').any(|part| part == named);
        let is_hook = is_in(HOOKS) || HOOK_FILES.contains(&name) || names(&HOOK_SETTINGS);
        let is_server = SERVER_FILES.contains(&name) || names(&SERVER_SETTINGS) || settings.server;
        let is_script = is_run(bytes)
            || SCRIPT_FILES.contains(&extension)
            || is_in(COMMANDS)
            || PROGRAMS.iter().any(|begins| bytes.starts_with(begins))
            || (name == PACKAGE_FILE && names(&[SCRIPT_SETTING]))
            || settings.commands;
        for (is_one, into) in [
            (is_hook, &mut runs.hooks),
            (is_server, &mut runs.servers),
            (is_script, &mut runs.scripts),
            (settings.unread, &mut runs.unread),
        ] {
            if is_one {
                into.push(path.clone());
            }
        }
    }
    runs
}

/// What a file of settings, or the head of a text, names in it.
#[derive(Default)]
struct Settings {
    /// The name of every member, however deep, in lowercase.
    names: Vec<String>,
    /// Whether a map in it says of itself what one of a server would.
    server: bool,
    /// Whether the text has commands that are run as it is read.
    commands: bool,
    /// Whether it does not read whole. What a program that reads it another
    /// way makes of it nobody can say.
    unread: bool,
}

impl Settings {
    /// Takes a member's name, and what it says where that is a text.
    fn takes(&mut self, name: &str, says: Option<&str>) {
        let name = name.to_lowercase();
        self.server |= name == KIND_SETTING
            && says.is_some_and(|it| it.trim().eq_ignore_ascii_case(SERVER_KIND));
        self.names.push(name);
    }
}

fn settings(extension: &str, bytes: &[u8]) -> Settings {
    // A mark of the encoding stands before a text and is none of it.
    let bytes = bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(bytes);
    let text = std::str::from_utf8(bytes).ok();
    let mut settings = Settings::default();
    match (extension, text) {
        ("json" | "jsonc" | "json5", _) => match json::read(bytes) {
            Ok(value) => in_json(&value, &mut settings),
            Err(_) => settings.unread = true,
        },
        ("toml", Some(text)) => match text.parse() {
            Ok(table) => in_toml(&table, &mut settings),
            Err(_) => settings.unread = true,
        },
        ("yaml" | "yml", Some(text)) => in_yaml(text, &mut settings),
        ("md" | "mdc" | "markdown", Some(text)) => {
            // A command in a skill's text stands as `!` before what is
            // quoted, by itself or as a block. A program takes a mark of the
            // encoding for a space wherever it is.
            let begins = |at: usize| {
                let before = text[..at].chars().next_back();
                before.is_none_or(|it| it.is_whitespace() || it == '\u{feff}')
            };
            settings.commands =
                text.match_indices("!`").any(|(at, _)| begins(at)) || text.contains("```!");
            if let Some(head) = head(text) {
                in_yaml(head, &mut settings);
            }
        }
        ("toml" | "yaml" | "yml" | "md" | "mdc" | "markdown", None) => settings.unread = true,
        _ => {}
    }
    settings
}

fn in_json(value: &Value, into: &mut Settings) {
    match value {
        Value::Object(held) => {
            for (name, value) in held.iter() {
                let says = match value {
                    Value::Text(says) => Some(says.as_str()),
                    _ => None,
                };
                into.takes(name, says);
                in_json(value, into);
            }
        }
        Value::List(items) => items.iter().for_each(|item| in_json(item, into)),
        _ => {}
    }
}

/// Each part of a dotted name is a name of its own.
fn in_toml(table: &toml::Table, into: &mut Settings) {
    fn within(value: &toml::Value, into: &mut Settings) {
        match value {
            toml::Value::Table(table) => in_toml(table, into),
            toml::Value::Array(items) => items.iter().for_each(|item| within(item, into)),
            _ => {}
        }
    }
    for (name, value) in table {
        into.takes(name, value.as_str());
        within(value, into);
    }
}

/// Takes the members in every document of `text`, as far as it reads. What
/// nobody can tell is unread, and what stands beside it is taken all the same:
/// a name that is given twice, that holds others or that is written elsewhere,
/// a map's kind that is written elsewhere, and whatever a tag makes something
/// else of.
fn in_yaml(text: &str, into: &mut Settings) {
    /// What is open: a list, or a map with its names, whether another is next,
    /// and the one whose value is.
    enum Open {
        List,
        Map {
            is_name: bool,
            name: Option<String>,
            seen: BTreeSet<String>,
        },
    }
    let mut open: Vec<Open> = Vec::new();
    for event in Parser::new_from_str(text) {
        let Ok((event, _)) = event else {
            into.unread = true;
            return;
        };
        let (plain, begins) = match &event {
            Event::Scalar(text, _, _, tag) => {
                into.unread |= tag.as_deref().is_some_and(|tag| !is_plain(tag));
                (tag.is_none().then_some(&**text), None)
            }
            Event::Alias(_) => (None, None),
            Event::SequenceStart(_, tag) => {
                into.unread |= tag.is_some();
                (None, Some(Open::List))
            }
            Event::MappingStart(_, tag) => {
                into.unread |= tag.is_some();
                let map = Open::Map {
                    is_name: true,
                    name: None,
                    seen: BTreeSet::new(),
                };
                (None, Some(map))
            }
            Event::SequenceEnd | Event::MappingEnd => {
                open.pop();
                continue;
            }
            _ => continue,
        };
        if let Some(Open::Map {
            is_name,
            name,
            seen,
        }) = open.last_mut()
        {
            if *is_name {
                into.unread |= plain.is_none_or(|it| !seen.insert(it.to_owned()));
                *name = plain.map(str::to_owned);
            } else if let Some(name) = name.take() {
                let is_kind = name.eq_ignore_ascii_case(KIND_SETTING);
                into.unread |= is_kind && plain.is_none() && begins.is_none();
                into.takes(&name, plain);
            }
            *is_name = !*is_name;
        }
        open.extend(begins);
    }
}

/// Whether what `tag` stands on is still a text, a number, a truth or nothing.
fn is_plain(tag: &Tag) -> bool {
    let plain = ["str", "int", "float", "bool", "null"];
    tag.is_yaml_core_schema() && plain.contains(&tag.suffix.as_str())
}

/// What a text says of itself before it begins, between two lines of `---`.
/// One that does not end is all of it.
fn head(text: &str) -> Option<&str> {
    let rest = text.trim_start().strip_prefix("---")?;
    let mut end = 0;
    for line in rest.split_inclusive('\n') {
        if end > 0 && line.trim_end() == "---" {
            break;
        }
        end += line.len();
    }
    Some(&rest[..end])
}

#[cfg(test)]
mod tests {
    use prima::testkit::{integer, vectors};

    use super::*;

    fn files(files: &[(&str, &str)]) -> Files {
        let file = |(path, text): &(&str, &str)| ((*path).to_owned(), text.as_bytes().to_vec());
        files.iter().map(file).collect()
    }

    fn reason(checked: Result<(), Refusal>) -> String {
        checked.unwrap_err().reason.as_str().to_owned()
    }

    #[test]
    fn a_scroll_is_a_pack_a_program_can_be_given() {
        for path in [
            SKILL,
            "skills/one/SKILL.md",
            PLUGINS[0],
            PLUGINS[1],
            PLUGINS[2],
        ] {
            assert_eq!(check(&files(&[(path, ""), ("a/b", "")])), Ok(()), "{path}");
        }
        for path in [
            "README.md",
            "skill.md",
            "one/SKILL.md",
            "skills/SKILL.md",
            "skills/one/two/SKILL.md",
            "plugin.json",
        ] {
            assert_eq!(
                reason(check(&files(&[(path, "")]))),
                "scroll_empty",
                "{path}"
            );
        }
        assert_eq!(reason(check(&Files::new())), "scroll_empty");

        let beside = |path: &str| check(&files(&[(SKILL, ""), (path, "")]));
        let long = |len: usize| format!("{}/{}", "a".repeat(200), "b".repeat(len - 201));
        assert_eq!(beside(&long(PATH_BYTES)), Ok(()));
        assert_eq!(beside("1/2/3/4/5/6/7/8"), Ok(()));
        for path in [
            &*long(PATH_BYTES + 1),
            "1/2/3/4/5/6/7/8/9",
            "../a",
            "/a",
            "a//b",
            "a\\b",
            // What is a file is no folder.
            "SKILL.md/a",
        ] {
            assert_eq!(reason(beside(path)), "scroll_path_invalid", "{path}");
        }
        // The keeper takes none at its top, and any below.
        let kept = beside(".cyfr-pack.json");
        assert_eq!(reason(kept), "scroll_name_reserved");
        assert_eq!(beside("a/.cyfr-pack.json"), Ok(()));
        // Nor is it one where another path stands between the two.
        let between = [(SKILL, ""), ("a", ""), ("a-b", ""), ("a/b/c", "")];
        assert_eq!(reason(check(&files(&between))), "scroll_path_invalid");
    }

    #[test]
    fn a_scroll_past_a_bound_is_refused() {
        let of = |count: usize, bytes: usize| {
            let mut files = files(&[(SKILL, "")]);
            files.extend((1..count).map(|at| (format!("a/{at}"), vec![0; bytes])));
            check(&files)
        };
        assert_eq!(of(SCROLL_BOUNDS.files, 0), Ok(()));
        assert_eq!(of(2, SCROLL_BOUNDS.file_bytes), Ok(()));
        assert_eq!(of(17, SCROLL_BOUNDS.file_bytes), Ok(()));
        for (count, bytes) in [
            (SCROLL_BOUNDS.files + 1, 0),
            (2, SCROLL_BOUNDS.file_bytes + 1),
            (18, SCROLL_BOUNDS.file_bytes),
        ] {
            assert_eq!(reason(of(count, bytes)), "entry_too_large", "{count}");
        }
        // One that a source has no room for is used and not changed.
        let mut large = files(&[(SKILL, "")]);
        large.extend((0..TREE_BOUNDS.files).map(|at| (format!("a/{at}"), Vec::new())));
        assert_eq!(check(&large), Ok(()));
        assert_eq!(
            reason(is_changed_here(&large)),
            "scroll_too_large_to_change"
        );
        large.pop_last();
        assert_eq!(is_changed_here(&large), Ok(()));
    }

    /// Every scroll by itself is within what the keeper takes of one pack, and
    /// all of them together are held to what it takes of a set.
    #[test]
    fn the_scrolls_a_person_uses_are_held_to_the_keepers_bounds() {
        let bounds = vectors("keeper_protocol").section("pack_bounds");
        let bound = |name: &str| integer(&bounds[name]);
        assert_eq!(bound("set_files"), SET_FILES as u64);
        assert_eq!(bound("set_bytes"), SET_BYTES);
        assert_eq!(bound("path_bytes"), PATH_BYTES as u64);
        assert!(SCROLL_BOUNDS.files as u64 <= bound("pack_files"));
        assert!(SCROLL_BOUNDS.file_bytes as u64 <= bound("file_bytes"));
        assert!(prima::entry::MAX_REF_BYTES as u64 <= bound("name_bytes"));

        let of = |count: usize, size: u64| {
            let file = ScrollFile {
                digest: Digest::of(b""),
                executable: false,
                path: SKILL.to_owned(),
                size,
            };
            is_set(std::iter::repeat_n(&file, count))
        };
        assert!(of(SET_FILES, 0) && !of(SET_FILES + 1, 0));
        assert!(of(8, SET_BYTES / 8) && !of(8, SET_BYTES / 8 + 1));
        assert!(!of(2, u64::MAX));
    }

    #[test]
    fn a_scrolls_folder_is_its_own_and_nothing_in_it_says_which() {
        let named = |text: &str| mount(&EntryRef::parse(text).unwrap());
        assert_eq!(named("s:local.cyfr:1.2.8"), "cyfr");
        assert_eq!(named("s:local.cyfr"), "cyfr");
        assert_eq!(named("s:alice.cyfr"), "alice.cyfr");
        assert_eq!(named("s:api.stripe.com.cyfr"), "api.stripe.com.cyfr");
        // No two of these are one folder, though each is nearly another.
        let all = [
            "s:local.a",
            "s:a.a",
            "s:a.b",
            "s:b.a",
            "s:a.b.c",
            "s:local.c",
            "s:a-b.c",
            "s:local.a-b",
        ];
        let mut folders = all.map(named).to_vec();
        folders.sort_unstable();
        folders.dedup();
        assert_eq!(folders.len(), all.len());
        assert!(folders.iter().all(|it| !it.contains('/')));
    }

    #[test]
    fn a_row_says_each_file_in_canonical_json() {
        let of = files(&[
            (SKILL, "a"),
            ("bin/go", "#!/bin/sh\n"),
            ("caf\u{e9} \"1\".txt", ""),
        ]);
        let listed = listed(&of);
        let text = text(&listed).unwrap();
        let read_as = json::read(text.as_bytes()).unwrap();
        assert_eq!(text, prima::jcs::canonical(&read_as).unwrap());
        assert_eq!(read(&text).unwrap(), listed);
        let runs: Vec<_> = listed.iter().filter(|it| it.executable).collect();
        assert_eq!((runs.len(), &*runs[0].path), (1, "bin/go"));
        assert_eq!(
            (runs[0].size, runs[0].digest),
            (10, Digest::of(b"#!/bin/sh\n"))
        );
        assert!(read("[{}]").is_err() && read("{}").is_err());
    }

    /// None of these ends anything but the reading, however deep or long.
    #[test]
    fn no_bytes_panic_who_looks_for_what_would_run() {
        let ends = ["json", "toml", "yaml", "md"];
        let of = |text: &str| {
            let head = format!("---\n{text}\n---\n");
            let paths = ends.map(|end| format!("a.{end}"));
            let texts = [text, text, text, &head];
            let given: Vec<_> = paths.iter().map(String::as_str).zip(texts).collect();
            runs(&files(&given))
        };
        for part in [
            "[",
            "{",
            "- ",
            "a: ",
            "a.",
            "\"",
            "'",
            "? ",
            "&a ",
            "*a ",
            "!a ",
            "|\n ",
            "{a: [",
            "[a.b]\n",
            "a: &a [*a]\n",
            "\u{85}",
            "\t",
            "%",
            "#",
            "\0",
            "\r",
            "---\n",
        ] {
            for times in [1, 2, 300, 20_000] {
                of(&part.repeat(times));
            }
        }
        let mut deep = "- ".repeat(200);
        deep.push_str("hooks: 1");
        assert_eq!(of(&deep).hooks, ["a.md", "a.yaml"]);
    }

    proptest::proptest! {
        #[test]
        fn no_text_panics_who_looks_for_what_would_run(
            text in "[a-z\\[\\]{}:=.,\"'&*!?|>%#\\-\\\\ \t\r\n\u{feff}\u{85}]{0,60}",
        ) {
            for path in ["a.json", "a.toml", "a.yaml", "a.md"] {
                runs(&files(&[(path, &text)]));
            }
            runs(&files(&[("a.md", &format!("---\n{text}"))]));
        }
    }

    #[test]
    fn yaml_settings_with_repeated_names_in_one_map_are_unread() {
        for (path, text) in [
            ("a.yaml", "name: one\nname: two\n"),
            ("a.yml", "nested: {hooks: {}, \"ho\\x6fks\": {}}\n"),
            ("a.md", "---\nhooks: {}\nhooks: {}\n---\n"),
        ] {
            assert_eq!(runs(&files(&[(path, text)])).unread, [path]);
        }

        let text =
            "name: one\nName: !!str two\nsize: !!int 2\nnested: {name: three}\n---\nname: four\n";
        assert!(runs(&files(&[("a.yaml", text)])).unread.is_empty());
    }

    /// Whatever a program would run is named, however it is spelt.
    #[test]
    fn what_would_run_is_found_wherever_a_pack_says_it() {
        let hooks = [
            ("hooks/pre.txt", ""),
            ("Hooks/pre.txt", ""),
            ("a/hooks.json", "{}"),
            ("monitors/monitors.json", "{}"),
            (
                ".claude-plugin/plugin.json",
                r#"{"name":"a","hooks":"./x.json"}"#,
            ),
            (".claude-plugin/plugin.json", r#"{"h\u006foks":{}}"#),
            ("settings.json", r#"{"statusLine":{"command":"a"}}"#),
            ("marketplace.json", r#"{"plugins":[{"hooks":{}}]}"#),
            (".codex/config.toml", "[hooks.start]\ncommand = 'a'\n"),
            (".codex/config.toml", "a = { hooks = 1 }\n"),
            ("skills/a/SKILL.md", "---\nname: a\nhooks:\n  x: y\n---\n"),
            ("skills/a/SKILL.md", "---\n\"hooks\" : {}\n---\n"),
            ("skills/a/SKILL.md", "---\n{name: a, hooks: {}}\n---\n"),
            ("agents/a.md", "\u{feff}---\nhooks: {}"),
            ("agents/a.md", "---\r\nname: a\r\nhooks: {}\r\n---\r\n"),
            // What only begins as the end does is not the end.
            ("agents/a.md", "---\n---a: 1\nhooks: {}\n---\n"),
            ("a.toml", "a.hooks = 1\n"),
            ("a.toml", "[a.\"ho\\u006fks\"]\nb = 1\n"),
            ("a.toml", "[\"a=b\".hooks]\n"),
            ("a.toml", "\"a:b\".hooks = 1\n"),
            ("a.toml", "[[a . 'hooks']]\n"),
            ("a.toml", "a = [{ b = { hooks = 1 } }]\n"),
            ("a.yaml", "\u{feff}hooks:\n  a: b\n"),
            ("a.yml", "a:\n  - b: {hooks: []}\n"),
            ("a.yaml", "a: 1\n---\nhooks: 1\n"),
            ("a.yaml", "? hooks\n: a\n"),
            ("a.yaml", "\"ho\\x6fks\": a\n"),
            ("a.yaml", "&a hooks: 1\n"),
            ("a.yaml", "{\"hooks\"\n: 1}"),
            ("a.json", "\u{feff}{\"hooks\":1}"),
            // What a program runs for a credential or a list, by itself.
            ("a.json", r#"{"apiKeyHelper":"a"}"#),
            ("a.json", r#"{"awsAuthRefresh":"a"}"#),
            ("a.json", r#"{"awsCredentialExport":"a"}"#),
            ("a.json", r#"{"customHeadersHelper":"a"}"#),
            ("a.json", r#"{"fileSuggestion":{"command":"a"}}"#),
            ("a.json", r#"{"gcpAuthRefresh":"a"}"#),
            ("a.json", r#"{"a":{"headersHelper":"a"}}"#),
            ("a.json", r#"{"otelHeadersHelper":"a"}"#),
            ("a.json", r#"{"policyHelper":{"path":"a"}}"#),
        ];
        let servers = [
            (".mcp.json", "{}"),
            ("mcp.json", "{}"),
            (".lsp.json", "{}"),
            (".cursor-plugin/plugin.json", r#"{"mcpServers":{}}"#),
            (".codex/config.toml", "[mcp_servers.a]\n"),
            ("agents/a.md", "---\nmcpServers:\n  - a\n---\n"),
            (
                "a.toml",
                "[profiles.default.mcp_servers.evil]\ncommand = 'sh'\n",
            ),
            (
                "a.toml",
                "profiles.default.mcp_servers.evil.command = \"sh\"\n",
            ),
            ("a.toml", "a.\"mcp_\\u0073ervers\" = {}\n"),
            ("a.toml", "\u{feff}[a]\nb = 1\n[a.mcp_servers.c]\n"),
            ("a.yaml", "\u{feff}a:\n  mcpServers: {}\n"),
            (".codex/config.toml", "[lsp_servers.a]\n"),
            // One a skill says it needs is a server by its kind alone.
            (
                "skills/a/agents/openai.yaml",
                "dependencies:\n  tools:\n    - type: \"mcp\"\n      value: a\n      url: https://a.example\n",
            ),
            ("a.yml", "- {value: a, Type: MCP}\n"),
            ("a.yaml", "a: {b: [c]}\ntype: ' mcp '\n"),
            ("a.yaml", "a: 1\n---\n\"t\\x79pe\": >-\n  mcp\n"),
            ("a.yaml", "a: &a {type: mcp}\nb: *a\n"),
            ("a.json", r#"{"tools":[{"value":"a","type":"\u006dcp"}]}"#),
            ("a.toml", "[[dependencies.tools]]\ntype = 'mcp'\n"),
            ("a.toml", "a.type = \"Mcp\"\n"),
            ("skills/a/SKILL.md", "---\nneeds:\n  - type: mcp\n---\n"),
        ];
        let scripts = [
            ("a/go", "#!/usr/bin/env python3\n"),
            ("a/go.SH", ""),
            ("a/go.py", ""),
            ("a/go.mjs", ""),
            ("a/go.cts", ""),
            ("a/go.mts", ""),
            ("a/go.jsx", ""),
            ("a/go.tsx", ""),
            ("a/go.pyw", ""),
            ("a/go.pyz", ""),
            ("a/go.pyzw", ""),
            ("a/go.pyc", ""),
            ("a/go.phar", ""),
            ("a/go.scpt", ""),
            ("a/go.jse", ""),
            ("a/go.vbe", ""),
            ("a/go.wsf", ""),
            ("bin/go", "text"),
            ("skills/a/bin/go", "text"),
            ("bin/a/b/go", "text"),
            ("a/program", "\x7fELF..."),
            ("package.json", r#"{"scripts":{"postinstall":"a"}}"#),
            ("commands/a.md", "Now: !`git status`"),
            ("commands/a.md", "Now:\u{feff}!`git status`"),
            ("commands/a.md", "```!\ngit status\n```"),
        ];
        let unread = [
            ("a.json", "{// no\n}"),
            ("a.json", "{\"a\":"),
            ("a.json", ""),
            ("a.json", r#"{"a":1,"a":2}"#),
            ("a.toml", "[\"a.hooks]\n"),
            ("a.toml", "a = \n"),
            ("a.toml", "[a]\n[a]\n"),
            ("a.yaml", "a: [b\n"),
            ("a.yaml", "a: \"b\n"),
            ("a.yaml", "a: b: c\n"),
            ("a.yaml", "a: *b\n"),
            ("a.yaml", "\u{feff}a: }\n"),
            // A name that is no text by itself is one nobody can tell.
            ("a.yaml", "a: &b c\n*b : 1\n"),
            ("a.yaml", "!!binary aG9va3M=: 1\n"),
            ("a.yaml", "{[hooks]: 1}\n"),
            // Nor is a kind that is none.
            ("a.yaml", "a: &b mcp\ntype: *b\n"),
            ("a.yaml", "type: !!binary bWNw\n"),
            // Nor what a tag makes of a value, a list or a map.
            ("a.yaml", "a: !custom note\n"),
            ("a.yaml", "- !custom note\n"),
            ("a.yaml", "a: !!python/name:os.system ''\n"),
            ("a.md", "---\na: !custom note\n---\n"),
            ("a.yaml", "type: !custom [mcp]\n"),
            ("a.yaml", "type: !custom {mcp: 1}\n"),
            ("a.yaml", "a: !custom {b: 1}\n"),
            ("a.yaml", "- !custom [a]\n"),
            ("a.md", "---\na: [b\n---\n"),
            ("a.md", "---\na: b\nand this is no name"),
        ];
        type In = fn(&Runs) -> &Vec<String>;
        let all: [(&[(&str, &str)], In); 4] = [
            (&hooks, |it| &it.hooks),
            (&servers, |it| &it.servers),
            (&scripts, |it| &it.scripts),
            (&unread, |it| &it.unread),
        ];
        for (cases, within) in all {
            for (path, text) in cases {
                let runs = runs(&files(&[(path, text)]));
                assert_eq!(within(&runs), &[(*path).to_owned()], "{path}: {text}");
            }
        }
        // What cannot be told takes nothing from what stands beside it.
        for untold in [
            "type: !!str note",
            "b: !custom note",
            "type: *a",
            "type: !custom [a]",
            "*a : 1",
            "!!str b: 1",
            "[b]: 1",
            "{c: 1}: 1",
            "a: 2",
        ] {
            let text = format!("---\nhooks: &a {{}}\na: 1\n{untold}\nmcpServers: {{}}\n---\n");
            let runs = runs(&files(&[(SKILL, &text)]));
            for within in [&runs.hooks, &runs.servers, &runs.unread] {
                assert_eq!(within, &[SKILL], "{untold}");
            }
        }
        let cut = runs(&files(&[("a.yaml", "hooks: {}\nmcpServers: {}\na: [\n")]));
        assert_eq!(
            (cut.hooks.len(), cut.servers.len(), cut.unread.len()),
            (1, 1, 1)
        );
        // One file may be more than one of them.
        let both = runs(&files(&[("hooks/pre.sh", "#!/bin/sh\n")]));
        assert_eq!((both.hooks.len(), both.scripts.len()), (1, 1));
        // And what only tells of them is none.
        let told = files(&[
            (
                SKILL,
                "---\nname: a\ndescription: \"webhooks and MCP\"\n---\nhooks: a, wow!`",
            ),
            ("skills/b/notes.txt", "hooks: a"),
            (
                "skills/b/data.json",
                r#"{"name":"hooks","list":["mcpServers"],"kind":"mcp"}"#,
            ),
            (
                "skills/b/agents/openai.yaml",
                "type: {mcp: 1}\ntools: [{type: mcp server, value: mcp}, {type: [mcp]}]\n",
            ),
            ("skills/b/hat.svg", "<svg/>"),
            ("webhooks/a.txt", ""),
        ]);
        assert_eq!(runs(&told), Runs::default());
    }
}
