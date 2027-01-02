// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One version of an entry, checked whole and stored nowhere yet.
//!
//! Every version comes through here, whoever it is from: what shipped, what
//! was pulled and what was built at home are all a stranger's bytes.

use std::cmp::Ordering;
use std::collections::BTreeSet;

use prima::digest::Digest;
use prima::entry::EntryKind;
use prima::json::{self, Value};
use prima::{Class, EntryRef, Reason, Refusal, RunId};
use serde::{Deserialize, Serialize};

use crate::bundle::{self, Bounds, Files};
use crate::component;
use crate::manifest::{MANIFEST, Manifest, is_page_path};
use crate::scroll::{self, ScrollFile};

/// The kinds of file a tincture's version holds, by their extensions. A
/// manifest adds nothing to them.
const PAGE_FILES: [&str; 14] = [
    "css", "gif", "html", "ico", "jpeg", "jpg", "js", "json", "mjs", "png", "svg", "webp", "woff",
    "woff2",
];

/// The most a tincture's files come to.
pub(crate) const TINCTURE_BOUNDS: Bounds = Bounds {
    files: 256,
    file_bytes: 8 * 1024 * 1024,
    bytes: 32 * 1024 * 1024,
};

const NO_PAGE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("tincture_invalid"),
    "The tincture is missing the page it opens with.",
);
const NOT_ITS_KIND: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("entry_kind_wrong"),
    "The entry's files don't match its kind.",
);

/// What an entry is made of, before anyone looked at it.
pub(crate) enum Content {
    Reagent { component: Vec<u8>, wit: Files },
    Tincture(Files),
    Scroll(Files),
}

/// A version that was checked.
#[derive(Clone)]
pub(crate) struct Version {
    pub(crate) manifest: Manifest,
    /// A reagent's component, or a tincture's or a scroll's files as one
    /// bundle.
    pub(crate) artifact: Vec<u8>,
    pub(crate) digest: Digest,
    /// A reagent's WIT, by path, and its functions document.
    pub(crate) wit: Option<Files>,
    /// Of the WIT as a row keeps it: what a reagent says of itself is as much
    /// of the version as what it does.
    pub(crate) wit_digest: Option<Digest>,
    pub(crate) functions: Option<Value>,
    /// How many reagents are built into it.
    pub(crate) libraries: u64,
    /// A scroll's files, as its row has them.
    pub(crate) scroll: Option<Vec<ScrollFile>>,
}

impl Version {
    pub(crate) fn of(manifest: Manifest, content: Content) -> Result<Self, Refusal> {
        let mut libraries = 0;
        let (artifact, wit, functions, scroll) = match (manifest.entry.kind, content) {
            (EntryKind::Reagent, Content::Reagent { component, wit }) => {
                let functions = component::read(&component, &wit)?;
                libraries = component::libraries(&component)?;
                (component, Some(wit), Some(functions), None)
            }
            (EntryKind::Tincture, Content::Tincture(files)) => {
                let files = page_files(files);
                TINCTURE_BOUNDS.hold(&files)?;
                let page = manifest.page.as_ref().map(|page| page.entry.as_str());
                if !page.is_some_and(|page| files.contains_key(page)) {
                    return Err(NO_PAGE);
                }
                (bundle::write(&files), None, None, None)
            }
            (EntryKind::Scroll, Content::Scroll(mut files)) => {
                files.remove(MANIFEST);
                scroll::check(&files)?;
                let listed = scroll::listed(&files);
                (bundle::write(&files), None, None, Some(listed))
            }
            _ => return Err(NOT_ITS_KIND),
        };
        Ok(Self {
            digest: Digest::of(&artifact),
            manifest,
            artifact,
            wit_digest: wit.as_ref().map(wit_digest),
            wit,
            functions,
            libraries,
            scroll,
        })
    }
}

/// Whether the file at `path` is one of a tincture's.
pub(crate) fn is_page_file(path: &str) -> bool {
    let extension = path.rsplit_once('.').map(|(_, extension)| extension);
    is_page_path(path) && extension.is_some_and(|it| PAGE_FILES.contains(&it))
}

/// Those of `files` a tincture's version holds: its manifest is none of
/// them.
pub(crate) fn page_files(files: Files) -> Files {
    files
        .into_iter()
        .filter(|(path, _)| path != MANIFEST && is_page_file(path))
        .collect()
}

/// `files` as the text a row keeps. They are text: whatever is not was
/// refused when they were read.
pub(crate) fn wit_text(files: &Files) -> String {
    let member = |(path, bytes): (&String, &Vec<u8>)| {
        (
            path.clone(),
            Value::Text(String::from_utf8_lossy(bytes).into_owned()),
        )
    };
    json::write(&Value::Object(files.iter().map(member).collect()))
}

/// Of the text a row keeps of `files`.
pub(crate) fn wit_digest(files: &Files) -> Digest {
    Digest::of(wit_text(files).as_bytes())
}

/// The files such a text has, or none when it is not one.
pub(crate) fn wit_files(text: &str) -> Option<Files> {
    let read = json::read(text.as_bytes()).ok()?;
    let file =
        |(path, text): (&str, &Value)| Some((path.to_owned(), text.as_text()?.as_bytes().to_vec()));
    read.as_object()?.iter().map(file).collect()
}

/// Where a version came from.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "origin", rename_all = "snake_case", deny_unknown_fields)]
pub enum Provenance {
    /// The release ships it.
    Seed {},
    /// It was built in this athanor.
    Built {
        build: RunId,
        source_revision: u64,
        toolchain: String,
        /// Of the toolchain that made it, where the builder has one.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        toolchain_digest: Option<Digest>,
        /// What was built into it.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        libraries: Vec<Embedded>,
        /// Whose code those brought.
        #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
        others: BTreeSet<Maker>,
    },
    /// It came from a registry.
    Pulled {
        registry: String,
        repository: String,
        /// Of its image manifest.
        digest: Digest,
        /// The signature it was let in by, where its namespace has a signer.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        signature: Option<String>,
        /// Of that signer's key.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        signer: Option<Digest>,
    },
    /// It is another version under a name of its person's own.
    Forked {
        from: EntryRef,
        manifest: Digest,
        /// Whose code that is.
        #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
        others: BTreeSet<Maker>,
    },
}

/// Whoever made what neither ships with CYFR nor was made in this athanor: whoever
/// holds the key that a namespace at a registry was held to, or that registry alone.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Maker {
    pub registry: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub signer: Option<Digest>,
}

/// Some of them are always named in one order.
impl Ord for Maker {
    fn cmp(&self, other: &Self) -> Ordering {
        let of = |it: &Self| (it.registry.clone(), it.signer.map(|key| *key.as_bytes()));
        of(self).cmp(&of(other))
    }
}

impl PartialOrd for Maker {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl std::fmt::Display for Maker {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let registry = &self.registry;
        match &self.signer {
            None => write!(f, "{registry}, signature not checked"),
            Some(key) => write!(f, "{registry}, signed by the key {}", &key.hex()[..16]),
        }
    }
}

/// A reagent built into another.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Embedded {
    /// At its version.
    pub entry: EntryRef,
    pub digest: Digest,
}

impl Provenance {
    pub(crate) const fn origin(&self) -> Origin {
        match self {
            Self::Seed {} => Origin::Seed,
            Self::Built { .. } => Origin::Built,
            Self::Pulled { .. } => Origin::Pulled,
            Self::Forked { .. } => Origin::Forked,
        }
    }

    /// Whoever else's code is in a version that is from here: of one from a registry
    /// its maker, and of one that was made in this athanor whoever made what was built
    /// into it or what it was forked from.
    pub(crate) fn others(&self) -> BTreeSet<Maker> {
        match self {
            Self::Seed {} => BTreeSet::new(),
            Self::Built { others, .. } | Self::Forked { others, .. } => others.clone(),
            Self::Pulled {
                registry, signer, ..
            } => BTreeSet::from([Maker {
                registry: registry.clone(),
                signer: *signer,
            }]),
        }
    }

    /// Which tool a version of `entry` that is from here is, by which what its
    /// person always allows it is known. Every version of the entry that is
    /// from the same hands is that tool: a release's, those made in this
    /// athanor, or those of one registry that are signed by the same key, or by
    /// none. One that was made here with the code of others is from their hands too.
    /// A version from any other hands is another tool of the same name.
    pub(crate) fn tool(&self, entry: &EntryRef) -> Digest {
        let mut from = match self {
            Self::Seed {} => vec!["release".to_owned()],
            Self::Built { .. } | Self::Forked { .. } => vec!["athanor".to_owned()],
            Self::Pulled { .. } => Vec::new(),
        };
        for Maker { registry, signer } in self.others() {
            from.extend(["registry".to_owned(), registry]);
            from.extend(signer.iter().map(ToString::to_string));
        }
        let named = (entry.unversioned().to_string(), from);
        let named = serde_json::json!(named).to_string();
        Digest::of(named.as_bytes())
    }

    /// The same hands, as a person reads them.
    pub(crate) fn maker(&self) -> String {
        match self {
            Self::Seed {} => "CYFR's own release".to_owned(),
            Self::Built { others, .. } | Self::Forked { others, .. } => {
                let others: Vec<_> = others.iter().map(Maker::to_string).collect();
                let with = match others.is_empty() {
                    true => String::new(),
                    false => format!(", with code from {}", others.join("; and from ")),
                };
                format!("This CYFR: you or your Aqua made it{with}")
            }
            Self::Pulled {
                registry,
                digest,
                signer,
                ..
            } => match signer {
                // It was let in before anybody wrote down by which.
                Some(key) if key == digest => format!("{registry}, signed by an unknown key"),
                _ => Maker {
                    registry: registry.clone(),
                    signer: *signer,
                }
                .to_string(),
            },
        }
    }

    /// Of a version that came from a registry: the digest of its image
    /// manifest, and whether it was let in by a signature.
    pub(crate) const fn pulled(&self) -> Option<(Digest, bool)> {
        match self {
            Self::Pulled {
                digest, signature, ..
            } => Some((*digest, signature.is_some())),
            Self::Seed {} | Self::Built { .. } | Self::Forked { .. } => None,
        }
    }
}

/// How an entry or a version of one first got here.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Origin {
    Seed,
    Built,
    Pulled,
    Forked,
}

impl Origin {
    pub(crate) const fn word(self) -> &'static str {
        match self {
            Self::Seed => "seed",
            Self::Built => "built",
            Self::Pulled => "pulled",
            Self::Forked => "forked",
        }
    }

    pub(crate) fn of(word: &str) -> Option<Self> {
        [Self::Seed, Self::Built, Self::Pulled, Self::Forked]
            .into_iter()
            .find(|origin| origin.word() == word)
    }
}

/// One version of an entry: a reference that names one.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct VersionId(EntryRef);

impl VersionId {
    /// The version `entry` names, or none for one at whichever is active.
    pub fn of(entry: &EntryRef) -> Option<Self> {
        entry.version().is_some().then(|| Self(entry.clone()))
    }

    pub fn entry(&self) -> &EntryRef {
        &self.0
    }

    pub fn version(&self) -> &str {
        self.0.version().unwrap_or_default()
    }
}

impl std::fmt::Display for VersionId {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.0.fmt(f)
    }
}

impl Serialize for VersionId {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        self.0.serialize(serializer)
    }
}

impl<'de> Deserialize<'de> for VersionId {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let entry = EntryRef::deserialize(deserializer)?;
        Self::of(&entry).ok_or_else(|| serde::de::Error::custom("not at a version"))
    }
}

#[cfg(test)]
mod tests {
    use std::collections::HashSet;

    use super::*;

    #[test]
    fn a_tincture_holds_the_files_of_its_page_and_nothing_else() {
        let entry = EntryRef::parse("t:local.a:1.0.0").unwrap();
        let text = br#"{"name":"a","publisher":"local","version":"1.0.0","tincture":{"entry":"index.html"}}"#;
        let manifest = Manifest::read(&entry, text).unwrap();
        let files = |paths: &[&str]| {
            let file = |path: &&str| ((*path).to_owned(), b"x".to_vec());
            Content::Tincture(paths.iter().map(file).collect())
        };
        let version = Version::of(
            manifest.clone(),
            files(&["index.html", "app.js", "src/app.tsx", MANIFEST, ".env"]),
        );
        let version = version.unwrap();
        let kept = bundle::read(&version.artifact, TINCTURE_BOUNDS).unwrap();
        assert_eq!(kept.keys().collect::<Vec<_>>(), ["app.js", "index.html"]);
        assert_eq!(version.digest, Digest::of(&version.artifact));
        let refused = Version::of(manifest.clone(), files(&["app.js"])).map(drop);
        assert_eq!(refused.unwrap_err(), NO_PAGE);
        let reagent = Content::Reagent {
            component: Vec::new(),
            wit: Files::new(),
        };
        assert_eq!(
            Version::of(manifest, reagent).map(drop).unwrap_err(),
            NOT_ITS_KIND
        );
    }

    #[test]
    fn a_scroll_holds_every_file_of_its_pack_but_its_manifest() {
        let entry = EntryRef::parse("s:local.a:1.0.0").unwrap();
        let text = br#"{"name":"a","publisher":"local","version":"1.0.0","scroll":{}}"#;
        let manifest = Manifest::read(&entry, text).unwrap();
        let files = |paths: &[&str]| -> Files {
            let file = |path: &&str| ((*path).to_owned(), b"#!x".to_vec());
            paths.iter().map(file).collect()
        };
        let paths = ["SKILL.md", ".env", "a/cyfr-manifest.json", "a/b.xyz"];
        let of = |files| Version::of(manifest.clone(), Content::Scroll(files));
        let version = of(files(&[&paths[..], &[MANIFEST]].concat())).unwrap();
        let kept = bundle::read(&version.artifact, scroll::SCROLL_BOUNDS).unwrap();
        assert_eq!(kept, files(&paths));
        assert_eq!(version.scroll.as_deref(), Some(&*scroll::listed(&kept)));
        assert_eq!(version.digest, Digest::of(&version.artifact));
        // The same files are the same bytes, whoever wrote their archive.
        assert_eq!(of(kept).unwrap().artifact, version.artifact);
        let refused = of(files(&["a.md"])).map(drop).unwrap_err();
        assert_eq!(refused.reason.as_str(), "scroll_empty");
        // No other's files are one's.
        let others = Version::of(manifest.clone(), Content::Tincture(files(&paths)));
        assert_eq!(others.map(drop).unwrap_err(), NOT_ITS_KIND);
    }

    #[test]
    fn a_tool_is_every_version_of_one_entry_from_the_same_hands() {
        let at = |text: &str| EntryRef::parse(text).unwrap();
        let (one, next) = (at("r:alice.a:1.0.0"), at("r:alice.a:2.0.0"));
        let release = |digest: &[u8], registry: &str, key: Option<&[u8]>| Provenance::Pulled {
            registry: registry.to_owned(),
            repository: "alice/r/a".to_owned(),
            digest: Digest::of(digest),
            signature: key.map(|_| "a bundle".to_owned()),
            signer: key.map(Digest::of),
        };
        let built = |run: u8, others: &BTreeSet<Maker>| Provenance::Built {
            build: RunId::mint(1, [run; 10]),
            source_revision: u64::from(run),
            toolchain: "rust".to_owned(),
            toolchain_digest: None,
            libraries: Vec::new(),
            others: others.clone(),
        };
        let forked = Provenance::Forked {
            from: at("r:bob.a:1.0.0"),
            manifest: Digest::of(b"bob's"),
            others: BTreeSet::new(),
        };
        let here = "https://registry.example";
        // What was made here with the code of others is theirs too, in whichever way it
        // came to be in it.
        let none = BTreeSet::new();
        let [open, held] = [None, Some(&b"k"[..])].map(|key| release(b"1", here, key).others());
        let both: BTreeSet<_> = open.union(&held).cloned().collect();
        let with = |others: &BTreeSet<Maker>| Provenance::Forked {
            from: at("r:bob.a:1.0.0"),
            manifest: Digest::of(b"bob's"),
            others: others.clone(),
        };
        // From each of these hands, two versions that are one tool.
        let hands = [
            [Provenance::Seed {}, Provenance::Seed {}],
            [forked, built(2, &none)],
            [with(&open), built(2, &open)],
            [with(&held), built(3, &held)],
            [with(&both), built(4, &both)],
            [release(b"1", here, None), release(b"2", here, None)],
            [
                release(b"1", here, Some(b"k")),
                release(b"2", here, Some(b"k")),
            ],
            [
                release(b"1", here, Some(b"l")),
                release(b"2", here, Some(b"l")),
            ],
            [
                release(b"1", "https://other.example", Some(b"k")),
                release(b"2", "https://other.example", Some(b"k")),
            ],
        ];
        let mut tools = HashSet::new();
        for [first, second] in &hands {
            let tool = first.tool(&one);
            assert_eq!(second.tool(&next), tool, "{first:?} and {second:?}");
            // Another entry of the same hands is another tool.
            tools.extend([tool, first.tool(&at("r:alice.b:1.0.0"))]);
        }
        assert_eq!(tools.len(), 2 * hands.len(), "no two hands make one tool");
        // Nor do two read alike.
        let makers: HashSet<_> = hands.iter().map(|[it, _]| it.maker()).collect();
        assert_eq!(makers.len(), hands.len(), "{makers:?}");
        let unknown = Provenance::Pulled {
            registry: here.to_owned(),
            repository: "alice/r/a".to_owned(),
            digest: Digest::of(b"1"),
            signature: Some("a bundle".to_owned()),
            signer: Some(Digest::of(b"1")),
        };
        let said = "https://registry.example, signed by an unknown key";
        assert_eq!(unknown.maker(), said);
        let said = "This CYFR: you or your Aqua made it, with code from https://registry.example, \
                    signature not checked";
        assert_eq!(with(&open).maker(), said);
        assert_eq!(built(1, &both).others(), both);
        assert_eq!(Provenance::Seed {}.others(), none);
    }

    #[test]
    fn where_a_version_came_from_is_read_back() {
        let digest = Digest::of(b"it");
        let entry = EntryRef::parse("r:alice.a:1.0.0").unwrap();
        for provenance in [
            Provenance::Seed {},
            Provenance::Built {
                build: RunId::mint(1, [1; 10]),
                source_revision: 3,
                toolchain: "rust".to_owned(),
                toolchain_digest: Some(digest),
                libraries: vec![Embedded {
                    entry: entry.clone(),
                    digest,
                }],
                others: BTreeSet::from([Maker {
                    registry: "https://registry.example".to_owned(),
                    signer: Some(digest),
                }]),
            },
            Provenance::Pulled {
                registry: "https://registry.example".to_owned(),
                repository: "alice/r/a".to_owned(),
                digest,
                signature: Some("a bundle".to_owned()),
                signer: Some(digest),
            },
            Provenance::Forked {
                from: entry,
                manifest: digest,
                others: BTreeSet::new(),
            },
        ] {
            let text = serde_json::to_string(&provenance).unwrap();
            assert_eq!(
                serde_json::from_str::<Provenance>(&text).unwrap(),
                provenance
            );
            assert_eq!(
                Origin::of(provenance.origin().word()),
                Some(provenance.origin())
            );
        }
        let unversioned = EntryRef::parse("r:alice.a").unwrap();
        assert_eq!(VersionId::of(&unversioned), None);
        assert!(serde_json::from_str::<VersionId>("\"r:alice.a\"").is_err());
    }
}
