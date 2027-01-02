// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The entries an athanor holds, their versions and which one runs, as its
//! rows say.

use std::collections::BTreeSet;

use arca::{
    AthanorTx, BlobRef, HolderId, HomeTx, Record, Row, RowQuota, ScopedRead, ScopedTx,
    StorageAllowance, StoreError, Value,
};
use prima::digest::Digest;
use prima::entry::compare_versions;
use prima::json;
use prima::{Class, EntryRef, Reason, Refusal, Revision, ScopeSet};
use sanctum::cards::{Code, ToolVersion};

use crate::Put;
use crate::activation::{Active, Follows};
use crate::events::{ENTRY_ACTIVATED, ENTRY_DEACTIVATED, EntryActivated, EntryDeactivated, owe};
use crate::keep::Keep;
use crate::manifest::Manifest;
use crate::scroll::{self, ScrollFile};
use crate::tables::{
    ACTIVATION, ACTIVE_VERSION, ADD_ACTIVATION, ADD_CHANGES, ADD_CHOSEN, ADD_ENTRY, ADD_SEEDED,
    ADD_SHIPPED, ADD_VERSION, CompendiumTables, DIGESTS, DROP_ACTIVATION, DROP_CHANGES,
    DROP_CHOSEN_VERSION, ENTRIES, ENTRY, MANIFESTS, SEEDED, SET_ACTIVATION, SET_ASIDE, SET_CHANGES,
    SETS_ASIDE, SHIPPED, TOUCH_ENTRY, VERSION, VERSIONS,
};
use crate::version::{Maker, Origin, Provenance, Version};

/// What an entry that is another athanor's and one that never was are said
/// to be, alike.
pub(crate) const NOT_FOUND: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("entry_not_found"),
    "You have no such entry.",
);
/// Of one that is there, and whose person uses no version of it.
pub(crate) const NOT_ACTIVE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("entry_not_active"),
    "This is switched off. Choose a version of it under Entries first.",
);
/// Of a version whose manifest this release reads otherwise than the one that
/// stored it: a rule has become stricter since.
pub(crate) const UNUSABLE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("version_unusable"),
    "This CYFR can't use this version any more: its manifest isn't allowed now. Choose another \
     version of it under Entries.",
);
pub(crate) const CHANGED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("version_immutable"),
    "You already have a different one under this version number.",
);
/// A row that does not read as what was written there.
pub(crate) const CORRUPT: StoreError = StoreError::Corrupt {
    statement: "compendium",
};

/// A number a row counts by, which none of them ever has too large.
pub(crate) fn number(value: u64) -> Result<i64, Refusal> {
    Ok(i64::try_from(value).map_err(|_| CORRUPT)?)
}

/// Reads a column by the type it was written as.
pub(crate) trait Columns {
    fn count(&self, name: &str) -> Result<u64, StoreError>;
    fn digest(&self, name: &str) -> Result<Digest, StoreError>;
    fn maybe(&self, name: &str) -> Result<Option<String>, StoreError>;
    fn entry(&self, name: &str) -> Result<EntryRef, StoreError>;
    /// What was made from: `source_scopes`, as every table here calls it.
    fn drew_on(&self) -> Result<ScopeSet, StoreError>;
}

impl Columns for Row<'_> {
    fn count(&self, name: &str) -> Result<u64, StoreError> {
        u64::try_from(self.integer(name)?).map_err(|_| CORRUPT)
    }

    fn digest(&self, name: &str) -> Result<Digest, StoreError> {
        Digest::parse(self.text(name)?).map_err(|_| CORRUPT)
    }

    fn maybe(&self, name: &str) -> Result<Option<String>, StoreError> {
        match self.get(name)? {
            Value::Null => Ok(None),
            Value::Text(text) => Ok(Some(text.to_owned())),
            Value::Integer(_) | Value::Blob(_) => Err(CORRUPT),
        }
    }

    fn entry(&self, name: &str) -> Result<EntryRef, StoreError> {
        EntryRef::parse(self.text(name)?).map_err(|_| CORRUPT)
    }

    fn drew_on(&self) -> Result<ScopeSet, StoreError> {
        serde_json::from_str(self.text("source_scopes")?).map_err(|_| CORRUPT)
    }
}

/// `drew_on` as a row keeps it.
pub(crate) fn source_scopes(drew_on: &ScopeSet) -> Result<String, Refusal> {
    Ok(serde_json::to_string(drew_on).map_err(|_| CORRUPT)?)
}

/// How many of something there are.
pub(crate) struct Count(pub(crate) u64);

impl Record for Count {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        row.count("n").map(Self)
    }
}

/// One version an athanor holds.
#[derive(Clone)]
pub(crate) struct Held {
    pub(crate) manifest: Manifest,
    pub(crate) artifact: Digest,
    pub(crate) bytes: u64,
    pub(crate) wit: Option<String>,
    pub(crate) functions: Option<String>,
    /// How many reagents are built into it, as its bytes say.
    pub(crate) libraries: u64,
    pub(crate) scroll: Option<Vec<ScrollFile>>,
    pub(crate) provenance: Provenance,
    /// What it was made from beside what its athanor has: every scope that a
    /// turn which wrote it had read.
    pub(crate) drew_on: ScopeSet,
    /// Whether it is or ever was the version that runs.
    pub(crate) chosen: bool,
}

impl Held {
    /// The code it is, to whoever is asked for leave by it.
    pub(crate) fn code(&self) -> Code {
        let from = (&self.provenance, self.chosen);
        tool_version(&self.manifest.entry, self.manifest.digest, from).code()
    }

    /// Its artifact, in the scope of the rows it was read from.
    pub(crate) fn blob(&self, rows: &impl ScopedRead) -> BlobRef {
        BlobRef {
            scope: rows.scope(),
            digest: self.artifact,
            size: self.bytes,
        }
    }
}

/// A version of `entry` whose manifest is `manifest`, as Sanctum is told of it:
/// which tool it is goes by where it is `from`.
fn tool_version(
    entry: &EntryRef,
    manifest: Digest,
    (from, is_chosen): (&Provenance, bool),
) -> ToolVersion {
    ToolVersion {
        manifest,
        tool: from.tool(entry),
        is_chosen,
        is_own: matches!(from.origin(), Origin::Built | Origin::Forked),
    }
}

/// Where every reference to a version of `entry` is, among the references
/// there are, and no other entry's: from the first up to the second.
pub(crate) fn every_version(entry: &EntryRef) -> (String, String) {
    let name = entry.unversioned();
    (format!("{name}:"), format!("{name};"))
}

/// `entry` at `version`.
fn versioned(entry: &str, version: &str) -> Result<EntryRef, StoreError> {
    EntryRef::parse(&format!("{entry}:{version}")).map_err(|_| CORRUPT)
}

fn provenance(row: &Row<'_>) -> Result<Provenance, StoreError> {
    serde_json::from_str(row.text("provenance")?).map_err(|_| CORRUPT)
}

fn chosen(row: &Row<'_>) -> Result<bool, StoreError> {
    Ok(row.integer("chosen")? != 0)
}

/// A version as it is stored, or none where its manifest does not read as one
/// any more.
struct Stored(Option<Held>);

impl Record for Stored {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let Says(Some(manifest)) = Record::read(row)? else {
            return Ok(Self(None));
        };
        Ok(Self(Some(Held {
            manifest,
            artifact: row.digest("artifact_digest")?,
            bytes: row.count("artifact_bytes")?,
            wit: row.maybe("wit")?,
            functions: row.maybe("functions")?,
            libraries: row.count("libraries")?,
            scroll: match row.maybe("scroll_files")? {
                Some(files) => Some(scroll::read(&files)?),
                None => None,
            },
            provenance: provenance(row)?,
            drew_on: row.drew_on()?,
            chosen: chosen(row)?,
        })))
    }
}

/// What a stored version says of itself, by the rules there are now.
struct Says(Option<Manifest>);

impl Says {
    /// What `manifest`, as it is stored, says of `version` of `entry`.
    fn of(entry: &str, version: &str, manifest: &str) -> Result<Self, StoreError> {
        let read = Manifest::read(&versioned(entry, version)?, manifest.as_bytes());
        Ok(Self(read.ok()))
    }
}

impl Record for Says {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Self::of(
            row.text("entry")?,
            row.text("version")?,
            row.text("manifest")?,
        )
    }
}

/// What every version of `entry` says of itself, of those that can be used.
pub(crate) fn manifests(
    rows: &impl ScopedRead,
    entry: &EntryRef,
) -> Result<Vec<Manifest>, Refusal> {
    let name = entry.unversioned().to_string();
    let all: Vec<Says> = rows.many(MANIFESTS, [("entry", Value::Text(&name))])?;
    Ok(all.into_iter().filter_map(|it| it.0).collect())
}

/// The version `entry` names in `rows`: the one named, or the active one.
pub(crate) fn find(rows: &impl ScopedRead, entry: &EntryRef) -> Result<Option<Held>, Refusal> {
    let name = entry.unversioned().to_string();
    let at = ("entry", Value::Text(&name));
    let stored: Option<Stored> = match entry.version() {
        Some(version) => rows.one(VERSION, [at, ("version", Value::Text(version))])?,
        None => rows.one(ACTIVE_VERSION, [at])?,
    };
    stored.map(|it| it.0.ok_or(UNUSABLE)).transpose()
}

/// The version `entry` names in `rows`, or the refusal of one that is not
/// there, or that is switched off where it names none.
pub(crate) fn held(rows: &impl ScopedRead, entry: &EntryRef) -> Result<Held, Refusal> {
    if let Some(held) = find(rows, entry)? {
        return Ok(held);
    }
    let is_there = entry.version().is_none() && origin(rows, entry)?.is_some();
    Err(if is_there { NOT_ACTIVE } else { NOT_FOUND })
}

/// One of an entry's versions, as a list has it.
pub(crate) struct Listed {
    pub(crate) version: String,
    pub(crate) manifest: Digest,
    /// Which tool it is, and whether to anybody yet.
    pub(crate) stands: ToolVersion,
    /// Whose it is, as a person reads it.
    pub(crate) maker: String,
    /// Whoever else's code is in it (`Provenance::others`).
    pub(crate) others: BTreeSet<Maker>,
    pub(crate) origin: Origin,
    /// As its provenance has it (`Provenance::pulled`).
    pub(crate) pulled: Option<(Digest, bool)>,
    pub(crate) stored_at: u64,
    /// As the version it is of (`Held`).
    pub(crate) drew_on: ScopeSet,
}

impl Record for Listed {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let from = provenance(row)?;
        let (entry, manifest) = (row.entry("entry")?, row.digest("manifest_digest")?);
        Ok(Self {
            version: row.text("version")?.to_owned(),
            manifest,
            stands: tool_version(&entry, manifest, (&from, chosen(row)?)),
            maker: from.maker(),
            others: from.others(),
            origin: from.origin(),
            pulled: from.pulled(),
            stored_at: row.count("stored_at")?,
            drew_on: row.drew_on()?,
        })
    }
}

/// Every version of `entry`, the latest first.
pub(crate) fn versions(rows: &impl ScopedRead, entry: &EntryRef) -> Result<Vec<Listed>, Refusal> {
    let name = entry.unversioned().to_string();
    let mut listed: Vec<Listed> = rows.many(VERSIONS, [("entry", Value::Text(&name))])?;
    listed.sort_by(|a, b| compare_versions(&b.version, &a.version));
    Ok(listed)
}

/// Whose code the source of `entry` is from where it was forked: of each version it
/// began with so. That stays stored for as long as the entry is there, and whatever is
/// built by its name from then on has their code too, however much of it was changed.
pub(crate) fn forked_from(
    rows: &impl ScopedRead,
    entry: &EntryRef,
) -> Result<BTreeSet<Maker>, Refusal> {
    let versions = versions(rows, entry)?.into_iter();
    let forked = versions.filter(|it| it.origin == Origin::Forked);
    Ok(forked.flat_map(|it| it.others).collect())
}

/// Every version of `entry`, as Sanctum is told of them.
pub(crate) fn tool_versions(
    rows: &impl ScopedRead,
    entry: &EntryRef,
) -> Result<Vec<ToolVersion>, Refusal> {
    let versions = versions(rows, entry)?.into_iter();
    Ok(versions.map(|it| it.stands).collect())
}

/// An entry as a list of them has it.
pub(crate) struct Found {
    pub(crate) entry: EntryRef,
    /// Of the version that says what it is. None where it has a source alone.
    pub(crate) origin: Option<Origin>,
    pub(crate) description: String,
    /// The version in use. None where it can't be used any more.
    pub(crate) active: Option<(String, Follows)>,
    /// As the version that says what it is (`Held`), or as its source.
    pub(crate) drew_on: ScopeSet,
}

impl Record for Found {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let entry = row.entry("entry")?;
        if row.maybe("version")?.is_none() {
            return Ok(Self {
                entry,
                origin: None,
                description: String::new(),
                active: None,
                drew_on: row.drew_on()?,
            });
        }
        // As it was written, whether or not it can be used now.
        let written = row.text("manifest")?;
        let manifest = json::read(written.as_bytes()).map_err(|_| CORRUPT)?;
        let description = manifest.get("description").and_then(json::Value::as_text);
        let active = match (row.maybe("active")?, row.maybe("follows")?) {
            (Some(version), Some(follows)) => {
                let follows = Follows::of(&follows).ok_or(CORRUPT)?;
                // One that can't be used is not in use.
                let Says(used) = Says::of(row.text("entry")?, &version, written)?;
                used.map(|_| (version, follows))
            }
            _ => None,
        };
        Ok(Self {
            entry,
            origin: Some(provenance(row)?.origin()),
            description: description.unwrap_or_default().to_owned(),
            active,
            drew_on: row.drew_on()?,
        })
    }
}

/// Up to `most` entries after `after`, by their names.
pub(crate) fn entries(
    rows: &impl ScopedRead,
    after: &str,
    most: i64,
) -> Result<Vec<Found>, Refusal> {
    let page = [
        ("after", Value::Text(after)),
        ("most", Value::Integer(most)),
    ];
    Ok(rows.many(ENTRIES, page)?)
}

struct EntryRow(Origin);

impl Record for EntryRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Origin::of(row.text("origin")?).ok_or(CORRUPT).map(Self)
    }
}

/// How `entry` first got here, if it did.
pub(crate) fn origin(rows: &impl ScopedRead, entry: &EntryRef) -> Result<Option<Origin>, Refusal> {
    let name = entry.unversioned().to_string();
    let found: Option<EntryRow> = rows.one(ENTRY, [("entry", Value::Text(&name))])?;
    Ok(found.map(|row| row.0))
}

/// What tells a version from every other of its name.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Digests {
    manifest: Digest,
    artifact: Digest,
    wit: Option<Digest>,
}

impl Digests {
    pub(crate) const fn of(version: &Version) -> Self {
        Self {
            manifest: version.manifest.digest,
            artifact: version.digest,
            wit: version.wit_digest,
        }
    }
}

impl Record for Digests {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            manifest: row.digest("manifest_digest")?,
            artifact: row.digest("artifact_digest")?,
            wit: row
                .maybe("wit_digest")?
                .map(|text| Digest::parse(&text).map_err(|_| CORRUPT))
                .transpose()?,
        })
    }
}

struct HeldAs(Digests, Origin);

impl Record for HeldAs {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self(Digests::read(row)?, provenance(row)?.origin()))
    }
}

/// What the version `entry` names came to as it was stored, and who from.
/// Nothing of the version itself is read.
pub(crate) fn digests(
    rows: &impl ScopedRead,
    entry: &EntryRef,
) -> Result<Option<(Digests, Origin)>, Refusal> {
    let name = entry.unversioned().to_string();
    let version = entry.version().unwrap_or_default();
    let at = [
        ("entry", Value::Text(&name)),
        ("version", Value::Text(version)),
    ];
    let held: Option<HeldAs> = rows.one(DIGESTS, at)?;
    Ok(held.map(|HeldAs(digests, origin)| (digests, origin)))
}

/// Whether `rows` hold this very version, or none of its name. One of its
/// name that is another is refused, whoever it came from.
pub(crate) fn holds(rows: &impl ScopedRead, version: &Version) -> Result<bool, Refusal> {
    match digests(rows, &version.manifest.entry)? {
        None => Ok(false),
        Some((held, _)) if held == Digests::of(version) => Ok(true),
        Some(_) => Err(CHANGED),
    }
}

/// Whether a release ever gave the athanor of `rows` the entry, whatever
/// became of it since.
pub(crate) fn is_seeded(rows: &impl ScopedRead, entry: &EntryRef) -> Result<bool, Refusal> {
    let name = entry.unversioned().to_string();
    let seeded: Option<Count> = rows.one(SEEDED, [("entry", Value::Text(&name))])?;
    Ok(seeded.is_some_and(|it| it.0 > 0))
}

/// Writes down that a release gave the athanor of `rows` the entry of
/// `version`, and the home what this version came to as it was first given:
/// what every later release is held to (`Seed::owes`).
pub(crate) fn seeds(
    rows: &impl ScopedTx,
    home: &HomeTx<'_, '_, CompendiumTables>,
    version: &Version,
) -> Result<(), Refusal> {
    let entry = &version.manifest.entry;
    if !is_seeded(rows, entry)? {
        let name = entry.unversioned().to_string();
        rows.run(ADD_SEEDED, [("entry", Value::Text(&name))])?;
    }
    let named = entry.to_string();
    let at = ("entry", Value::Text(&named));
    if home.one::<Digests>(SHIPPED, [at])?.is_none() {
        let Digests {
            manifest,
            artifact,
            wit,
        } = Digests::of(version);
        let (manifest, artifact) = (manifest.to_string(), artifact.to_string());
        let wit = wit.map(|it| it.to_string());
        let row = [
            at,
            ("manifest_digest", Value::Text(&manifest)),
            ("artifact_digest", Value::Text(&artifact)),
            ("wit_digest", text_or_null(wit.as_deref())),
        ];
        home.run(ADD_SHIPPED, row)?;
    }
    Ok(())
}

/// What keeps the artifact of the version `entry` names.
pub(crate) fn holder(entry: &EntryRef) -> HolderId {
    HolderId(format!("version:{entry}"))
}

/// Stores `version`, whose artifact is `staged`, whose row says what `keep`
/// has room for, and which was made from what `drew_on` names, unless it is
/// stored already.
pub(crate) fn store(
    rows: &AthanorTx<'_, '_>,
    version: &Version,
    ((staged, charge), keep): (Put, Keep),
    drew_on: &ScopeSet,
) -> Result<(), Refusal> {
    if holds(rows, version)? {
        return Ok(());
    }
    let named = &version.manifest.entry;
    let (entry, holder) = (named.unversioned(), holder(named));
    let name = entry.to_string();
    let at = [("entry", Value::Text(&name))];
    if origin(rows, &entry)?.is_some() {
        rows.run(TOUCH_ENTRY, at)?;
    } else {
        let from = match &keep.provenance {
            Provenance::Forked { from, .. } => Some(from.to_string()),
            _ => None,
        };
        rows.run(
            ADD_ENTRY,
            [
                at[0],
                ("origin", Value::Text(keep.provenance.origin().word())),
                ("revision", Value::Integer(1)),
                ("forked_from", text_or_null(from.as_deref())),
            ],
        )?;
    }
    let (manifest, artifact) = (
        version.manifest.digest.to_string(),
        version.digest.to_string(),
    );
    let wit_digest = version.wit_digest.map(|it| it.to_string());
    let sources = source_scopes(drew_on)?;
    let texts = keep.texts;
    // The row says them from here on, and the charge does not any more.
    drop(keep.room);
    rows.run_charged(
        ADD_VERSION,
        [
            at[0],
            ("version", Value::Text(named.version().unwrap_or_default())),
            ("manifest", Value::Text(&version.manifest.canonical)),
            ("manifest_digest", Value::Text(&manifest)),
            ("artifact_digest", Value::Text(&artifact)),
            ("artifact_holder", Value::Text(&holder.0)),
            (
                "artifact_bytes",
                Value::Integer(number(version.artifact.len() as u64)?),
            ),
            ("wit", text_or_null(texts.wit.as_deref())),
            ("wit_digest", text_or_null(wit_digest.as_deref())),
            ("functions", text_or_null(texts.functions.as_deref())),
            ("libraries", Value::Integer(number(version.libraries)?)),
            ("scroll_files", text_or_null(texts.scroll.as_deref())),
            ("provenance", Value::Text(&texts.provenance)),
            ("stored_bytes", Value::Integer(number(keep.bytes)?)),
            ("source_scopes", Value::Text(&sources)),
            ("stored_at", Value::Integer(number(rows.now().0)?)),
        ],
        RowQuota::Within(&keep.allowance),
    )?;
    rows.publish_blob(staged, holder, charge)?;
    Ok(())
}

pub(crate) fn text_or_null(text: Option<&str>) -> Value<'_> {
    text.map_or(Value::Null, Value::Text)
}

/// The version of an entry that runs, with what its person changed of its
/// defaults.
#[derive(Clone)]
pub(crate) struct Activated {
    pub(crate) active: Active,
    pub(crate) changes: Option<Changes>,
}

/// What was changed of an entry's defaults.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Changes {
    /// As RFC 8785 writes it.
    pub(crate) text: String,
    /// What it was written from: every scope that a turn which wrote it had
    /// read, and none for what its person wrote.
    pub(crate) sources: ScopeSet,
    /// Those that are addresses of the version that runs, or that ran last
    /// where none does.
    pub(crate) used: BTreeSet<String>,
    /// Those that are addresses of any version that could run as they were
    /// changed: all that their person was told of.
    pub(crate) told: BTreeSet<String>,
}

impl Changes {
    /// `text` made of the defaults, written from `sources`, where `active` is
    /// to run and its entry has `versions`.
    pub(crate) fn of(
        text: String,
        sources: ScopeSet,
        active: &Manifest,
        versions: &[Manifest],
    ) -> Result<Self, Refusal> {
        let mut changes = Self {
            used: active.addressed(&text)?,
            told: BTreeSet::new(),
            sources,
            text,
        };
        // One that is not run so sends nowhere, and nobody is told where it
        // would.
        let mut told = BTreeSet::new();
        for version in versions {
            changes.told = version.addressed(&changes.text)?;
            if version.reaches(Some(&changes))?.is_some() {
                told.append(&mut changes.told);
            }
        }
        changes.told = told;
        Ok(changes)
    }

    /// Whether it changes the same, whatever each was written from.
    pub(crate) fn is_same(&self, other: &Self) -> bool {
        (&self.text, &self.used, &self.told) == (&other.text, &other.used, &other.told)
    }

    fn read(row: &Row<'_>) -> Result<Option<Self>, StoreError> {
        let Some(text) = row.maybe("changes")? else {
            return Ok(None);
        };
        let names = |column: &str| -> Result<BTreeSet<String>, StoreError> {
            serde_json::from_str(row.text(column)?).map_err(|_| CORRUPT)
        };
        Ok(Some(Self {
            text,
            sources: row.drew_on()?,
            used: names("used_addresses")?,
            told: names("told_addresses")?,
        }))
    }
}

impl Record for Activated {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let changes = Changes::read(row)?;
        Ok(Self {
            active: Active {
                version: row.text("version")?.to_owned(),
                follows: Follows::of(row.text("follows")?).ok_or(CORRUPT)?,
                customized: changes.is_some(),
                revision: Revision(row.count("revision")?),
            },
            changes,
        })
    }
}

pub(crate) fn activated(
    rows: &impl ScopedRead,
    entry: &EntryRef,
) -> Result<Option<Activated>, Refusal> {
    let name = entry.unversioned().to_string();
    Ok(rows.one(ACTIVATION, [("entry", Value::Text(&name))])?)
}

/// What the last activation of an entry has for the next: the revision it
/// stood at, 0 where there was none, and what its person changed of the
/// defaults.
pub(crate) struct Last {
    pub(crate) revision: Revision,
    pub(crate) changes: Option<Changes>,
}

impl Record for Last {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            revision: Revision(row.count("activation_revision")?),
            changes: Changes::read(row)?,
        })
    }
}

/// That of `entry`, which runs as `active` says: what is kept since it was
/// switched off, where it runs no version.
pub(crate) fn last(
    rows: &impl ScopedRead,
    entry: &EntryRef,
    active: Option<&Activated>,
) -> Result<Last, Refusal> {
    if let Some(active) = active {
        return Ok(Last {
            revision: active.active.revision,
            changes: active.changes.clone(),
        });
    }
    let name = entry.unversioned().to_string();
    let aside: Option<Last> = rows.one(SET_ASIDE, [("entry", Value::Text(&name))])?;
    Ok(aside.unwrap_or(Last {
        revision: Revision(0),
        changes: None,
    }))
}

/// Has no version of `entry` run any more, which ran as `before` says until
/// now. What that leaves is kept for the next (`last`).
pub(crate) fn deactivate(
    rows: &impl ScopedTx,
    entry: &EntryRef,
    before: &Activated,
) -> Result<(), Refusal> {
    let name = entry.unversioned().to_string();
    let at = ("entry", Value::Text(&name));
    let deactivated = EntryDeactivated {
        entry: entry.unversioned(),
    };
    let revision = before.active.revision;
    let stood = ("activation_revision", Value::Integer(number(revision.0)?));
    rows.run(SETS_ASIDE, [at, stood])?;
    rows.run(DROP_ACTIVATION, [at])?;
    owe(rows, ENTRY_DEACTIVATED, &name, revision, &deactivated)
}

/// Has what was changed of the defaults of `entry` be `next`, where it is
/// `stood` until now, whichever version runs. Its person is charged for it.
pub(crate) fn change(
    rows: &AthanorTx<'_, '_>,
    entry: &EntryRef,
    stood: Option<&Changes>,
    next: Option<&Changes>,
    allowance: &StorageAllowance,
) -> Result<(), Refusal> {
    let name = entry.unversioned().to_string();
    let at = ("entry", Value::Text(&name));
    let Some(next) = next else {
        rows.run(DROP_CHANGES, [at])?;
        return Ok(());
    };
    if stood != Some(next) {
        let sources = source_scopes(&next.sources)?;
        let used = serde_json::to_string(&next.used).map_err(|_| CORRUPT)?;
        let told = serde_json::to_string(&next.told).map_err(|_| CORRUPT)?;
        let row = [
            at,
            ("changes", Value::Text(&next.text)),
            ("source_scopes", Value::Text(&sources)),
            ("used_addresses", Value::Text(&used)),
            ("told_addresses", Value::Text(&told)),
            (
                "stored_bytes",
                Value::Integer(number(next.text.len() as u64)?),
            ),
        ];
        let change = if stood.is_some() {
            SET_CHANGES
        } else {
            ADD_CHANGES
        };
        rows.run_charged(change, row, RowQuota::Within(allowance))?;
    }
    Ok(())
}

/// Has `version`, which `rows` hold, run as `next` says, in place of
/// `before`, and be a version that was chosen from then on, as no later one is
/// any more. Whoever is asked by another version is owed word of it. What was changed of the defaults stays as
/// it is (`change`).
pub(crate) fn activate(
    rows: &impl ScopedTx,
    version: &Manifest,
    before: Option<&Activated>,
    next: &Activated,
) -> Result<(), Refusal> {
    let name = version.entry.unversioned().to_string();
    let row = [
        ("entry", Value::Text(&name)),
        ("version", Value::Text(&next.active.version)),
        ("follows", Value::Text(next.active.follows.word())),
        ("revision", Value::Integer(number(next.active.revision.0)?)),
    ];
    let change = if before.is_some() {
        SET_ACTIVATION
    } else {
        ADD_ACTIVATION
    };
    rows.run(change, row)?;
    if before.is_none_or(|before| before.active.version != next.active.version) {
        let versions = versions(rows, &version.entry)?;
        let now = &next.active.version;
        if !versions
            .iter()
            .any(|it| it.version == *now && it.stands.is_chosen)
        {
            rows.run(ADD_CHOSEN, [row[0], row[1]])?;
        }
        // Whoever goes back turns away from every later one.
        let is_later = |it: &&Listed| compare_versions(&it.version, now).is_gt();
        for later in versions
            .iter()
            .filter(is_later)
            .filter(|it| it.stands.is_chosen)
        {
            let at = [row[0], ("version", Value::Text(&later.version))];
            rows.run(DROP_CHOSEN_VERSION, at)?;
        }
        let ran = |listed: &Listed| before.is_some_and(|it| it.active.version == listed.version);
        let replaced = versions.into_iter().find(ran);
        let activated = EntryActivated {
            entry: version.entry.clone(),
            manifest: version.digest,
            replaced: replaced.map(|listed| listed.manifest),
        };
        owe(
            rows,
            ENTRY_ACTIVATED,
            &name,
            next.active.revision,
            &activated,
        )?;
    }
    Ok(())
}
