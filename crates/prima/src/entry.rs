// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How an entry is named, `kind:namespace.name[:version]`, and which of
//! two versions of one is the later.

use std::cmp::Ordering;
use std::fmt;
use std::net::IpAddr;

use serde::{Deserialize, Deserializer, Serialize, Serializer};

/// What an entry is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum EntryKind {
    /// `r`: code that runs.
    Reagent,
    /// `t`: a page that is shown.
    Tincture,
    /// `s`: a pack of files that a program reads.
    Scroll,
}

impl EntryKind {
    pub const fn letter(self) -> char {
        match self {
            Self::Reagent => 'r',
            Self::Tincture => 't',
            Self::Scroll => 's',
        }
    }
}

/// An entry, at one version or at whichever is active.
#[derive(Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct EntryRef {
    pub kind: EntryKind,
    namespace: String,
    name: String,
    version: Option<String>,
}

/// Text that names no entry.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InvalidEntryRef;

impl fmt::Display for InvalidEntryRef {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("not an entry's reference")
    }
}

impl std::error::Error for InvalidEntryRef {}

/// The most bytes a reference spans.
pub const MAX_REF_BYTES: usize = 200;
/// The most characters of the canonical name of a reagent's function, such as
/// `api#fetch`, as the contract has it wherever one is named
/// (`contracts/catalog/run.yaml`).
pub const MAX_FUNCTION_CHARS: usize = 200;

/// Whether a function may be called `name`, by how long it is.
pub fn is_function_name(name: &str) -> bool {
    (1..=MAX_FUNCTION_CHARS).contains(&name.chars().count())
}

/// Lowercase letters, digits and inner hyphens.
fn is_label(text: &str) -> bool {
    !text.is_empty()
        && !text.starts_with('-')
        && !text.ends_with('-')
        && text
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}

/// A person's short name, or a name of the Internet's that they proved.
fn is_namespace(text: &str) -> bool {
    if text.contains('.') {
        return text.split('.').all(is_label) && text.parse::<IpAddr>().is_err();
    }
    is_label(text) && text.len() <= 39 && !text.contains("--")
}

/// `major.minor.patch[-pre][+build]` (Semantic Versioning 2.0.0).
fn is_version(text: &str) -> bool {
    let number = |part: &str| {
        !part.is_empty()
            && part.bytes().all(|b| b.is_ascii_digit())
            && (part == "0" || !part.starts_with('0'))
    };
    let word = |part: &str| {
        !part.is_empty() && part.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
    };
    let (rest, build) = text
        .split_once('+')
        .map_or((text, None), |(a, b)| (a, Some(b)));
    let (core, pre) = rest
        .split_once('-')
        .map_or((rest, None), |(a, b)| (a, Some(b)));
    core.split('.').count() == 3
        && core.split('.').all(number)
        && pre.is_none_or(|pre| {
            pre.split('.').all(|part| {
                word(part) && (number(part) || !part.bytes().all(|b| b.is_ascii_digit()))
            })
        })
        && build.is_none_or(|build| build.split('.').all(word))
}

/// One part of a version's numbers or of its pre-release, by Semantic
/// Versioning's order: a number is below a word, numbers go by their value
/// and words by their bytes. A number has no leading zero, so the longer
/// one is the greater: none is ever read into an integer.
fn compare_parts(a: &str, b: &str) -> Ordering {
    let is_number = |part: &str| part.bytes().all(|b| b.is_ascii_digit());
    match (is_number(a), is_number(b)) {
        (true, true) => a.len().cmp(&b.len()).then_with(|| a.cmp(b)),
        (true, false) => Ordering::Less,
        (false, true) => Ordering::Greater,
        (false, false) => a.cmp(b),
    }
}

/// A version's numbers and its pre-release, without its build: a build
/// orders nothing.
fn precedence(version: &str) -> (&str, Option<&str>) {
    let ordered = version
        .split_once('+')
        .map_or(version, |(ordered, _)| ordered);
    match ordered.split_once('-') {
        Some((core, pre)) => (core, Some(pre)),
        None => (ordered, None),
    }
}

/// Which of two versions of one entry is the later, by Semantic
/// Versioning's precedence. Text that is no version is below every
/// version, and two such texts go by their bytes: every reader of a list
/// of versions puts it in the one order.
pub fn compare_versions(a: &str, b: &str) -> Ordering {
    match (is_version(a), is_version(b)) {
        (true, false) => return Ordering::Greater,
        (false, true) => return Ordering::Less,
        (false, false) => return a.cmp(b),
        (true, true) => {}
    }
    let ((core_a, pre_a), (core_b, pre_b)) = (precedence(a), precedence(b));
    let by_parts = |a: &str, b: &str| {
        let (mut a, mut b) = (a.split('.'), b.split('.'));
        loop {
            match (a.next(), b.next()) {
                (Some(a), Some(b)) => {
                    let order = compare_parts(a, b);
                    if order.is_ne() {
                        return order;
                    }
                }
                // The one with more parts is the later.
                (Some(_), None) => return Ordering::Greater,
                (None, Some(_)) => return Ordering::Less,
                (None, None) => return Ordering::Equal,
            }
        }
    };
    by_parts(core_a, core_b).then_with(|| match (pre_a, pre_b) {
        (None, None) => Ordering::Equal,
        // A release is later than any pre-release of it.
        (None, Some(_)) => Ordering::Greater,
        (Some(_), None) => Ordering::Less,
        (Some(a), Some(b)) => by_parts(a, b),
    })
}

impl EntryRef {
    pub fn parse(text: &str) -> Result<Self, InvalidEntryRef> {
        if text.len() > MAX_REF_BYTES {
            return Err(InvalidEntryRef);
        }
        let (kind, rest) = text.split_once(':').ok_or(InvalidEntryRef)?;
        let kind = match kind {
            "r" => EntryKind::Reagent,
            "t" => EntryKind::Tincture,
            "s" => EntryKind::Scroll,
            _ => return Err(InvalidEntryRef),
        };
        let (path, version) = match rest.split_once(':') {
            Some((path, version)) => (path, Some(version)),
            None => (rest, None),
        };
        let (namespace, name) = path.rsplit_once('.').ok_or(InvalidEntryRef)?;
        if !is_namespace(namespace) || !is_label(name) || !version.is_none_or(is_version) {
            return Err(InvalidEntryRef);
        }
        Ok(Self {
            kind,
            namespace: namespace.to_owned(),
            name: name.to_owned(),
            version: version.map(str::to_owned),
        })
    }

    pub fn namespace(&self) -> &str {
        &self.namespace
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    pub fn version(&self) -> Option<&str> {
        self.version.as_deref()
    }

    /// The same entry, at whichever version is active.
    pub fn unversioned(&self) -> Self {
        Self {
            version: None,
            ..self.clone()
        }
    }
}

impl fmt::Display for EntryRef {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}:{}.{}", self.kind.letter(), self.namespace, self.name)?;
        match &self.version {
            Some(version) => write!(f, ":{version}"),
            None => Ok(()),
        }
    }
}

impl fmt::Debug for EntryRef {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, f)
    }
}

impl Serialize for EntryRef {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.collect_str(self)
    }
}

impl<'de> Deserialize<'de> for EntryRef {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let text = String::deserialize(deserializer)?;
        Self::parse(&text).map_err(serde::de::Error::custom)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testkit::{text, vectors};

    #[test]
    fn entry_refs() {
        let vectors = vectors("entry_refs");
        vectors.assert_sections(
            &["cases", "version_ordering"],
            // What the two sections say of themselves, and a page's public
            // address.
            &[
                "version_ordering_comment",
                "tincture_urls_comment",
                "tincture_urls",
            ],
        );
        for case in vectors.cases("cases") {
            let spelled = text(&case["ref"]);
            let read = EntryRef::parse(spelled);
            assert_eq!(read.is_ok(), case["valid"] == true, "{case}");
            let Ok(read) = read else { continue };
            assert_eq!(read.to_string(), spelled);
            assert_eq!(read.kind.letter().to_string(), text(&case["kind"]));
            assert_eq!(read.namespace(), text(&case["namespace"]));
            assert_eq!(read.name(), text(&case["name"]));
            assert_eq!(read.version(), case["version"].as_str());
            assert_eq!(read.unversioned().version(), None);
        }
    }

    #[test]
    fn entry_refs_version_ordering() {
        for case in vectors("entry_refs").cases("version_ordering") {
            let (a, b) = (text(&case["a"]), text(&case["b"]));
            let expected = match text(&case["expect"]) {
                "gt" => Ordering::Greater,
                "lt" => Ordering::Less,
                "eq" => Ordering::Equal,
                other => panic!("no order: {other}"),
            };
            assert_eq!(compare_versions(a, b), expected, "{a} and {b}");
            assert_eq!(compare_versions(b, a), expected.reverse(), "{b} and {a}");
        }
    }

    #[test]
    fn versions_go_by_semantic_versionings_precedence() {
        // Semantic Versioning 2.0.0 §11.4's own list, the earliest first,
        // and numbers no integer holds.
        let ascending = [
            "1.0.0-alpha",
            "1.0.0-alpha.1",
            "1.0.0-alpha.beta",
            "1.0.0-beta",
            "1.0.0-beta.2",
            "1.0.0-beta.11",
            "1.0.0-rc.1",
            "1.0.0",
            "1.0.9",
            "1.0.10",
            "1.2.0",
            "1.10.0",
            "2.0.0",
            "99999999999999999999999999999999999999.0.0",
            "100000000000000000000000000000000000000.0.0",
        ];
        for (at, earlier) in ascending.iter().enumerate() {
            assert_eq!(compare_versions(earlier, earlier), Ordering::Equal);
            for later in &ascending[at + 1..] {
                assert_eq!(
                    compare_versions(earlier, later),
                    Ordering::Less,
                    "{earlier} {later}"
                );
                assert_eq!(
                    compare_versions(later, earlier),
                    Ordering::Greater,
                    "{later} {earlier}"
                );
            }
        }
        assert_eq!(
            compare_versions("1.0.0-rc.1+a", "1.0.0-rc.1+b"),
            Ordering::Equal
        );
    }
}
