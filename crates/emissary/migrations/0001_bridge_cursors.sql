-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- How far each bot's queue was taken, in the platform's own words. A platform
-- keeps one queue for a bot, whichever of its chats a message is from.
CREATE TABLE emissary_bot_cursors (
    bot      TEXT NOT NULL PRIMARY KEY,
    "offset" TEXT NOT NULL
) STRICT;

-- How far each chat was told: the thread its person last wrote in from there,
-- and the last item of that thread that was sent out. Each thread counts its
-- items from 1. Neither table holds anything anyone wrote.
CREATE TABLE emissary_bridge_cursors (
    channel TEXT    NOT NULL PRIMARY KEY,
    thread  TEXT    NOT NULL,
    seq     INTEGER NOT NULL
) STRICT;
