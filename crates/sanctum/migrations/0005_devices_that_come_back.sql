-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- A device keeps the name its person let it in by. What it calls itself
-- since is told beside that, where it is another.
ALTER TABLE sanctum_devices ADD COLUMN calls_itself TEXT;

-- When the home had last read the account of an installation's person by the
-- time a restore suspended it. It is a way back once that was read since.
ALTER TABLE sanctum_link_peers ADD COLUMN read_before INTEGER;
UPDATE sanctum_link_peers SET read_before =
    (SELECT read_at FROM sanctum_people p WHERE p.person_id = sanctum_link_peers.person_id)
    WHERE state = 'suspended';
