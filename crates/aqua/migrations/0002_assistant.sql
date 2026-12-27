-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- A thread of a person's own has a title, may be put away, and may be with
-- one of the crew. Its page is Compendium's, kept by the thread's id.
ALTER TABLE aqua_threads ADD COLUMN title TEXT NOT NULL DEFAULT '';
ALTER TABLE aqua_threads ADD COLUMN archived INTEGER NOT NULL DEFAULT 0;
ALTER TABLE aqua_threads ADD COLUMN member TEXT;
-- The key it was made under.
ALTER TABLE aqua_threads ADD COLUMN idem TEXT;
CREATE UNIQUE INDEX aqua_threads_made ON aqua_threads (athanor_id, idem) WHERE idem IS NOT NULL;

-- A message is a person's, their Aqua's, or the home's: what a schedule or a
-- webhook says when it fires, what was done with cards, and what a page says.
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
    -- page or a turn.
    surface TEXT NOT NULL
        CHECK (surface IN ('session', 'chat', 'schedule', 'webhook', 'card', 'page', 'turn')),
    -- The shared thread a question to one's own Aqua was asked beside.
    beside TEXT,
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
SELECT scope_id, thread_id, seq, message_id, person_id, standing_id, author, NULL, body, turn_id,
    source_scopes,
    CASE WHEN author = 'aqua' THEN 'turn' WHEN standing_id IS NULL THEN 'session' ELSE 'chat' END,
    NULL, idem, at
FROM aqua_messages;

DROP TABLE aqua_messages;
ALTER TABLE aqua_messages_next RENAME TO aqua_messages;

-- What a turn goes on under and for: the one of the crew that answers, the
-- standing that asked, the shared thread it was asked beside, what it drew
-- on, why it ended, and the session of a program that thinks for it. `fence`
-- is of whoever carries it on, and rises when another takes it over.
ALTER TABLE aqua_turns ADD COLUMN member TEXT;
ALTER TABLE aqua_turns ADD COLUMN standing_id TEXT;
ALTER TABLE aqua_turns ADD COLUMN beside TEXT;
ALTER TABLE aqua_turns ADD COLUMN read_scopes TEXT NOT NULL DEFAULT '[]';
ALTER TABLE aqua_turns ADD COLUMN ended TEXT;
ALTER TABLE aqua_turns ADD COLUMN brain_session TEXT;
-- The posts of that session nobody knows its program to have answered, as a
-- JSON list. The start that goes on with the session names them.
ALTER TABLE aqua_turns ADD COLUMN brain_posts TEXT NOT NULL DEFAULT '[]';
-- The place in its thread up to which that session was told what was said
-- there, and the first of what this turn began with that it was not told:
-- what a turn that goes on with the session tells it before its question.
ALTER TABLE aqua_turns ADD COLUMN brain_heard INTEGER NOT NULL DEFAULT 0;
ALTER TABLE aqua_turns ADD COLUMN brain_unheard INTEGER NOT NULL DEFAULT 0;
-- The revisions of the soul, the rules and the member it began with, as a
-- JSON list. 0 is one that was not written then.
ALTER TABLE aqua_turns ADD COLUMN crew_revisions TEXT NOT NULL DEFAULT '[0,0,0]';
-- The call a card it ended at was settled for, and how, until it goes on.
ALTER TABLE aqua_turns ADD COLUMN settled_call TEXT;
ALTER TABLE aqua_turns ADD COLUMN settled_allowed INTEGER;
-- The place in its thread at which its person stopped it. What was said up
-- to there begins no turn: it is told to the turn that answers what they
-- say next.
ALTER TABLE aqua_turns ADD COLUMN stopped_at INTEGER;

-- What a turn decided, each committed before it is done.
CREATE TABLE aqua_steps_next (
    athanor_id TEXT NOT NULL,
    turn_id TEXT NOT NULL,
    seq INTEGER NOT NULL,
    decision TEXT NOT NULL CHECK (decision IN (
        'call_brain', 'call_tool', 'post_message', 'say_aloud', 'put_cards',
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
    -- `dropped` is one the turn ended before, and `uncertain` one nobody
    -- knows the end of: it is not done again.
    outcome TEXT NOT NULL CHECK (outcome IN ('pending', 'done', 'dropped', 'uncertain')),
    at INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, turn_id, seq),
    FOREIGN KEY (athanor_id, turn_id) REFERENCES aqua_turns (athanor_id, turn_id)
) STRICT, WITHOUT ROWID;

INSERT INTO aqua_steps_next (
    athanor_id, turn_id, seq, decision, call_id, idem, run_id, card_id, outcome, at
)
SELECT athanor_id, turn_id, seq, decision, call_id, idem, run_id, NULL, outcome, at
FROM aqua_steps;

DROP TABLE aqua_steps;
ALTER TABLE aqua_steps_next RENAME TO aqua_steps;

CREATE INDEX aqua_steps_card ON aqua_steps (athanor_id, card_id) WHERE card_id IS NOT NULL;

-- How a card was settled before the step that waits at it said so: the
-- call that raised it was still being answered. The step takes it as it
-- lands.
CREATE TABLE aqua_settled (
    athanor_id TEXT NOT NULL,
    card_id TEXT NOT NULL,
    allowed INTEGER NOT NULL CHECK (allowed IN (0, 1)),
    at INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, card_id)
) STRICT, WITHOUT ROWID;

-- The turns that go on, for the home that opens again to find them: each
-- is its person's row, entered by the fence kept here.
CREATE TABLE aqua_live (
    turn_id TEXT NOT NULL PRIMARY KEY,
    athanor_id TEXT NOT NULL,
    person_id TEXT NOT NULL,
    thread_id TEXT NOT NULL,
    standing_id TEXT,
    -- The shared thread it was asked beside.
    beside TEXT,
    fence INTEGER NOT NULL
) STRICT, WITHOUT ROWID;

-- The crew: the soul (`aqua`), the rules, each member, and each file of a
-- scroll or a pack by its path. Each is at one revision.
CREATE TABLE aqua_crew (
    athanor_id TEXT NOT NULL,
    name TEXT NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('soul', 'rules', 'member', 'file')),
    revision INTEGER NOT NULL,
    retired INTEGER NOT NULL CHECK (retired IN (0, 1)),
    -- Whether a release that ships it no more retired it, and not its person.
    -- One that ships it again brings it back.
    dropped INTEGER NOT NULL DEFAULT 0 CHECK (dropped IN (0, 1)),
    -- The digest of what it shipped with, while a release brought it.
    shipped TEXT,
    -- The newer revision a release brought beside one its person changed.
    offered INTEGER,
    at INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, name),
    CHECK (dropped = 0 OR retired = 1)
) STRICT, WITHOUT ROWID;

-- What each was at every revision. None is ever changed.
CREATE TABLE aqua_crew_revisions (
    athanor_id TEXT NOT NULL,
    name TEXT NOT NULL,
    revision INTEGER NOT NULL,
    -- What a soul, the rules or a member is told.
    text TEXT,
    -- What a member may use, and what it thinks with, as JSON.
    tools TEXT,
    brain TEXT,
    -- A file's bytes.
    digest TEXT,
    holder TEXT,
    size INTEGER,
    -- Of all of it, to tell what its person changed from what shipped.
    content TEXT NOT NULL,
    at INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, name, revision),
    FOREIGN KEY (athanor_id, name) REFERENCES aqua_crew (athanor_id, name),
    CHECK ((digest IS NULL) = (holder IS NULL) AND (digest IS NULL) = (size IS NULL)),
    CHECK ((digest IS NULL) <> (text IS NULL))
) STRICT, WITHOUT ROWID;

-- A note keeps its number for good, so that no later note is ever taken for
-- it. One that was thrown away has no body and nothing it was written from
-- any more. Who kept it, in which turn, under which key and when stay.
CREATE TABLE aqua_notes (
    athanor_id TEXT NOT NULL,
    number INTEGER NOT NULL,
    gone INTEGER NOT NULL CHECK (gone IN (0, 1)),
    body TEXT NOT NULL,
    person_id TEXT NOT NULL,
    author TEXT NOT NULL CHECK (author IN ('person', 'aqua')),
    -- The turn that wrote it, for Aqua's.
    turn_id TEXT,
    source_scopes TEXT NOT NULL,
    idem TEXT,
    at INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, number),
    UNIQUE (athanor_id, idem),
    CHECK ((author = 'aqua') = (turn_id IS NOT NULL))
) STRICT, WITHOUT ROWID;

-- Thread cards: what a person's Aqua put in a thread, and what became of
-- each. `number` is the card's among its thread's, which it is called by, and
-- `seq` the place in the thread it was put at.
CREATE TABLE aqua_cards (
    scope_id TEXT NOT NULL,
    card_id TEXT NOT NULL,
    thread_id TEXT NOT NULL,
    number INTEGER NOT NULL,
    seq INTEGER NOT NULL,
    -- Whose Aqua put it there, in which of its turns.
    person_id TEXT NOT NULL,
    turn_id TEXT NOT NULL,
    kind TEXT NOT NULL,
    title TEXT NOT NULL,
    text TEXT NOT NULL,
    mark TEXT NOT NULL CHECK (mark IN ('open', 'done', 'dropped')),
    asks TEXT NOT NULL CHECK (asks IN ('none', 'one', 'many', 'words')),
    -- What may be picked, as a JSON list of texts.
    choices TEXT NOT NULL,
    -- The card of the same thread it is inside.
    inside TEXT,
    -- Those of the same thread it comes after, as a JSON list of ids.
    follows TEXT NOT NULL,
    -- What a page keeps on it, as JSON.
    params TEXT,
    -- The answer to what it asks now, which goes once it asks another thing:
    -- the places of what was picked, as a JSON list, and what was said.
    picked TEXT,
    words TEXT,
    answered_at INTEGER,
    dismissed_at INTEGER,
    -- When its mark left `open`.
    closed_at INTEGER,
    revision INTEGER NOT NULL,
    -- Everything it was written from, as JSON.
    source_scopes TEXT NOT NULL,
    made_at INTEGER NOT NULL,
    changed_at INTEGER NOT NULL,
    PRIMARY KEY (scope_id, card_id),
    UNIQUE (scope_id, thread_id, number),
    UNIQUE (scope_id, thread_id, seq),
    CHECK ((mark = 'open') = (closed_at IS NULL)),
    CHECK ((answered_at IS NULL) = (picked IS NULL) AND (answered_at IS NULL) = (words IS NULL)),
    CHECK (answered_at IS NULL OR asks <> 'none')
) STRICT, WITHOUT ROWID;

CREATE TABLE aqua_attachments (
    scope_id TEXT NOT NULL,
    message_id TEXT NOT NULL,
    place INTEGER NOT NULL,
    name TEXT NOT NULL,
    media_type TEXT NOT NULL,
    size INTEGER NOT NULL,
    digest TEXT NOT NULL,
    holder TEXT NOT NULL,
    PRIMARY KEY (scope_id, message_id, place),
    FOREIGN KEY (scope_id, message_id) REFERENCES aqua_messages (scope_id, message_id)
) STRICT, WITHOUT ROWID;

-- Where each of Aqua's consumers is in the outbox, and what one gave up on.
CREATE TABLE aqua_outbox_cursors (
    consumer TEXT    NOT NULL PRIMARY KEY,
    seq      INTEGER NOT NULL
) STRICT;

CREATE TABLE aqua_parked (
    consumer TEXT    NOT NULL,
    seq      INTEGER NOT NULL,
    at       INTEGER NOT NULL,
    PRIMARY KEY (consumer, seq)
) STRICT;
