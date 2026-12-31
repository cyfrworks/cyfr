-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- A device keeps the name its person let it in by. What it calls itself
-- since is told beside that, where it is another.
ALTER TABLE sanctum_devices ADD COLUMN calls_itself TEXT;

-- A restore suspends the installation a device came through. The device waits
-- there for its person, once their account was read since. One that no device
-- came through is nobody's.
ALTER TABLE sanctum_link_peers ADD COLUMN unread INTEGER NOT NULL DEFAULT 0;
UPDATE sanctum_link_peers SET unread = 1 WHERE state = 'suspended';
DELETE FROM sanctum_link_peers WHERE state = 'suspended' AND device_kid IS NULL;

-- Its person lets a device that a restore put out back in with their passkey
-- alone. Of those an earlier one put out, their installations say which.
ALTER TABLE sanctum_devices ADD COLUMN put_out INTEGER NOT NULL DEFAULT 0;
UPDATE sanctum_devices SET put_out = 1
    WHERE device_kid IN (SELECT device_kid FROM sanctum_link_peers WHERE state = 'suspended');
