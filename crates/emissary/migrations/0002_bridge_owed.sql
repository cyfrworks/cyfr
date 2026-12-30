-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What a chat is still owed of what it was told of: an item of a thread, by the
-- thread and its place there, or a card, whose place is 0. An item is here
-- while it is owed something, and a card for as long as it waits. The rest of a
-- message is what comes after the parts its platform took, of which there are
-- `taken`, and `text` is the digest of the whole: 0 and nothing for any other.
-- Neither table holds anything anyone wrote.
CREATE TABLE emissary_bridge_owed (
    channel TEXT    NOT NULL,
    said    TEXT    NOT NULL,
    seq     INTEGER NOT NULL,
    owed    TEXT    NOT NULL CHECK (owed IN ('nothing', 'notice', 'rest', 'whole')),
    taken   INTEGER NOT NULL,
    text    TEXT    NOT NULL,
    PRIMARY KEY (channel, said, seq)
) STRICT;

-- The messages a platform took and may still say it did not deliver, by its own
-- ids of them, until it says that they arrived or until `until`. `wrote` is
-- when the chat's person had written last by then, as the home counts it.
CREATE TABLE emissary_bridge_sent (
    channel   TEXT    NOT NULL,
    message   TEXT    NOT NULL,
    said      TEXT    NOT NULL,
    seq       INTEGER NOT NULL,
    is_whole  INTEGER NOT NULL CHECK (is_whole IN (0, 1)),
    is_notice INTEGER NOT NULL CHECK (is_notice IN (0, 1)),
    wrote     INTEGER NOT NULL,
    until     INTEGER NOT NULL,
    PRIMARY KEY (channel, message)
) STRICT;
