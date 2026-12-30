-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The revision of what its person set a schedule or a feed to, or paused it
-- at, of those their athanor gives (`opus_definitions`). What was here before
-- is at the first, which no other of its name is given.
ALTER TABLE opus_schedules ADD COLUMN defined INTEGER NOT NULL DEFAULT 1;
ALTER TABLE opus_feeds ADD COLUMN defined INTEGER NOT NULL DEFAULT 1;

INSERT INTO opus_definitions (athanor_id, revision)
SELECT athanor_id, 1 FROM (
    SELECT athanor_id FROM opus_schedules UNION SELECT athanor_id FROM opus_feeds
) WHERE athanor_id NOT IN (SELECT athanor_id FROM opus_definitions);
