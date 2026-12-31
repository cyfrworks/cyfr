-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- A scroll is an entry, and the Compendium keeps its files. Of the crew are
-- the soul, the rules and each member, and a revision of one is what it is
-- told. Nobody holds the bytes of a file that was one of these any more.
DELETE FROM aqua_crew_revisions WHERE (athanor_id, name) IN (
    SELECT athanor_id, name FROM aqua_crew WHERE kind = 'file'
);
DELETE FROM aqua_crew WHERE kind = 'file';

CREATE TABLE aqua_crew_next (
    athanor_id TEXT NOT NULL,
    name TEXT NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('soul', 'rules', 'member')),
    revision INTEGER NOT NULL,
    retired INTEGER NOT NULL CHECK (retired IN (0, 1)),
    -- The digest of what it shipped with, while a release brought it.
    shipped TEXT,
    -- The newer revision a release brought beside one its person changed.
    offered INTEGER,
    at INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, name)
) STRICT, WITHOUT ROWID;

INSERT INTO aqua_crew_next (athanor_id, name, kind, revision, retired, shipped, offered, at)
SELECT athanor_id, name, kind, revision, retired, shipped, offered, at
FROM aqua_crew;

-- What each was at every revision. None is ever changed.
CREATE TABLE aqua_crew_revisions_next (
    athanor_id TEXT NOT NULL,
    name TEXT NOT NULL,
    revision INTEGER NOT NULL,
    -- What it is told.
    text TEXT NOT NULL,
    -- What it may use, and what it thinks with, as JSON.
    tools TEXT,
    brain TEXT,
    -- The digest of all of it, to tell what its person changed from what
    -- shipped.
    content TEXT NOT NULL,
    at INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, name, revision),
    FOREIGN KEY (athanor_id, name) REFERENCES aqua_crew_next (athanor_id, name)
) STRICT, WITHOUT ROWID;

INSERT INTO aqua_crew_revisions_next (
    athanor_id, name, revision, text, tools, brain, content, at
)
SELECT athanor_id, name, revision, text, tools, brain, content, at
FROM aqua_crew_revisions;

DROP TABLE aqua_crew_revisions;
DROP TABLE aqua_crew;
ALTER TABLE aqua_crew_next RENAME TO aqua_crew;
ALTER TABLE aqua_crew_revisions_next RENAME TO aqua_crew_revisions;
