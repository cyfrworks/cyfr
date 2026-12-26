-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What starts by itself: a schedule, a webhook and a feed, each by the id of
-- the standing it acts under. None keeps a right of its own, nor whether it
-- has one: `opus_due` and `opus_slugs` have a row for each that may start
-- something, and one that is paused or over has none.

-- `due` is when it is due and `starts` what it starts, each as JSON, and
-- `entry` the reagent that is, at no version.
CREATE TABLE opus_schedules (
    athanor_id  TEXT NOT NULL,
    standing_id TEXT NOT NULL,
    title       TEXT NOT NULL,
    due         TEXT NOT NULL,
    starts      TEXT NOT NULL,
    entry       TEXT,
    call_key    TEXT,
    PRIMARY KEY (athanor_id, standing_id)
) STRICT;

CREATE UNIQUE INDEX opus_schedules_called ON opus_schedules (athanor_id, call_key);

-- One fire of a schedule or a feed, once for each time it was due. It stands
-- for every time it was due from then until it was fired.
CREATE TABLE opus_fires (
    athanor_id  TEXT    NOT NULL,
    standing_id TEXT    NOT NULL,
    due_at      INTEGER NOT NULL,
    fired_at    INTEGER NOT NULL,
    run_id      TEXT,
    PRIMARY KEY (athanor_id, standing_id, due_at)
) STRICT;

CREATE INDEX opus_fires_in_order ON opus_fires (athanor_id, standing_id, fired_at);

-- When each is next due, by the standing alone: whoever looks for what is due
-- has entered nobody's rows. It goes with its athanor (`opus.purge`).
CREATE TABLE opus_due (
    standing_id TEXT    NOT NULL PRIMARY KEY,
    athanor_id  TEXT    NOT NULL,
    kind        TEXT    NOT NULL CHECK (kind IN ('schedule', 'feed')),
    due_at      INTEGER NOT NULL
) STRICT;

CREATE INDEX opus_due_first ON opus_due (due_at, standing_id);
CREATE INDEX opus_due_of_an_athanor ON opus_due (athanor_id);

-- `sent` is how a delivery says who sent it and which it is, as JSON.
CREATE TABLE opus_webhooks (
    athanor_id  TEXT NOT NULL,
    standing_id TEXT NOT NULL,
    slug        TEXT NOT NULL,
    title       TEXT NOT NULL,
    sent        TEXT NOT NULL,
    starts      TEXT NOT NULL,
    entry       TEXT,
    call_key    TEXT,
    PRIMARY KEY (athanor_id, standing_id)
) STRICT;

CREATE UNIQUE INDEX opus_webhooks_called ON opus_webhooks (athanor_id, call_key);

-- Which webhook an address is of, for whoever sends to it, who is nobody
-- here. It goes with its athanor (`opus.purge`).
CREATE TABLE opus_slugs (
    slug        TEXT NOT NULL PRIMARY KEY,
    athanor_id  TEXT NOT NULL,
    standing_id TEXT NOT NULL UNIQUE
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

CREATE INDEX opus_deliveries_in_order ON opus_deliveries (athanor_id, standing_id, received_at);

-- A feed. `binding` is feed.json's, `version` its reagent at the version it
-- runs, and `result` the last one that held to its shape, with its place
-- among all of the athanor's feeds.
CREATE TABLE opus_feeds (
    athanor_id  TEXT NOT NULL,
    standing_id TEXT NOT NULL,
    name        TEXT NOT NULL,
    binding     TEXT NOT NULL,
    entry       TEXT NOT NULL,
    version     TEXT NOT NULL,
    result      TEXT,
    revision    INTEGER,
    result_at   INTEGER,
    PRIMARY KEY (athanor_id, standing_id),
    UNIQUE (athanor_id, name)
) STRICT;

CREATE INDEX opus_feeds_in_order ON opus_feeds (athanor_id, revision);

-- The place of the last result any feed of an athanor kept, though that feed
-- be gone: the next has a place no other had.
CREATE TABLE opus_feed_results (
    athanor_id TEXT    NOT NULL,
    revision   INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, revision)
) STRICT;
