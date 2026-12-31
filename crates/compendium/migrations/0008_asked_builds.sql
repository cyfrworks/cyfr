-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The home's last record as a build was ordered. Where its person's account
-- was closed after that (`sanctum_people.closed_after`) the build ends and
-- stores nothing, whoever read the account since. An order that is there as a
-- home is updated came before all it records from then on.
ALTER TABLE compendium_orders ADD COLUMN record INTEGER NOT NULL DEFAULT 0;
