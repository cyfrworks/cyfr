// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a manifest says of the files a run may try to reach.

use compendium::Storage;

/// What a run does to a path of its person's files.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Act {
    Read,
    Write,
    Append,
    List,
    Delete,
    Exists,
}

impl Act {
    pub(crate) const ALL: [Self; 6] = [
        Self::Read,
        Self::Write,
        Self::Append,
        Self::List,
        Self::Delete,
        Self::Exists,
    ];

    /// As a manifest and a call name it.
    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::Read => "read",
            Self::Write => "write",
            Self::Append => "append",
            Self::List => "list",
            Self::Delete => "delete",
            Self::Exists => "exists",
        }
    }

    pub(crate) fn from_name(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|act| act.name() == name)
    }

    /// Whether a file's contents come with it.
    pub(crate) const fn brings_contents(self) -> bool {
        matches!(self, Self::Write | Self::Append)
    }
}

/// Where a person's files are. Nothing else of their athanor is a file.
const ROOT: &str = "data/";
/// The most characters of a path that a card shows whole.
const MAX_PATH_CHARS: usize = 512;

/// `path` as `act` reaches it, or none where it names nothing `act` can be
/// done to: names between slashes below `ROOT`, none of them empty or a
/// step elsewhere. A folder ends in a slash. It is listed with or without
/// it, and nothing else is done to one but asking whether it is there.
pub(crate) fn path_of(act: Act, path: &str) -> Option<String> {
    let folder = path.ends_with('/');
    let listed = act == Act::List && !folder;
    let path = if listed {
        format!("{path}/")
    } else {
        path.to_owned()
    };
    let names = path.strip_suffix('/').unwrap_or(&path);
    let plain = |name: &str| {
        !matches!(name, "" | "." | "..") && !name.contains('\\') && !name.contains(char::is_control)
    };
    let taken = !folder || matches!(act, Act::List | Act::Exists);
    let shown = path.chars().count() <= MAX_PATH_CHARS;
    (taken && shown && path.starts_with(ROOT) && names.split('/').all(plain)).then_some(path)
}

/// The path of `storage`'s that covers `path`, if one does: itself, the
/// nearest folder it is below, or, where a manifest names every path, the
/// topmost. What a standing answer is given for is no wider than it.
pub(crate) fn covering(storage: &Storage, path: &str) -> Option<String> {
    let covers = |declared: &&String| {
        *declared == path || declared.ends_with('/') && path.starts_with(declared.as_str())
    };
    let nearest = storage
        .paths
        .iter()
        .filter(covers)
        .max_by_key(|it| it.len());
    let everything = || {
        let named = storage.paths.iter().any(|declared| declared == "*");
        named.then(|| ROOT.to_owned())
    };
    nearest.cloned().or_else(everything)
}

/// Whether `storage` names `act` at all.
pub(crate) fn may(storage: &Storage, act: Act) -> bool {
    storage.actions.iter().any(|named| named == act.name())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn storage(paths: &[&str], actions: &[&str]) -> Storage {
        let owned = |items: &[&str]| items.iter().map(|it| (*it).to_owned()).collect();
        Storage {
            paths: owned(paths),
            actions: owned(actions),
        }
    }

    #[test]
    fn a_path_has_one_spelling_below_the_root_of_a_person_s_files() {
        for path in ["data/a.md", "data/notes/a.md", "data/a b/ü.txt"] {
            for act in Act::ALL {
                let reached = match act {
                    Act::List => format!("{path}/"),
                    _ => path.to_owned(),
                };
                assert_eq!(path_of(act, path), Some(reached), "{act:?}");
            }
        }
        // A folder is listed, and asked for, and nothing else.
        for act in Act::ALL {
            let folder = path_of(act, "data/notes/");
            let listed = matches!(act, Act::List | Act::Exists);
            assert_eq!(folder.is_some(), listed, "{act:?}");
        }
        assert_eq!(path_of(Act::List, "data"), Some("data/".to_owned()));
        for nowhere in [
            "",
            "/",
            "a.md",
            "/data/a.md",
            "entries/r/x",
            "database/a.md",
            "data//a.md",
            "data/../entries/a",
            "data/./a.md",
            "data/..",
            "data/a\\b",
            "data/a\nb",
            "data/a\u{0}",
        ] {
            for act in Act::ALL {
                assert_eq!(path_of(act, nowhere), None, "{act:?} {nowhere:?}");
            }
        }
        let long = format!("data/{}", "a".repeat(MAX_PATH_CHARS));
        assert_eq!(path_of(Act::Read, &long), None);
    }

    #[test]
    fn a_path_is_covered_by_the_nearest_the_manifest_names() {
        let named = storage(&["data/notes/", "data/notes/old/", "data/one.txt"], &[]);
        let covers = |path| covering(&named, path);
        assert_eq!(covers("data/notes/a.md"), Some("data/notes/".to_owned()));
        assert_eq!(covers("data/notes/"), Some("data/notes/".to_owned()));
        assert_eq!(
            covers("data/notes/old/a"),
            Some("data/notes/old/".to_owned())
        );
        assert_eq!(covers("data/one.txt"), Some("data/one.txt".to_owned()));
        for outside in [
            "data/",
            "data/notes",
            "data/notesx/a",
            "data/one.txt.bak",
            "data/two.txt",
        ] {
            assert_eq!(covers(outside), None, "{outside}");
        }
        let every = storage(&["*", "data/notes/"], &["read"]);
        assert_eq!(covering(&every, "data/x"), Some("data/".to_owned()));
        assert_eq!(
            covering(&every, "data/notes/x"),
            Some("data/notes/".to_owned())
        );
        assert_eq!(covering(&storage(&[], &["read"]), "data/x"), None);
        assert!(may(&every, Act::Read) && !may(&every, Act::Write));
        for act in Act::ALL {
            assert_eq!(Act::from_name(act.name()), Some(act));
        }
        assert_eq!(Act::from_name("move"), None);
    }
}
