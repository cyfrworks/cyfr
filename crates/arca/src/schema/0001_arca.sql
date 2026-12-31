-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Arca's own tables. No domain's statement reaches one.

-- Which opening holds the home, and until when. One row.
CREATE TABLE leases (
    id              INTEGER NOT NULL PRIMARY KEY CHECK (id = 1),
    activation      TEXT,
    generation      INTEGER NOT NULL,
    fence           INTEGER NOT NULL,
    boot_id         TEXT    NOT NULL,
    expires_boot_ms INTEGER NOT NULL,
    expires_wall_ms INTEGER NOT NULL,
    release         TEXT    NOT NULL
) STRICT;

-- What a commit owes other domains. A place is never used twice, not even
-- once its record is gone, because a consumer's cursor is one.
CREATE TABLE outbox (
    seq             INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
    scope_id        TEXT,
    kind            TEXT    NOT NULL,
    source_id       TEXT    NOT NULL,
    source_revision INTEGER NOT NULL,
    payload         TEXT    NOT NULL,
    at              INTEGER NOT NULL,
    UNIQUE (kind, source_id, source_revision)
) STRICT;
CREATE INDEX outbox_next ON outbox (kind, seq);

-- The home itself. One row.
CREATE TABLE server_meta (
    id              INTEGER NOT NULL PRIMARY KEY CHECK (id = 1),
    home_id         TEXT    NOT NULL,
    created_at      INTEGER NOT NULL,
    authority_rev   INTEGER NOT NULL DEFAULT 0,
    restore_marker  TEXT,
    last_restore_id TEXT,
    last_close      INTEGER
) STRICT;

-- Every migration this file has had, and what it was.
CREATE TABLE migrations (
    domain  TEXT    NOT NULL,
    number  INTEGER NOT NULL,
    digest  TEXT    NOT NULL,
    release TEXT    NOT NULL,
    at      INTEGER NOT NULL,
    PRIMARY KEY (domain, number)
) STRICT;
