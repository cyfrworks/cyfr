-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The run that returned what a feed keeps: whether its last run did is known by
-- that, and by no clock. What was here before is told by when it was kept.
ALTER TABLE opus_feeds ADD COLUMN result_run TEXT;
UPDATE opus_feeds SET result_run = last_run WHERE result_at >= last_at;
