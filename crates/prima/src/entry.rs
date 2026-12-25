// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How an entry is named: `kind:namespace.name[:version]`.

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
}

impl EntryKind {
    pub const fn letter(self) -> char {
        match self {
            Self::Reagent => 'r',
            Self::Tincture => 't',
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

impl EntryRef {
    pub fn parse(text: &str) -> Result<Self, InvalidEntryRef> {
        if text.len() > MAX_REF_BYTES {
            return Err(InvalidEntryRef);
        }
        let (kind, rest) = text.split_once(':').ok_or(InvalidEntryRef)?;
        let kind = match kind {
            "r" => EntryKind::Reagent,
            "t" => EntryKind::Tincture,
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
            &["cases"],
            // A published version's order, and a page's public address.
            &[
                "version_ordering_comment",
                "version_ordering",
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
}
