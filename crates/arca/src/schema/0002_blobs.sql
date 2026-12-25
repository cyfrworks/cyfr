-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Who holds which stored bytes, and whom they are charged to: a row for each
-- holder. The bytes are one file for each scope and digest, which is there
-- for as long as a row of it is.
--   staged    nothing refers to it yet. `held_by` is the staging itself
--   live      a row of its holder's domain refers to it
--   dropping  it is let go of, and is deleted once nobody else holds it. It is
--             not held again but by being published again
CREATE TABLE blobs (
    scope_id   TEXT    NOT NULL,
    digest     TEXT    NOT NULL,
    held_by    TEXT    NOT NULL,
    charged_to TEXT    NOT NULL,
    size       INTEGER NOT NULL,
    state      TEXT    NOT NULL CHECK (state IN ('staged', 'live', 'dropping')),
    staged_by  TEXT    NOT NULL,
    at         INTEGER NOT NULL,
    PRIMARY KEY (scope_id, digest, held_by)
) STRICT, WITHOUT ROWID;
CREATE INDEX blobs_holder ON blobs (scope_id, held_by);
CREATE INDEX blobs_payer ON blobs (charged_to, state, size);
CREATE INDEX blobs_staged ON blobs (scope_id, digest) WHERE state = 'staged';
CREATE INDEX blobs_dropping ON blobs (scope_id, digest) WHERE state = 'dropping';

-- What is kept free on each disk the home writes to, and how much of the
-- rest is promised to bytes that are being written.
CREATE TABLE storage_reserve (
    root          TEXT    NOT NULL PRIMARY KEY,
    mark_bytes    INTEGER NOT NULL,
    reserve_bytes INTEGER NOT NULL,
    held_bytes    INTEGER NOT NULL
) STRICT;
