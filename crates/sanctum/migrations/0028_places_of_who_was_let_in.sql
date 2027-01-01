-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Whether the computer whose installation it is was let in here, under whichever
-- key, and its person has not sent it away since. Such a one keeps its place where
-- every key of its account is replaced.
ALTER TABLE sanctum_link_peers ADD COLUMN was_let_in INTEGER NOT NULL DEFAULT 0;
UPDATE sanctum_link_peers SET was_let_in = 1
    WHERE device_kid IN (SELECT device_kid FROM sanctum_devices WHERE state = 'admitted' OR suspended = 1);
