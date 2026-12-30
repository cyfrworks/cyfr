-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- `room_from` is since when room is to be made for a person and was not, as the
-- home had just opened and did not know who read what. It is none once they
-- store no more than they may, or the home knows.
ALTER TABLE opus_usage_athanors ADD COLUMN room_from INTEGER;

-- For the last of a person's trees to end: the next one ends after it, whatever
-- the clock says by then.
CREATE INDEX opus_trees_ended ON opus_trees (athanor_id, ended_at);
