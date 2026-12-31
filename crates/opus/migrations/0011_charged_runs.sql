-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The home's list of trees again, with what is charged for each and when it
-- may go.
--
-- `said` is how many bytes of events the tree has stored. `due_at` is when it
-- is looked at next: 0 where it waits for nothing, and none while its root goes
-- on. One that is `over` waits until nobody has its end to read any more, one
-- that is `told` for whoever may still come for what they were told of, one that
-- was `read` for its time, and one that is `going` is deleted piece by piece:
-- nobody is told of it from then on. A row goes with the last of its tree, or
-- with its athanor (`opus.purge`).
--
-- `ended_at` is when its root ended: of those that may go before their time the
-- one that ended first goes first. `kept_until` is when that time is up, from
-- when nobody had its end to read on. `counted` is how many bytes are kept of
-- it, as far as they are counted, which takes as many commits as it needs:
-- `at_run` is the run that is at, and `at_seq` the last event of that run it
-- has.
CREATE TABLE opus_trees_next (
    root_id    TEXT    NOT NULL PRIMARY KEY,
    athanor_id TEXT    NOT NULL,
    said       INTEGER NOT NULL,
    state      TEXT    NOT NULL CHECK (state IN ('open', 'over', 'told', 'read', 'going')),
    due_at     INTEGER,
    ended_at   INTEGER,
    kept_until INTEGER,
    counted    INTEGER NOT NULL DEFAULT 0,
    at_run     TEXT    NOT NULL DEFAULT '',
    at_seq     INTEGER NOT NULL DEFAULT 0,
    CHECK ((state = 'open') = (due_at IS NULL)),
    CHECK ((state = 'open') = (ended_at IS NULL)),
    CHECK (kept_until IS NOT NULL OR state NOT IN ('told', 'read'))
) STRICT;

-- One that was read is counted first, and has its time anew. What is going goes
-- on.
INSERT INTO opus_trees_next (root_id, athanor_id, said, state, due_at, ended_at)
SELECT t.root_id, t.athanor_id, t.said,
    CASE t.state WHEN 'read' THEN 'over' ELSE t.state END,
    CASE t.state WHEN 'read' THEN 0 ELSE t.due_at END,
    CASE WHEN t.state <> 'open' THEN coalesce(
        (SELECT coalesce(r.ended_at, r.started_at) FROM opus_runs r
            WHERE r.athanor_id = t.athanor_id AND r.run_id = t.root_id), 0) END
FROM opus_trees t;

DROP TABLE opus_trees;
ALTER TABLE opus_trees_next RENAME TO opus_trees;

CREATE INDEX opus_trees_due ON opus_trees (athanor_id, due_at);
-- For the times that a clock which was ahead gave.
CREATE INDEX opus_trees_ahead ON opus_trees (state, due_at);
-- For those that may go before their time.
CREATE INDEX opus_trees_read ON opus_trees (athanor_id, ended_at, root_id) WHERE state IN ('told', 'read');

-- What is kept of each tree of runs that is over, in bytes: what its runs were
-- called with, said and returned. It is counted once, charged to whoever's
-- they are, and given back as the tree begins to be deleted. `yields_bytes` is
-- all of it while the tree is `read`, and none before: so much gives way to
-- whoever's they are as they need the room.
CREATE TABLE opus_kept (
    athanor_id   TEXT    NOT NULL,
    root_id      TEXT    NOT NULL,
    stored_bytes INTEGER NOT NULL CHECK (stored_bytes >= 0),
    yields_bytes INTEGER NOT NULL CHECK (yields_bytes >= 0),
    PRIMARY KEY (athanor_id, root_id)
) STRICT;
