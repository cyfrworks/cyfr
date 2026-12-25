-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The versions the home holds, and which of them each athanor holds and
-- runs.

-- One version, the same bytes for whoever holds it: its row is written once
-- and never changed. `reagent` is a reagent's component.
CREATE TABLE compendium_versions (
    entry           TEXT NOT NULL PRIMARY KEY,
    manifest        TEXT NOT NULL,
    manifest_digest TEXT NOT NULL,
    artifact_digest TEXT NOT NULL,
    reagent         BLOB
) STRICT;

-- One file of a tincture's version, by its path below the version's root.
CREATE TABLE compendium_files (
    entry        TEXT NOT NULL REFERENCES compendium_versions (entry),
    path         TEXT NOT NULL,
    content_type TEXT NOT NULL,
    bytes        BLOB NOT NULL,
    PRIMARY KEY (entry, path)
) STRICT;

-- A version an athanor holds. `name` is the entry without its version, and
-- one version of a name at most is the one the athanor runs.
CREATE TABLE compendium_athanor_entries (
    athanor_id TEXT    NOT NULL,
    entry      TEXT    NOT NULL,
    name       TEXT    NOT NULL,
    active     INTEGER NOT NULL CHECK (active IN (0, 1)),
    PRIMARY KEY (athanor_id, entry)
) STRICT;

-- The frame a keyed call opened, for the same call made again.
CREATE TABLE compendium_opened (
    athanor_id TEXT NOT NULL,
    call_key   TEXT NOT NULL,
    entry      TEXT NOT NULL,
    frame_id   TEXT NOT NULL,
    PRIMARY KEY (athanor_id, call_key, entry)
) STRICT;
