-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The home's setup token, and the installations the link lets through.
-- Both tables are Sanctum's alone.

-- One row, of id 1: the digest of the one setup token there is, and when it
-- was spent. A home that was given no token has no row.
CREATE TABLE sanctum_setup (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    token_hash TEXT NOT NULL,
    -- None while it waits for whoever opens it.
    spent_at INTEGER,
    at INTEGER NOT NULL
) STRICT;

-- An installation of the CYFR application that came in through the link, by
-- the tunnel key it made for this home, and whose it is. One a device said
-- hello through stands for as long as that device is let in. A declared
-- restore suspends every one.
CREATE TABLE sanctum_link_peers (
    tunnel_key TEXT PRIMARY KEY,
    person_id TEXT NOT NULL REFERENCES sanctum_people (person_id),
    device_kid TEXT REFERENCES sanctum_devices (device_kid),
    state TEXT NOT NULL CHECK (state IN ('standing', 'suspended')),
    at INTEGER NOT NULL
) STRICT;
CREATE INDEX sanctum_link_peers_by_person ON sanctum_link_peers (person_id);
CREATE INDEX sanctum_link_peers_by_device ON sanctum_link_peers (device_kid);
