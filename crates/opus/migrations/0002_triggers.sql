-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What starts by itself: a schedule, a webhook and a feed, each by the id of
-- the standing it acts under. None keeps a right of its own.

-- `starts` is what it starts, as JSON. `next_at` is when it is next due, and
-- none for one that is paused or over.
CREATE TABLE opus_schedules (
    athanor_id  TEXT    NOT NULL,
    standing_id TEXT    NOT NULL,
    title       TEXT    NOT NULL,
    due         TEXT    NOT NULL,
    starts      TEXT    NOT NULL,
    entry       TEXT,
    paused      INTEGER NOT NULL CHECK (paused IN (0, 1)),
    next_at     INTEGER,
    call_key    TEXT,
    PRIMARY KEY (athanor_id, standing_id)
) STRICT;

CREATE UNIQUE INDEX opus_schedules_called ON opus_schedules (athanor_id, call_key);

-- One fire of a schedule or a feed, once for each time it was due.
CREATE TABLE opus_fires (
    athanor_id  TEXT    NOT NULL,
    standing_id TEXT    NOT NULL,
    due_at      INTEGER NOT NULL,
    fired_at    INTEGER NOT NULL,
    run_id      TEXT,
    PRIMARY KEY (athanor_id, standing_id, due_at)
) STRICT;

-- When each is next due, by the standing alone: whoever looks for what is due
-- has entered nobody's rows. It goes with its athanor (`opus.purge`).
CREATE TABLE opus_due (
    standing_id TEXT    NOT NULL PRIMARY KEY,
    athanor_id  TEXT    NOT NULL,
    kind        TEXT    NOT NULL CHECK (kind IN ('schedule', 'feed')),
    due_at      INTEGER NOT NULL
) STRICT;

CREATE INDEX opus_due_first ON opus_due (due_at);
CREATE INDEX opus_due_of_an_athanor ON opus_due (athanor_id);

CREATE TABLE opus_webhooks (
    athanor_id  TEXT NOT NULL,
    standing_id TEXT NOT NULL,
    slug        TEXT NOT NULL,
    title       TEXT NOT NULL,
    signature   TEXT NOT NULL,
    starts      TEXT NOT NULL,
    entry       TEXT,
    call_key    TEXT,
    PRIMARY KEY (athanor_id, standing_id)
) STRICT;

CREATE UNIQUE INDEX opus_webhooks_called ON opus_webhooks (athanor_id, call_key);

-- Which webhook an address is of, for whoever sends to it, who is nobody
-- here until the signature is found good. `signature` is where the sender
-- puts it. It goes with its athanor (`opus.purge`).
CREATE TABLE opus_slugs (
    slug        TEXT NOT NULL PRIMARY KEY,
    athanor_id  TEXT NOT NULL,
    standing_id TEXT NOT NULL,
    signature   TEXT NOT NULL
) STRICT;

CREATE INDEX opus_slugs_of_an_athanor ON opus_slugs (athanor_id);

-- One delivery to a webhook, once however often it was sent.
CREATE TABLE opus_deliveries (
    athanor_id  TEXT    NOT NULL,
    standing_id TEXT    NOT NULL,
    delivery_id TEXT    NOT NULL,
    digest      TEXT    NOT NULL,
    received_at INTEGER NOT NULL,
    run_id      TEXT,
    PRIMARY KEY (athanor_id, standing_id, delivery_id)
) STRICT;

-- A feed: `binding` is feed.json's, and `result` the last one that held to
-- its shape.
CREATE TABLE opus_feeds (
    athanor_id  TEXT    NOT NULL,
    standing_id TEXT    NOT NULL,
    name        TEXT    NOT NULL,
    binding     TEXT    NOT NULL,
    entry       TEXT    NOT NULL,
    paused      INTEGER NOT NULL CHECK (paused IN (0, 1)),
    revision    INTEGER NOT NULL,
    result      TEXT,
    result_at   INTEGER,
    PRIMARY KEY (athanor_id, standing_id),
    UNIQUE (athanor_id, name)
) STRICT;
