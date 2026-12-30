-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What each person is called: the name their account holds at the registry
-- beside its directory, as the home last read it there. None for an account
-- that held none then, and for one the registry never answered of. A name
-- says who somebody is to whoever reads it, and gives nobody anything.
CREATE TABLE sanctum_names (
    person_id TEXT PRIMARY KEY REFERENCES sanctum_people (person_id),
    name TEXT,
    -- When the registry last answered of it. None while it never has.
    read_at INTEGER,
    -- When it was last asked, whether or not it answered.
    asked_at INTEGER NOT NULL
) STRICT;
