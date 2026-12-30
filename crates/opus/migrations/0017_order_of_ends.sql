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
