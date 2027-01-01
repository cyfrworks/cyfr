// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a manifest says of the files a run may try to reach.

use compendium::Storage;

use crate::core::files::Path;

/// What a run does to a path of its person's files.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Act {
    Read,
    Write,
    /// Writes over a file that still holds what was read of it.
    Replace,
    Append,
    List,
    Delete,
    Exists,
}

impl Act {
    pub(crate) const ALL: [Self; 7] = [
        Self::Read,
        Self::Write,
        Self::Replace,
        Self::Append,
        Self::List,
        Self::Delete,
        Self::Exists,
    ];

    /// What it is, as somebody is told that it is not allowed.
    pub(crate) const fn said(self) -> &'static str {
        match self {
            Self::Read => "reading files",
            Self::Write => "writing files",
            Self::Replace => "replacing files",
            Self::Append => "adding to files",
            Self::List => "listing folders",
            Self::Delete => "deleting files",
            Self::Exists => "checking whether a file exists",
        }
    }

    /// As a call names it, and a manifest where `needs` has it.
    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::Read => "read",
            Self::Write => "write",
            Self::Replace => "replace",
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
        matches!(self, Self::Write | Self::Replace | Self::Append)
    }

    /// What a manifest has to name for it. Whether a file still holds what it
    /// did is a thing one learns by reading.
    const fn needs(&self) -> &[Self] {
        match self {
            Self::Replace => &[Self::Read, Self::Write],
            _ => std::slice::from_ref(self),
        }
    }
}

/// Where a person's files are. Nothing else of their athanor is a file.
const ROOT: &str = "data/";

/// `path` as `act` reaches it, or none where it names nothing `act` can be
/// done to: a file's of the person's, or a folder's, which ends in a slash. A
/// folder is listed with or without it, and nothing else is done to one but
/// asking whether it is there.
pub(crate) fn path_of(act: Act, path: &str) -> Option<String> {
    let mut path = path.to_owned();
    if act == Act::List && !path.ends_with('/') {
        path.push('/');
    }
    match Path::parse(&path)? {
        Path::Folder(_) if !matches!(act, Act::List | Act::Exists) => None,
        Path::File(_) | Path::Folder(_) => Some(path),
    }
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

/// The first act that `act` needs and `storage` does not name, if any.
pub(crate) fn unnamed(storage: &Storage, act: Act) -> Option<Act> {
    let named = |it: &Act| storage.actions.iter().any(|named| named == it.name());
    act.needs().iter().copied().find(|it| !named(it))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::core::files::FilePath;

    fn storage(paths: &[&str], actions: &[&str]) -> Storage {
        let owned = |items: &[&str]| items.iter().map(|it| (*it).to_owned()).collect();
        Storage {
            paths: owned(paths),
            actions: owned(actions),
        }
    }

    /// Somebody is told in words what a manifest does not allow, and never by the name
    /// that a call has for it.
    #[test]
    fn what_is_not_allowed_is_said_in_words() {
        let said: std::collections::BTreeSet<_> = Act::ALL.iter().map(|act| act.said()).collect();
        assert_eq!(said.len(), Act::ALL.len());
        for act in Act::ALL {
            // "The manifest doesn't allow reading files.", and not "read files".
            let (does, _) = act.said().split_once(' ').unwrap();
            assert!(does.ends_with("ing"), "{}", act.name());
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
    }

    /// What nothing can be done to is refused before anybody is asked, and
    /// whatever a file may be called can be asked about.
    #[test]
    fn a_run_reaches_what_a_file_may_be_called_and_nothing_else() {
        let long = |bytes: usize| {
            let mut path = "data".to_owned();
            while path.len() + 201 <= bytes {
                path += &format!("/{}", "a".repeat(200));
            }
            let left = bytes - path.len() - 1;
            path + "/" + &"b".repeat(left)
        };
        for (path, may) in [
            (long(1_023), true),
            (long(1_024), true),
            (long(1_025), false),
            (format!("data/{}", "a".repeat(240)), true),
            (format!("data/{}", "a".repeat(241)), false),
            (format!("data{}", "/n".repeat(31)), true),
            (format!("data{}", "/n".repeat(32)), false),
            ("data/👩\u{200d}🚀/❤\u{fe0f}.png".to_owned(), true),
            ("data/a\u{ad}\u{200b}\u{3164}b".to_owned(), true),
            ("data/a\u{202e}gnp.exe".to_owned(), false),
            ("data/a\u{85}b".to_owned(), false),
            ("data/a\u{2028}b".to_owned(), true),
        ] {
            let reached = path_of(Act::Read, &path);
            assert_eq!(reached.is_some(), may, "{path:?}");
            assert_eq!(FilePath::parse(&path).is_some(), may, "{path:?}");
            // A folder's has a slash more, whoever wrote that, and it counts.
            let folder = format!("{path}/");
            let may = may && folder.len() <= 1_024;
            for (act, path) in [
                (Act::List, &path),
                (Act::List, &folder),
                (Act::Exists, &folder),
            ] {
                assert_eq!(path_of(act, path).is_some(), may, "{act:?} {path:?}");
            }
        }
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
        assert_eq!(unnamed(&every, Act::Read), None);
        assert_eq!(unnamed(&every, Act::Write), Some(Act::Write));
        for act in Act::ALL {
            assert_eq!(Act::from_name(act.name()), Some(act));
        }
        assert_eq!(Act::from_name("move"), None);
    }

    /// One is told whether a file is another by now, so writing where it is not
    /// takes both. No manifest names that act itself.
    #[test]
    fn what_is_written_only_over_what_was_read_takes_reading_and_writing() {
        let of = |actions: &[&str]| unnamed(&storage(&["*"], actions), Act::Replace);
        assert_eq!(of(&["read", "write"]), None);
        assert_eq!(of(&["write", "append", "replace"]), Some(Act::Read));
        assert_eq!(of(&["read", "replace"]), Some(Act::Write));
    }
}
