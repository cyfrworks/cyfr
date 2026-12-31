-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- A tile is what a person's Aqua puts in a thread. A card is what the home
-- asks its person on.
ALTER TABLE aqua_cards RENAME TO aqua_tiles;
ALTER TABLE aqua_tiles RENAME COLUMN card_id TO tile_id;
UPDATE aqua_tiles
SET tile_id = replace(tile_id, 'tcd_', 'til_'),
    inside = replace(inside, 'tcd_', 'til_'),
    follows = replace(follows, 'tcd_', 'til_');

-- What a person lets one of their crew use has the operation by its name.
UPDATE aqua_crew_revisions SET tools = replace(tools, '"card.list"', '"tile.list"')
WHERE tools IS NOT NULL;

-- What a turn decided, each committed before it is done.
CREATE TABLE aqua_steps_next (
    athanor_id TEXT NOT NULL,
    turn_id TEXT NOT NULL,
    seq INTEGER NOT NULL,
    decision TEXT NOT NULL CHECK (decision IN (
        'call_brain', 'call_tool', 'post_message', 'say_aloud', 'put_tiles',
        'write_frame_state', 'request_scope_card', 'wait', 'end_turn'
    )),
    -- The brain's name for a call. What it is of is in the turn's state.
    call_id TEXT,
    -- The key it is done under, however often it is tried.
    idem TEXT NOT NULL,
    -- The run it started.
    run_id TEXT,
    -- The card it was answered with, which its call waits at.
    card_id TEXT,
    -- The picture it looked at, as `aqua_core::Picture` in JSON: where it is
    -- and which it was, and none of its bytes.
    picture TEXT,
    -- Whether its call was handed out, written before it goes: one that is
    -- made again after that may have been done, whatever a clock says.
    handed_out INTEGER NOT NULL DEFAULT 0,
    -- `dropped` is one the turn ended before, and `uncertain` one nobody
    -- knows the end of: it is not done again.
    outcome TEXT NOT NULL CHECK (outcome IN ('pending', 'done', 'dropped', 'uncertain')),
    at INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, turn_id, seq),
    FOREIGN KEY (athanor_id, turn_id) REFERENCES aqua_turns (athanor_id, turn_id)
) STRICT, WITHOUT ROWID;

INSERT INTO aqua_steps_next (
    athanor_id, turn_id, seq, decision, call_id, idem, run_id, card_id, picture, handed_out,
    outcome, at
)
SELECT athanor_id, turn_id, seq, iif(decision = 'put_cards', 'put_tiles', decision), call_id,
    idem, run_id, card_id, picture, handed_out, outcome, at
FROM aqua_steps;

DROP TABLE aqua_steps;
ALTER TABLE aqua_steps_next RENAME TO aqua_steps;

CREATE INDEX aqua_steps_card ON aqua_steps (athanor_id, card_id) WHERE card_id IS NOT NULL;

-- A turn that was going on as the home was closed is over: what it was about
-- to do is in the words of before. It ends as one that nobody carries on does
-- (`StopReason::Abandoned`), and a run it started stays as it is. Its row goes
-- on until the home that opens takes it up, which finds it ended, frees its
-- thread and says so to whoever hears of an end (`Turns::recover`).
UPDATE aqua_steps SET outcome = 'dropped'
WHERE outcome = 'pending' AND turn_id IN (SELECT t.turn_id FROM aqua_turns t WHERE t.live = 1);
INSERT INTO aqua_steps (athanor_id, turn_id, seq, decision, idem, outcome, at)
SELECT s.athanor_id, s.turn_id, max(s.seq) + 1, 'end_turn', s.turn_id || ':' || (max(s.seq) + 1),
    'done', max(s.at)
FROM aqua_steps s JOIN aqua_turns t ON t.athanor_id = s.athanor_id AND t.turn_id = s.turn_id
WHERE t.live = 1
GROUP BY s.athanor_id, s.turn_id;
UPDATE aqua_turns
SET state = '{"phase":{"ended":"stopped"},"thread":"' || thread_id
    || '","thread_kind":"' || json_extract(state, '$.thread_kind')
    || '","beside":' || ifnull('"' || beside || '"', 'null')
    || ',"watched":' || json_type(state, '$.watched')
    || ',"offered":[],"read_scopes":' || read_scopes
    || ',"pending":[],"held":null,"budget":' || json_extract(state, '$.budget')
    || ',"transcript":[],"saying":"","answering":false}'
WHERE live = 1;

CREATE TABLE aqua_messages_next (
    scope_id TEXT NOT NULL,
    thread_id TEXT NOT NULL,
    seq INTEGER NOT NULL,
    message_id TEXT NOT NULL,
    -- Who said it, whose Aqua did, or whose thread the home said it in.
    person_id TEXT NOT NULL,
    -- What said it for them, when they were not there: a paired chat, or
    -- the schedule or webhook that fired; and by which revision of itself.
    standing_id TEXT,
    standing_rev INTEGER,
    author TEXT NOT NULL CHECK (author IN ('person', 'aqua', 'home')),
    -- The one of the crew that said it, of Aqua's.
    member TEXT,
    body TEXT NOT NULL,
    -- The turn it was said in, for Aqua's.
    turn_id TEXT,
    -- Everything it was written from, as JSON.
    source_scopes TEXT NOT NULL,
    -- Where it came in: a screen, a chat, a schedule, a webhook, a tile, a
    -- page, a canvas or a turn.
    surface TEXT NOT NULL CHECK (
        surface IN ('session', 'chat', 'schedule', 'webhook', 'tile', 'page', 'canvas', 'turn')
    ),
    -- The shared thread a question to one's own Aqua was asked beside.
    beside TEXT,
    -- What its person points at with it, as `prima::canvas::Pointing` in
    -- JSON: on the canvas of the thread they named, which is the one in
    -- `beside` where they said it aside.
    pointing TEXT,
    -- How far the clock of whoever sent it to their Aqua is from UTC, in
    -- minutes, where that is known.
    zone INTEGER,
    -- The key its person sent it under.
    idem TEXT,
    at INTEGER NOT NULL,
    -- Whether it was said by something that has to wait, and is still to be
    -- answered in its place, though what was said after it is.
    waits INTEGER NOT NULL DEFAULT 0,
    -- The place among the home's records of what asked for it, which says
    -- whether an account was closed since. None is before every one.
    record INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (scope_id, thread_id, seq),
    UNIQUE (scope_id, message_id),
    UNIQUE (scope_id, person_id, idem),
    CHECK ((author = 'aqua') = (turn_id IS NOT NULL))
) STRICT;

-- What the home itself told an Aqua of its tiles where that was too long to
-- tell whole has no word of anyone else's: which they are, and what reads them.
INSERT INTO aqua_messages_next (
    scope_id, thread_id, seq, message_id, person_id, standing_id, standing_rev, author, member,
    body, turn_id, source_scopes, surface, beside, pointing, zone, idem, at, waits, record
)
SELECT scope_id, thread_id, seq, message_id, person_id, standing_id, standing_rev, author, member,
    iif(author = 'home' AND surface = 'card' AND body GLOB '*Read what they say with card.list.',
        replace(replace(substr(body, 1, length(body) - 10), ' C', ' T'), '/C', '/T') || 'tile.list.',
        body),
    turn_id, source_scopes, iif(surface = 'card', 'tile', surface), beside, pointing, zone, idem,
    at, waits, record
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
