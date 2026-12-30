-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Every tree of runs the home keeps, by its root's id alone: whoever looks
-- after them has entered nobody's rows. It says whose a tree is and how far it
-- is with it, and nothing a run was given, asked or returned.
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
-- one that ended first goes first. `counted` is how many bytes are kept of it,
-- as far as they are counted, which takes as many commits as it needs: `at_run`
-- is the run that is at, and `at_seq` the last event of that run it has.
CREATE TABLE opus_trees (
    root_id    TEXT    NOT NULL PRIMARY KEY,
    athanor_id TEXT    NOT NULL,
    said       INTEGER NOT NULL,
    state      TEXT    NOT NULL CHECK (state IN ('open', 'over', 'told', 'read', 'going')),
    due_at     INTEGER,
    ended_at   INTEGER,
    counted    INTEGER NOT NULL DEFAULT 0,
    at_run     TEXT    NOT NULL DEFAULT '',
    at_seq     INTEGER NOT NULL DEFAULT 0,
    CHECK ((state = 'open') = (due_at IS NULL)),
    CHECK ((state = 'open') = (ended_at IS NULL))
) STRICT;

CREATE INDEX opus_trees_due ON opus_trees (athanor_id, due_at);
-- For the times that a clock which was ahead gave.
CREATE INDEX opus_trees_ahead ON opus_trees (state, due_at);
-- For those that may go before their time.
CREATE INDEX opus_trees_read ON opus_trees (athanor_id, ended_at, root_id) WHERE state = 'read';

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

-- `history` is the last run of an athanor that was looked at for a tree the
-- list above does not have, and none once every one was. A row that is added
-- begins before the first. `history_at` is when it is looked at next.
-- `tended_as` is the execution of its person's that looks after its runs: it
-- is set within the transaction that does, and never outside one.
ALTER TABLE opus_usage_athanors ADD COLUMN history TEXT DEFAULT '';
ALTER TABLE opus_usage_athanors ADD COLUMN history_at INTEGER NOT NULL DEFAULT 0;
ALTER TABLE opus_usage_athanors ADD COLUMN tended_as TEXT;
