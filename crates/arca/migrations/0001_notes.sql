-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The tables of the domain that Arca's own tests declare (tests/arca.rs),
-- one of every kind. No home has them: Arca's are in src/schema.
CREATE TABLE note_books (
    athanor_id TEXT    NOT NULL REFERENCES sanctum_athanors (athanor_id),
    book       INTEGER NOT NULL,
    title      TEXT    NOT NULL,
    PRIMARY KEY (athanor_id, book)
) STRICT;

CREATE TABLE note_items (
    scope_id  TEXT    NOT NULL,
    seq       INTEGER NOT NULL,
    answers   INTEGER,
    body      TEXT    NOT NULL,
    body_blob TEXT,
    holder    TEXT,
    PRIMARY KEY (scope_id, seq),
    FOREIGN KEY (scope_id, answers) REFERENCES note_items (scope_id, seq)
) STRICT;

CREATE TABLE note_tags (
    scope_id TEXT    NOT NULL,
    seq      INTEGER NOT NULL,
    tag      TEXT    NOT NULL,
    PRIMARY KEY (scope_id, seq, tag),
    FOREIGN KEY (scope_id, seq) REFERENCES note_items (scope_id, seq) ON DELETE RESTRICT
) STRICT, WITHOUT ROWID;

CREATE TABLE note_marks (
    scope_id TEXT    NOT NULL,
    seq      INTEGER NOT NULL,
    mark     TEXT    NOT NULL,
    PRIMARY KEY (scope_id, seq, mark),
    FOREIGN KEY (scope_id, seq) REFERENCES note_items (scope_id, seq) ON DELETE CASCADE
) STRICT;

-- What one person who sits in a thread offers another who does.
CREATE TABLE note_offers (
    shared_thread_id TEXT    NOT NULL,
    offer            INTEGER NOT NULL,
    sender           TEXT    NOT NULL,
    recipient        TEXT    NOT NULL,
    PRIMARY KEY (shared_thread_id, offer)
) STRICT;

CREATE TABLE note_cursors (
    consumer TEXT    NOT NULL PRIMARY KEY,
    seq      INTEGER NOT NULL
) STRICT;

CREATE TABLE note_parked (
    consumer TEXT    NOT NULL,
    seq      INTEGER NOT NULL,
    at       INTEGER NOT NULL,
    PRIMARY KEY (consumer, seq)
) STRICT;
