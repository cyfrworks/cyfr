// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The versions a home holds and which of them each athanor runs, as their
//! rows say.
//!
//! A version is one row of the home, the same bytes for whoever holds it,
//! and an athanor holds one by a row of its own. Every read finds a
//! version through the rows of the athanor it was handed, but for a frame's
//! files, which its frame's own row names.

use std::collections::BTreeMap;

use arca::{HomeRead, Record, Row, ScopedRead, ScopedTx, StoreError, Value};
use prima::digest::Digest;
use prima::{Class, EntryRef, FrameId, Reason, Refusal};
use sanctum::CallKey;

use crate::manifest::Manifest;
use crate::tables::{
    ACTIVE, CompendiumTables, FILE, HELD, HOLD, HOLDS, OPENED, OPENED_BY, REAGENTS, RUNS, STORE,
    STORE_FILE, VERSION,
};

pub(crate) const NOT_FOUND: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("entry_not_found"),
    "There is no such entry here.",
);
const CHANGED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("version_immutable"),
    "This version is already stored, and it is not this one.",
);

/// One file of a tincture.
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct Stored {
    pub(crate) content_type: &'static str,
    pub(crate) bytes: Vec<u8>,
}

/// One version as it is read off a release's folder, stored nowhere yet.
pub(crate) struct Version {
    pub(crate) manifest: Manifest,
    /// Of the reagent's bytes, or of a tincture's files by their paths.
    pub(crate) artifact: Digest,
    /// A reagent's component.
    pub(crate) reagent: Option<Vec<u8>>,
    /// A tincture's files, by their path below its root.
    pub(crate) files: BTreeMap<String, Stored>,
}

/// One version an athanor holds, as its rows say.
pub(crate) struct Held {
    pub(crate) manifest: Manifest,
    pub(crate) artifact: Digest,
    /// How many bytes its reagent is, or none for a tincture.
    pub(crate) size: u64,
}

/// A row as it was written.
struct HeldRow {
    entry: String,
    manifest: String,
    artifact: String,
    size: i64,
}

impl Record for HeldRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            entry: row.text("entry")?.to_owned(),
            manifest: row.text("manifest")?.to_owned(),
            artifact: row.text("artifact_digest")?.to_owned(),
            size: row.integer("size")?,
        })
    }
}

/// What a version's row says it is.
struct Digests {
    manifest: String,
    artifact: String,
}

impl Record for Digests {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            manifest: row.text("manifest_digest")?.to_owned(),
            artifact: row.text("artifact_digest")?.to_owned(),
        })
    }
}

struct Count(i64);

impl Record for Count {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        row.integer("n").map(Self)
    }
}

struct Bytes(Vec<u8>);

impl Record for Bytes {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        match row.get("reagent")? {
            Value::Blob(bytes) => Ok(Self(bytes.to_vec())),
            _ => Err(StoreError::Internal),
        }
    }
}

struct FileRow {
    content_type: String,
    bytes: Vec<u8>,
}

impl Record for FileRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let Value::Blob(bytes) = row.get("bytes")? else {
            return Err(StoreError::Internal);
        };
        Ok(Self {
            content_type: row.text("content_type")?.to_owned(),
            bytes: bytes.to_vec(),
        })
    }
}

struct Frame(String);

impl Record for Frame {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        row.text("frame_id").map(|frame| Self(frame.to_owned()))
    }
}

/// A row that does not read as what was written there.
const CORRUPT: StoreError = StoreError::Corrupt {
    statement: "compendium_versions",
};

/// The version `entry` names in `rows`: the one named, or the active one.
pub(crate) fn find(rows: &impl ScopedRead, entry: &EntryRef) -> Result<Option<Held>, Refusal> {
    let named = entry.to_string();
    let row: Option<HeldRow> = match entry.version() {
        Some(_) => rows.one(HELD, [("entry", Value::Text(&named))])?,
        None => rows.one(ACTIVE, [("name", Value::Text(&named))])?,
    };
    let Some(row) = row else {
        return Ok(None);
    };
    let stored_as = EntryRef::parse(&row.entry).map_err(|_| CORRUPT)?;
    // What was stored was read whole once, and reads so again.
    let manifest = Manifest::read(&stored_as, row.manifest.as_bytes()).map_err(|_| CORRUPT)?;
    Ok(Some(Held {
        manifest,
        artifact: Digest::parse(&row.artifact).map_err(|_| CORRUPT)?,
        size: u64::try_from(row.size).map_err(|_| CORRUPT)?,
    }))
}

/// The reagent bytes `rows` hold under `digest`.
pub(crate) fn reagent(rows: &impl ScopedRead, digest: Digest) -> Result<Option<Vec<u8>>, Refusal> {
    let digest = digest.to_string();
    let found: Vec<Bytes> = rows.many(REAGENTS, [("artifact_digest", Value::Text(&digest))])?;
    Ok(found.into_iter().next().map(|bytes| bytes.0))
}

/// Stores each of `versions` in the athanor of `rows`, and makes it the one
/// that runs there where the athanor runs none of that entry: a version it
/// already runs stays the one it runs. Two of `versions` that are one
/// version with other bytes, or one stored before with other bytes in
/// whichever athanor, refuse them all.
///
/// Every row is written in the transaction `rows` is of, so a fill that is
/// refused, or whose transaction does not commit, leaves none.
pub(crate) fn fill(rows: &impl ScopedTx, versions: &[&Version]) -> Result<(), Refusal> {
    let mut batch: BTreeMap<String, &Version> = BTreeMap::new();
    for version in versions {
        let entry = version.manifest.entry.to_string();
        let same = |digests: (String, String)| {
            digests
                == (
                    version.manifest.digest.to_string(),
                    version.artifact.to_string(),
                )
        };
        let before = batch.insert(entry.clone(), version).map(|before| {
            let (manifest, artifact) = (before.manifest.digest, before.artifact);
            (manifest.to_string(), artifact.to_string())
        });
        let stored: Option<Digests> = rows.one(VERSION, [("entry", Value::Text(&entry))])?;
        let stored = stored.map(|stored| (stored.manifest, stored.artifact));
        if before.is_some_and(|before| !same(before)) || stored.is_some_and(|stored| !same(stored))
        {
            return Err(CHANGED);
        }
    }
    for (entry, version) in batch {
        let at = [("entry", Value::Text(&entry))];
        let stored: Option<Digests> = rows.one(VERSION, at)?;
        if stored.is_none() {
            store(rows, &entry, version)?;
        }
        let held: Option<Count> = rows.one(HOLDS, at)?;
        if held.is_some_and(|held| held.0 > 0) {
            continue;
        }
        let name = version.manifest.entry.unversioned().to_string();
        let runs: Option<Count> = rows.one(RUNS, [("name", Value::Text(&name))])?;
        let active = i64::from(!runs.is_some_and(|runs| runs.0 > 0));
        rows.run(
            HOLD,
            [
                ("entry", Value::Text(&entry)),
                ("name", Value::Text(&name)),
                ("active", Value::Integer(active)),
            ],
        )?;
    }
    Ok(())
}

fn store(rows: &impl ScopedTx, entry: &str, version: &Version) -> Result<(), Refusal> {
    let (manifest, artifact) = (
        version.manifest.digest.to_string(),
        version.artifact.to_string(),
    );
    let reagent = version.reagent.as_deref().map_or(Value::Null, Value::Blob);
    rows.run(
        STORE,
        [
            ("entry", Value::Text(entry)),
            ("manifest", Value::Text(&version.manifest.canonical)),
            ("manifest_digest", Value::Text(&manifest)),
            ("artifact_digest", Value::Text(&artifact)),
            ("reagent", reagent),
        ],
    )?;
    for (path, file) in &version.files {
        rows.run(
            STORE_FILE,
            [
                ("entry", Value::Text(entry)),
                ("path", Value::Text(path)),
                ("content_type", Value::Text(file.content_type)),
                ("bytes", Value::Blob(&file.bytes)),
            ],
        )?;
    }
    Ok(())
}

/// The file at `path` of the version a frame was opened of, whoever's
/// athanor it is in: a version is the same bytes in each. None when the
/// home holds no such version under that manifest, or it has no such file.
pub(crate) fn file(
    home: &HomeRead<'_, '_, CompendiumTables>,
    entry: &EntryRef,
    manifest: Digest,
    path: &str,
) -> Result<Option<(Manifest, String, Vec<u8>)>, Refusal> {
    let named = entry.to_string();
    let at = [("entry", Value::Text(&named))];
    let version: Option<VersionRow> = home.one(VERSION, at)?;
    let Some(version) = version.filter(|version| version.digest == manifest.to_string()) else {
        return Ok(None);
    };
    let read = Manifest::read(entry, version.manifest.as_bytes()).map_err(|_| CORRUPT)?;
    let file: Option<FileRow> = home.one(FILE, [at[0], ("path", Value::Text(path))])?;
    Ok(file.map(|file| (read, file.content_type, file.bytes)))
}

struct VersionRow {
    manifest: String,
    digest: String,
}

impl Record for VersionRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            manifest: row.text("manifest")?.to_owned(),
            digest: row.text("manifest_digest")?.to_owned(),
        })
    }
}

/// Writes down the frame a keyed call opened.
pub(crate) fn opened(
    rows: &impl ScopedTx,
    key: &CallKey,
    entry: &EntryRef,
    frame: FrameId,
) -> Result<(), Refusal> {
    let (entry, frame) = (entry.to_string(), frame.to_string());
    rows.run(
        OPENED,
        [
            ("call_key", Value::Text(key.key())),
            ("entry", Value::Text(&entry)),
            ("frame_id", Value::Text(&frame)),
        ],
    )?;
    Ok(())
}

/// The frame the call under `key` opened of `entry`.
pub(crate) fn opened_by(
    rows: &impl ScopedRead,
    key: &CallKey,
    entry: &EntryRef,
) -> Result<Option<FrameId>, Refusal> {
    let entry = entry.to_string();
    let at = [
        ("call_key", Value::Text(key.key())),
        ("entry", Value::Text(&entry)),
    ];
    let frame: Option<Frame> = rows.one(OPENED_BY, at)?;
    let frame = frame.map(|frame| FrameId::parse(&frame.0).map_err(|_| CORRUPT));
    Ok(frame.transpose()?)
}

#[cfg(test)]
mod tests {
    use std::path::Path;

    use arca::Lane;
    use arca::testkit::{clock, opening_with_domains};
    use prima::AthanorId;

    use super::*;
    use crate::entries::Shelf;
    use crate::seed::Seed;

    const WEATHER: &str = "t:local.weather-lookup:0.5.0";

    #[tokio::test]
    async fn a_frame_is_served_the_files_of_its_version_and_nothing_else() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../seed");
        let entry = EntryRef::parse(WEATHER).unwrap();
        let seed = Seed {
            shelf: &Shelf::Stored,
        };
        let shipped = seed.read(&root, &entry).unwrap();
        let manifest = shipped.manifest();
        let store = opening_with_domains(&clock(), &[sanctum::DOMAIN, crate::DOMAIN]).store;
        let filled = store.write(Lane::Normal, move |tx| {
            let grant = arca::testkit::athanor(tx, AthanorId::mint(1, [1; 10]));
            let seed = Seed {
                shelf: &Shelf::Stored,
            };
            seed.fill(&tx.athanor(&grant), &[shipped]).map(drop)
        });
        filled.await.unwrap();

        let shipped_file = move |path: &str| {
            std::fs::read(root.join("entries/local/t/weather-lookup/0.5.0").join(path)).unwrap()
        };
        let served = store.read(move |tx| {
            // By the frame's row alone: its version and that version's
            // manifest, and no athanor's rows.
            let home = tx.home::<CompendiumTables>();
            for (path, content_type) in [
                ("index.html", "text/html; charset=utf-8"),
                ("app.js", "text/javascript; charset=utf-8"),
                ("style.css", "text/css; charset=utf-8"),
            ] {
                let (read, stored_as, bytes) = file(&home, &entry, manifest, path)?.unwrap();
                assert_eq!(stored_as, content_type);
                assert_eq!(bytes, shipped_file(path));
                assert_eq!(read.frame_policy().unwrap().sandbox(), "allow-scripts");
            }
            // Its manifest is no page, and no path leaves its root.
            for path in [
                "cyfr-manifest.json",
                "../../r/http/2.0.4/reagent.wasm",
                "",
                "/index.html",
            ] {
                assert!(file(&home, &entry, manifest, path)?.is_none(), "{path}");
            }
            // A frame of another version, or of another manifest of this
            // one, is served nothing.
            let other = Digest::of(b"another manifest");
            assert!(file(&home, &entry, other, "index.html")?.is_none());
            let unversioned = entry.unversioned();
            assert!(file(&home, &unversioned, manifest, "index.html")?.is_none());
            Ok::<_, Refusal>(())
        });
        served.await.unwrap();
    }
}
