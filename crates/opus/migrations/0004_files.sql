-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- A person's file tree, under `data/`, and what is offered of it.

-- What an athanor has of its files as a whole: the last revision it gave
-- one, which it gives no other, and the execution its person's transfers go
-- on as while they are away. That is open for as long as `opus_file_sweeps`
-- has something of it. An athanor has one row.
CREATE TABLE opus_file_trees (
    athanor_id TEXT    NOT NULL,
    run_id     TEXT    NOT NULL,
    generation INTEGER NOT NULL,
    revision   INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, run_id)
) STRICT;

-- `folder` is everything before the name, and ends in `/`. `read_scopes` is
-- what the runs that wrote it had read, as JSON: so has whoever reads it.
CREATE TABLE opus_files (
    athanor_id  TEXT    NOT NULL,
    path        TEXT    NOT NULL,
    folder      TEXT    NOT NULL,
    digest      TEXT    NOT NULL,
    holder      TEXT    NOT NULL,
    size        INTEGER NOT NULL,
    revision    INTEGER NOT NULL,
    written_at  INTEGER NOT NULL,
    read_scopes TEXT    NOT NULL,
    PRIMARY KEY (athanor_id, path)
) STRICT;

CREATE INDEX opus_files_in_a_folder ON opus_files (athanor_id, folder, path);

-- One file of an offer, in the thread both of its people sit in. `digest` is
-- of the copy made as it was offered, and `snapshot` is that copy, which
-- `holder` holds until the offer ends. `read_scopes` is the file's as it was
-- offered, and is told to its sender alone.
CREATE TABLE opus_file_offers (
    shared_thread_id TEXT    NOT NULL,
    offer_id         TEXT    NOT NULL,
    n                INTEGER NOT NULL,
    sender           TEXT    NOT NULL,
    recipient        TEXT    NOT NULL,
    name             TEXT    NOT NULL,
    size             INTEGER NOT NULL,
    digest           TEXT    NOT NULL,
    read_scopes      TEXT    NOT NULL,
    snapshot         TEXT,
    holder           TEXT,
    state            TEXT    NOT NULL CHECK (state IN ('offered', 'accepted', 'declined', 'withdrawn', 'ended')),
    offered_at       INTEGER NOT NULL,
    expires_at       INTEGER NOT NULL,
    call_key         TEXT,
    PRIMARY KEY (shared_thread_id, offer_id, n)
) STRICT;

-- One file a person accepted, from when it is theirs until it is in its
-- place. `custody` is the copy they hold meanwhile. `place` is the number of
-- the folder it goes to (`core::files::landing`), and once it is there of the
-- one it is in. `completer` is who puts it there, until `completer_until`
-- alone.
CREATE TABLE opus_file_receipts (
    athanor_id      TEXT    NOT NULL,
    offer_id        TEXT    NOT NULL,
    n               INTEGER NOT NULL,
    name            TEXT    NOT NULL,
    folder          TEXT    NOT NULL,
    size            INTEGER NOT NULL,
    digest          TEXT    NOT NULL,
    custody         TEXT,
    holder          TEXT,
    state           TEXT    NOT NULL CHECK (state IN ('received', 'published', 'completed')),
    place           INTEGER NOT NULL,
    completer       TEXT,
    completer_until INTEGER,
    PRIMARY KEY (athanor_id, offer_id, n)
) STRICT;

CREATE INDEX opus_file_receipts_on_their_way ON opus_file_receipts (athanor_id) WHERE state = 'received';

-- The offers that are open and the acceptances that are not completed, for
-- the sweep, which has entered nobody's rows. It says whom to enter as, by
-- which execution of theirs, and when. `scope_id` is the thread's or the
-- recipient's athanor's, and a row goes with it (`opus.purge`).
CREATE TABLE opus_file_sweeps (
    kind       TEXT    NOT NULL CHECK (kind IN ('offer', 'receipt')),
    offer_id   TEXT    NOT NULL,
    scope_id   TEXT    NOT NULL,
    person_id  TEXT    NOT NULL,
    run_id     TEXT    NOT NULL,
    generation INTEGER NOT NULL,
    due_at     INTEGER NOT NULL,
    PRIMARY KEY (kind, offer_id)
) STRICT;

CREATE INDEX opus_file_sweeps_of_a_scope ON opus_file_sweeps (scope_id);
CREATE INDEX opus_file_sweeps_of_a_run ON opus_file_sweeps (run_id);
CREATE INDEX opus_file_sweeps_due ON opus_file_sweeps (due_at);
