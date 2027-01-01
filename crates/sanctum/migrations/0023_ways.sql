-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- One row, of id 1: how the home is reached, as its devices were last told, and
-- when that last changed. A home that told nobody yet has no row, and neither
-- has one that was restored: that is a change too.
CREATE TABLE sanctum_ways (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    -- Where a browser opens it, the first to take first: JSON.
    addresses TEXT NOT NULL,
    -- Its link, where that is on and was ever brought. Whoever has it can knock.
    link TEXT,
    at INTEGER NOT NULL
) STRICT;
