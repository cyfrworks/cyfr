-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The digest of what a call was asked with is there where the call holds its
-- key, and is what says so: by it the same call is told from another one. Each
-- call that holds a key keeps it, so that one made again is known by its row.
-- Of any other, a refused one among them, nobody reads it, and a short secret
-- could be guessed from it. Nobody reads how large a call or its answer was.
ALTER TABLE sanctum_decisions ADD COLUMN held TEXT;
UPDATE sanctum_decisions SET held = digest WHERE keyed = 1;
DROP INDEX sanctum_decisions_by_key;
ALTER TABLE sanctum_decisions DROP COLUMN digest;
ALTER TABLE sanctum_decisions DROP COLUMN keyed;
ALTER TABLE sanctum_decisions DROP COLUMN bytes;
ALTER TABLE sanctum_decisions DROP COLUMN answer_bytes;
ALTER TABLE sanctum_decisions RENAME COLUMN held TO digest;
CREATE UNIQUE INDEX sanctum_decisions_by_key ON sanctum_decisions (person_id, idem)
    WHERE digest IS NOT NULL;
