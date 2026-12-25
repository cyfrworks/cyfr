-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Where each paired chat stands: the platform's own place in its queue, or
-- none before its first message, and the last item of the thread's stream
-- that was sent out. It holds nothing anyone wrote.
CREATE TABLE emissary_bridge_cursors (
    channel  TEXT    NOT NULL PRIMARY KEY,
    "offset" TEXT,
    seq      INTEGER NOT NULL
) STRICT;
