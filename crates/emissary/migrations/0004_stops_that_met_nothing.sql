-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Each `/stop` of a chat that was refused, or came before the chat had a
-- thread, by the key of its message, for as long as its platform may deliver
-- that again: what began since is not what it was for. Any other is among the
-- home's decisions.
CREATE TABLE emissary_idle_stops (
    message TEXT    NOT NULL PRIMARY KEY,
    until   INTEGER NOT NULL
) STRICT;
