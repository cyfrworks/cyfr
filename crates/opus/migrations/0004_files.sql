-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- A person's file tree, under `data/`, and what is offered of it.

-- `folder` is everything before the name, and ends in `/`.
CREATE TABLE opus_files (
    athanor_id TEXT    NOT NULL,
    path       TEXT    NOT NULL,
    folder     TEXT    NOT NULL,
    digest     TEXT    NOT NULL,
    holder     TEXT    NOT NULL,
    size       INTEGER NOT NULL,
    revision   INTEGER NOT NULL,
    written_at INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, path)
) STRICT;

-- One file of an offer, in the thread both of its people sit in. `digest` is
-- of the copy made as it was offered, which `holder` holds until the offer
-- ends.
CREATE TABLE opus_file_offers (
    shared_thread_id TEXT    NOT NULL,
    offer_id         TEXT    NOT NULL,
    n                INTEGER NOT NULL,
    sender           TEXT    NOT NULL,
    recipient        TEXT    NOT NULL,
    name             TEXT    NOT NULL,
    size             INTEGER NOT NULL,
    digest           TEXT    NOT NULL,
    snapshot         TEXT,
    holder           TEXT,
    state            TEXT    NOT NULL CHECK (state IN ('offered', 'accepted', 'declined', 'withdrawn', 'ended')),
    offered_at       INTEGER NOT NULL,
    expires_at       INTEGER NOT NULL,
    call_key         TEXT,
    PRIMARY KEY (shared_thread_id, offer_id, n)
) STRICT;

-- One file a person accepted, from when it is theirs until it is in its
-- place. `custody` is the copy they hold meanwhile. `chosen` is the path it
-- goes to and `issued` whether a write of it may have been made there.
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
    chosen          TEXT,
    issued          INTEGER NOT NULL CHECK (issued IN (0, 1)),
    completer       TEXT,
    completer_until INTEGER,
    PRIMARY KEY (athanor_id, offer_id, n)
) STRICT;

-- The offers that are open and the receipts that are not completed, for the
-- sweep, which has entered nobody's rows. `scope_id` is the thread's or the
-- recipient's athanor's, and a row goes with it (`opus.purge`).
CREATE TABLE opus_file_sweeps (
    kind     TEXT    NOT NULL CHECK (kind IN ('offer', 'receipt')),
    scope_id TEXT    NOT NULL,
    offer_id TEXT    NOT NULL,
    person_id TEXT   NOT NULL,
    due_at   INTEGER NOT NULL,
    PRIMARY KEY (kind, offer_id)
) STRICT;

CREATE INDEX opus_file_sweeps_of_a_scope ON opus_file_sweeps (scope_id);
