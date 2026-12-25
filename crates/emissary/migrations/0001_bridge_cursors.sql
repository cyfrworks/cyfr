-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Where each chat stands: the platform's own place in its queue, or none
-- before its first message; the thread its person last wrote in from there;
-- and the last item of that thread that was sent out. Each thread counts its
-- items from 1. It holds nothing anyone wrote.
CREATE TABLE emissary_bridge_cursors (
    channel  TEXT    NOT NULL PRIMARY KEY,
    "offset" TEXT,
    thread   TEXT,
    seq      INTEGER NOT NULL
) STRICT;
