-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Whether a device was let in here, itself or as the computer whose place at the
-- link it came by, and its person has not sent it away since. Such a one keeps its
-- place where every key of its account is replaced.
ALTER TABLE sanctum_devices ADD COLUMN stood INTEGER NOT NULL DEFAULT 0;
UPDATE sanctum_devices SET stood = 1 WHERE state = 'admitted' OR suspended = 1;
