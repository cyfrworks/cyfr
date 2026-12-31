-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- A restore suspends each device it puts out, whichever way that came to the
-- home: it waits for its person, once their account was read since. An
-- installation is suspended with the device that came through it.
ALTER TABLE sanctum_devices ADD COLUMN suspended INTEGER NOT NULL DEFAULT 0;
ALTER TABLE sanctum_devices ADD COLUMN unread INTEGER NOT NULL DEFAULT 0;
UPDATE sanctum_devices SET unread = put_out;
UPDATE sanctum_devices SET suspended = 1
    WHERE put_out = 1 AND device_kid IN (SELECT device_kid FROM sanctum_link_peers WHERE state = 'suspended');
ALTER TABLE sanctum_link_peers DROP COLUMN unread;
