-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What a chat is still to be told of an item it was told already, as far as
-- its cursor says: the whole item, which reached nobody, or only that there is
-- something to read in CYFR. It holds nothing anyone wrote.
CREATE TABLE emissary_bridge_owed (
    channel  TEXT    NOT NULL,
    thread   TEXT    NOT NULL,
    seq      INTEGER NOT NULL,
    is_whole INTEGER NOT NULL CHECK (is_whole IN (0, 1)),
    PRIMARY KEY (channel, thread, seq)
) STRICT;
