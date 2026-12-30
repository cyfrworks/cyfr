-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Which run of a person's ended first, whatever a clock says.
--
-- `ended_at` is a run's place among the ends of its athanor, given as its first
-- end is written down, whoever's rows say so by then: when it was, and after
-- every other whatever the clock says. The list of trees takes it over.
ALTER TABLE opus_live ADD COLUMN ended_at INTEGER;
UPDATE opus_live SET ended_at = kept_until - 600000 WHERE ended IS NOT NULL;
-- For the last of them.
CREATE INDEX opus_trees_ended ON opus_trees (athanor_id, ended_at);

-- `retries` is whether `due_at` is when what could not be done is tried again,
-- and no time the tree waits by itself: a clock that is set right leaves each no
-- longer than it is.
ALTER TABLE opus_trees ADD COLUMN retries INTEGER NOT NULL DEFAULT 0;
-- For the times that a clock which was ahead gave.
DROP INDEX opus_trees_ahead;
CREATE INDEX opus_trees_ahead ON opus_trees (state, retries, due_at);
