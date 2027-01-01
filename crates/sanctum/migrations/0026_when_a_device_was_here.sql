-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- When a device was last connected, by which its person tells two of one name
-- apart. Of one that has not connected since, it is when it came to stand as it
-- does.
ALTER TABLE sanctum_devices ADD COLUMN here_at INTEGER NOT NULL DEFAULT 0;
UPDATE sanctum_devices SET here_at = at;
