-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Every set of scopes that something remembered was written from, numbered from
-- 1 in the scope it is remembered in. Few things have a set of their own, and
-- which sets may be shown is decided once for each and not for each thing.
CREATE TABLE aqua_memory_sources (
    scope_id      TEXT    NOT NULL,
    number        INTEGER NOT NULL,
    -- As JSON: the same set is the same text.
    source_scopes TEXT    NOT NULL,
    PRIMARY KEY (scope_id, number),
    UNIQUE (scope_id, source_scopes)
) STRICT;

-- What is remembered, in the scope it was learned in. It is written down as
-- it was captured, in the commit that passes the record it was owed by, and
-- found once it is published. The index over `text` is the store's to keep
-- (`aqua_memory_fts`): it changes with this table and never apart from it.
CREATE TABLE aqua_memory_items (
    scope_id        TEXT    NOT NULL,
    -- The id of the message, the turn or the run it was learned from, which
    -- it is known by.
    source_event    TEXT    NOT NULL,
    kind            TEXT    NOT NULL CHECK (kind IN ('person', 'aqua', 'turn', 'run')),
    -- Its place among all that was learned in the scope.
    place           INTEGER NOT NULL,
    -- As it is found: nothing until it is published.
    text            TEXT    NOT NULL,
    -- As it was captured, until it is published.
    captured        TEXT,
    -- Everything it was written from: the number of the set.
    sources         INTEGER NOT NULL,
    -- That of what it was learned from. What is published is of this one.
    revision        INTEGER NOT NULL,
    -- The fence of the home's lease that it was published under.
    published_fence INTEGER,
    at              INTEGER NOT NULL,
    PRIMARY KEY (scope_id, source_event),
    UNIQUE (scope_id, place),
    FOREIGN KEY (scope_id, sources) REFERENCES aqua_memory_sources (scope_id, number),
    CHECK ((captured IS NULL) = (published_fence IS NOT NULL)),
    CHECK (captured IS NULL OR text = '')
) STRICT;

CREATE INDEX aqua_memory_unpublished ON aqua_memory_items (scope_id, place)
    WHERE published_fence IS NULL;
CREATE INDEX aqua_memory_items_sources ON aqua_memory_items (scope_id, sources);

-- What each published one means, by the embedder that said so. Two of
-- different embedders are not compared.
CREATE TABLE aqua_memory_vectors (
    scope_id     TEXT    NOT NULL,
    source_event TEXT    NOT NULL,
    place        INTEGER NOT NULL,
    embedder     TEXT    NOT NULL,
    -- Of length one, as 32-bit floats, the low byte first.
    vector       BLOB    NOT NULL,
    PRIMARY KEY (scope_id, source_event),
    FOREIGN KEY (scope_id, source_event) REFERENCES aqua_memory_items (scope_id, source_event)
) STRICT;

CREATE INDEX aqua_memory_vectors_newest ON aqua_memory_vectors (scope_id, embedder, place);

-- What was forgotten, by what it was learned from: a turn that goes on from a
-- card ends again, and is not learned again.
CREATE TABLE aqua_memory_forgotten (
    scope_id     TEXT NOT NULL,
    source_event TEXT NOT NULL,
    PRIMARY KEY (scope_id, source_event)
) STRICT, WITHOUT ROWID;

-- Where Memory's consumers of records stand, and what they gave up on. The
-- store writes both.
CREATE TABLE aqua_memory_outbox_cursors (
    consumer TEXT    NOT NULL PRIMARY KEY,
    seq      INTEGER NOT NULL
) STRICT;

CREATE TABLE aqua_memory_parked (
    consumer TEXT    NOT NULL,
    seq      INTEGER NOT NULL,
    at       INTEGER NOT NULL,
    PRIMARY KEY (consumer, seq)
) STRICT;
