-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What a person did with a control of a canvas is said by the home, and a
-- message says what its person points at with it.
CREATE TABLE aqua_messages_next (
    scope_id TEXT NOT NULL,
    thread_id TEXT NOT NULL,
    seq INTEGER NOT NULL,
    message_id TEXT NOT NULL,
    -- Who said it, whose Aqua did, or whose thread the home said it in.
    person_id TEXT NOT NULL,
    -- What said it for them, when they were not there: a paired chat, or
    -- the schedule or webhook that fired.
    standing_id TEXT,
    author TEXT NOT NULL CHECK (author IN ('person', 'aqua', 'home')),
    -- The one of the crew that said it, of Aqua's.
    member TEXT,
    body TEXT NOT NULL,
    -- The turn it was said in, for Aqua's.
    turn_id TEXT,
    -- Everything it was written from, as JSON.
    source_scopes TEXT NOT NULL,
    -- Where it came in: a screen, a chat, a schedule, a webhook, a card, a
    -- page, a canvas or a turn.
    surface TEXT NOT NULL CHECK (
        surface IN ('session', 'chat', 'schedule', 'webhook', 'card', 'page', 'canvas', 'turn')
    ),
    -- The shared thread a question to one's own Aqua was asked beside.
    beside TEXT,
    -- What its person points at with it, as `prima::canvas::Pointing` in
    -- JSON: on the canvas of the thread they named, which is the one in
    -- `beside` where they said it aside.
    pointing TEXT,
    -- The key its person sent it under.
    idem TEXT,
    at INTEGER NOT NULL,
    PRIMARY KEY (scope_id, thread_id, seq),
    UNIQUE (scope_id, message_id),
    UNIQUE (scope_id, person_id, idem),
    CHECK ((author = 'aqua') = (turn_id IS NOT NULL))
) STRICT;

INSERT INTO aqua_messages_next (
    scope_id, thread_id, seq, message_id, person_id, standing_id, author, member, body, turn_id,
    source_scopes, surface, beside, idem, at
)
SELECT scope_id, thread_id, seq, message_id, person_id, standing_id, author, member, body, turn_id,
    source_scopes, surface, beside, idem, at
FROM aqua_messages;

CREATE TABLE aqua_attachments_next (
    scope_id TEXT NOT NULL,
    message_id TEXT NOT NULL,
    place INTEGER NOT NULL,
    name TEXT NOT NULL,
    media_type TEXT NOT NULL,
    size INTEGER NOT NULL,
    digest TEXT NOT NULL,
    holder TEXT NOT NULL,
    PRIMARY KEY (scope_id, message_id, place),
    FOREIGN KEY (scope_id, message_id) REFERENCES aqua_messages_next (scope_id, message_id)
) STRICT, WITHOUT ROWID;

INSERT INTO aqua_attachments_next (
    scope_id, message_id, place, name, media_type, size, digest, holder
)
SELECT scope_id, message_id, place, name, media_type, size, digest, holder
FROM aqua_attachments;

DROP TABLE aqua_attachments;
DROP TABLE aqua_messages;
ALTER TABLE aqua_messages_next RENAME TO aqua_messages;
ALTER TABLE aqua_attachments_next RENAME TO aqua_attachments;

-- The picture a step looked at, as `aqua_core::Picture` in JSON: where it is
-- and which it was, and none of its bytes.
ALTER TABLE aqua_steps ADD COLUMN picture TEXT;

-- A turn's state says which thread it is of.
UPDATE aqua_turns SET state = '{"thread":"' || thread_id || '",' || substr(state, 2);
