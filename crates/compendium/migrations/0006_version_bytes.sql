-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- How many bytes a version's row keeps beside its artifact: what it says of
-- itself, its WIT, its functions, its files and where it is from. Its person is
-- charged for them as for the artifact.
CREATE TABLE compendium_versions_next (
    athanor_id      TEXT    NOT NULL,
    entry           TEXT    NOT NULL,
    version         TEXT    NOT NULL,
    manifest        TEXT    NOT NULL,
    manifest_digest TEXT    NOT NULL,
    artifact_digest TEXT    NOT NULL,
    artifact_holder TEXT    NOT NULL,
    artifact_bytes  INTEGER NOT NULL,
    wit             TEXT,
    wit_digest      TEXT,
    functions       TEXT,
    provenance      TEXT    NOT NULL,
    stored_at       INTEGER NOT NULL,
    scroll_files    TEXT,
    stored_bytes    INTEGER NOT NULL CHECK (stored_bytes >= 0),
    PRIMARY KEY (athanor_id, entry, version),
    FOREIGN KEY (athanor_id, entry) REFERENCES compendium_entries (athanor_id, entry)
) STRICT;

INSERT INTO compendium_versions_next (
    athanor_id, entry, version, manifest, manifest_digest, artifact_digest, artifact_holder,
    artifact_bytes, wit, wit_digest, functions, provenance, stored_at, scroll_files, stored_bytes
)
SELECT athanor_id, entry, version, manifest, manifest_digest, artifact_digest, artifact_holder,
    artifact_bytes, wit, wit_digest, functions, provenance, stored_at, scroll_files,
    length(CAST(manifest AS BLOB))
        + length(CAST(provenance AS BLOB))
        + coalesce(length(CAST(wit AS BLOB)), 0)
        + coalesce(length(CAST(functions AS BLOB)), 0)
        + coalesce(length(CAST(scroll_files AS BLOB)), 0)
FROM compendium_versions;

-- It names a version, and goes along with them.
CREATE TABLE compendium_activations_next (
    athanor_id TEXT    NOT NULL,
    entry      TEXT    NOT NULL,
    version    TEXT    NOT NULL,
    follows    TEXT    NOT NULL CHECK (follows IN ('release', 'pinned')),
    revision   INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, entry),
    FOREIGN KEY (athanor_id, entry, version)
        REFERENCES compendium_versions_next (athanor_id, entry, version)
) STRICT;

INSERT INTO compendium_activations_next (athanor_id, entry, version, follows, revision)
SELECT athanor_id, entry, version, follows, revision FROM compendium_activations;

DROP TABLE compendium_activations;
DROP TABLE compendium_versions;
ALTER TABLE compendium_versions_next RENAME TO compendium_versions;
ALTER TABLE compendium_activations_next RENAME TO compendium_activations;
