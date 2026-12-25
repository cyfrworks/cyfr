-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- A person's own threads. A shared one is Sanctum's, and has no row here.
CREATE TABLE aqua_threads (
    athanor_id TEXT NOT NULL,
    thread_id TEXT NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('daily', 'workspace', 'crew')),
    -- Of a Daily one: days since 1970, in UTC.
    day INTEGER,
    at INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, thread_id),
    UNIQUE (athanor_id, day),
    CHECK ((kind = 'daily') = (day IS NOT NULL))
) STRICT, WITHOUT ROWID;

-- What was said in a thread, a person's own or a shared one. `seq` is its
-- place among everything that happened there, turns included.
CREATE TABLE aqua_messages (
    scope_id TEXT NOT NULL,
    thread_id TEXT NOT NULL,
    seq INTEGER NOT NULL,
    message_id TEXT NOT NULL,
    -- Who said it, or whose Aqua did.
    person_id TEXT NOT NULL,
    -- What said it for them, when they were not there: a paired chat.
    standing_id TEXT,
    author TEXT NOT NULL CHECK (author IN ('person', 'aqua')),
    body TEXT NOT NULL,
    -- The turn it was said in, for Aqua's.
    turn_id TEXT,
    -- Everything it was written from, as JSON.
    source_scopes TEXT NOT NULL,
    -- The key its person sent it under.
    idem TEXT,
    at INTEGER NOT NULL,
    PRIMARY KEY (scope_id, thread_id, seq),
    UNIQUE (scope_id, message_id),
    UNIQUE (scope_id, person_id, idem),
    CHECK ((author = 'aqua') = (turn_id IS NOT NULL))
) STRICT;

CREATE TABLE aqua_turns (
    athanor_id TEXT NOT NULL,
    turn_id TEXT NOT NULL,
    thread_id TEXT NOT NULL,
    person_id TEXT NOT NULL,
    -- The place of its last change of `shown`.
    seq INTEGER NOT NULL,
    -- The place of the last message it answers.
    asked INTEGER NOT NULL,
    -- Rises whenever anything of it is written: a step lands only at the
    -- fence it was opened at.
    fence INTEGER NOT NULL,
    live INTEGER NOT NULL CHECK (live IN (0, 1)),
    shown TEXT NOT NULL CHECK (shown IN ('working', 'waiting', 'answered', 'stopped', 'failed')),
    -- `aqua_core::TurnState`, as JSON.
    state TEXT NOT NULL,
    at INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, turn_id),
    UNIQUE (athanor_id, thread_id, seq),
    UNIQUE (athanor_id, thread_id, asked),
    FOREIGN KEY (athanor_id, thread_id) REFERENCES aqua_threads (athanor_id, thread_id)
) STRICT;

-- A thread has one turn at a time.
CREATE UNIQUE INDEX aqua_turns_live ON aqua_turns (athanor_id, thread_id) WHERE live = 1;

-- What a turn decided, each committed before it is done.
CREATE TABLE aqua_steps (
    athanor_id TEXT NOT NULL,
    turn_id TEXT NOT NULL,
    seq INTEGER NOT NULL,
    decision TEXT NOT NULL
        CHECK (decision IN ('call_brain', 'call_tool', 'post_message', 'end_turn')),
    -- The brain's name for a call. What it is of is in the turn's state.
    call_id TEXT,
    -- The key it is done under, however often it is tried.
    idem TEXT NOT NULL,
    -- The run it started.
    run_id TEXT,
    -- `dropped` is one the turn ended before. `leaving` is one that was
    -- being called just then: whatever that started is still to be ended.
    outcome TEXT NOT NULL CHECK (outcome IN ('pending', 'done', 'leaving', 'dropped')),
    at INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, turn_id, seq),
    FOREIGN KEY (athanor_id, turn_id) REFERENCES aqua_turns (athanor_id, turn_id)
) STRICT, WITHOUT ROWID;
