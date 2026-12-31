-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What a schedule and a feed were written from, as a JSON list: every scope
-- that a turn which set them had read by then, and none for what a person set
-- themselves. A note that was said has its schedule's. One that was here
-- before counts as written from its person's own athanor, which whoever finds
-- it here has read by that.
ALTER TABLE opus_schedules ADD COLUMN source_scopes TEXT NOT NULL DEFAULT '[]';
ALTER TABLE opus_feeds ADD COLUMN source_scopes TEXT NOT NULL DEFAULT '[]';
ALTER TABLE opus_notes ADD COLUMN source_scopes TEXT NOT NULL DEFAULT '[]';
