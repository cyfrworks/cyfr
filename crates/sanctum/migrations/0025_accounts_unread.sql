-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Whether an account was read since a restore is the account's, and not each
-- device's of its person: one that is new since goes by it as well.
ALTER TABLE sanctum_people ADD COLUMN unread INTEGER NOT NULL DEFAULT 0;
UPDATE sanctum_people SET unread = 1
    WHERE person_id IN (SELECT person_id FROM sanctum_devices WHERE unread = 1);
ALTER TABLE sanctum_devices DROP COLUMN unread;
-- Nothing else went by whether a restore had ever put a device out.
ALTER TABLE sanctum_devices DROP COLUMN put_out;
