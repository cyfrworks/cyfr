-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The home's last record as a run was asked for. Where its person's account
-- was closed after that (`sanctum_people.closed_after`) nothing of it goes on,
-- whoever read the account since. An attempt that is there as a home is updated
-- is an earlier opening's, and goes on no more.
ALTER TABLE opus_live ADD COLUMN record INTEGER NOT NULL DEFAULT 0;
