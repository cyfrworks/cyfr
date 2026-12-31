-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The programs a person runs and the servers of tools they connected.

-- `folder_id` is the folder it keeps, by the name the backends service knows
-- it by. Another one is another folder. None for a program that keeps none.
CREATE TABLE opus_programs (
    athanor_id TEXT    NOT NULL,
    name       TEXT    NOT NULL,
    -- What the backends service knows it by.
    server_id  TEXT    NOT NULL,
    way        TEXT    NOT NULL CHECK (way IN ('terminal', 'mcp', 'brain', 'browser')),
    definition TEXT    NOT NULL,
    revision   INTEGER NOT NULL,
    epoch      INTEGER NOT NULL,
    folder_id  TEXT,
    -- What the service was given of its person's vault for a version of it, by
    -- its epoch: each credential's revision, and until when its token is good,
    -- as JSON.
    shown      TEXT,
    -- How often in a row it ended by its own fault, when it did last, and how
    -- often it ever did.
    faults     INTEGER NOT NULL,
    faulted_at INTEGER NOT NULL,
    fault_no   INTEGER NOT NULL,
    call_key   TEXT,
    PRIMARY KEY (athanor_id, name),
    UNIQUE (athanor_id, server_id)
) STRICT;

CREATE UNIQUE INDEX opus_programs_called ON opus_programs (athanor_id, call_key);

-- A session of a program, by the way it is used. `generation` is of whoever
-- holds it: one that was taken over is the last holder's no more. `epoch` is
-- its program's as it opened: one that the program has moved past is not its
-- own any more. `fault_no` is its program's as it opened, too. `ended_no`
-- numbers those that ended in the order they did, whatever the clock says.
CREATE TABLE opus_sessions (
    athanor_id  TEXT    NOT NULL,
    session_id  TEXT    NOT NULL,
    server_id   TEXT    NOT NULL,
    way         TEXT    NOT NULL CHECK (way IN ('terminal', 'mcp', 'brain', 'browser')),
    generation  INTEGER NOT NULL,
    epoch       INTEGER NOT NULL,
    folder_id   TEXT,
    state       TEXT    NOT NULL CHECK (state IN ('opening', 'open', 'ended')),
    reason      TEXT,
    call_key    TEXT,
    opened_at   INTEGER NOT NULL,
    fault_no    INTEGER NOT NULL,
    ended_no    INTEGER,
    PRIMARY KEY (athanor_id, session_id)
) STRICT;

CREATE INDEX opus_sessions_of_a_program ON opus_sessions (athanor_id, server_id, session_id);
CREATE UNIQUE INDEX opus_sessions_called ON opus_sessions (athanor_id, call_key);

-- The sessions that are open or that the backends service is still to be told
-- to end, by their own id, for whoever settles them with nobody's rows
-- entered: whose each is, and the process it is asked for as. `opening` is
-- the generation of the home that asks, and `lifetime` the name the process
-- has before it is asked for: without one nothing was asked for yet. `ended`
-- is how one ended, and `written` whether its athanor's rows say so. It goes
-- with its athanor (`opus.purge`).
CREATE TABLE opus_attached (
    session_id  TEXT    NOT NULL PRIMARY KEY,
    athanor_id  TEXT    NOT NULL,
    person_id   TEXT    NOT NULL,
    standing_id TEXT,
    server_id   TEXT    NOT NULL,
    generation  INTEGER NOT NULL,
    epoch       INTEGER NOT NULL,
    opening     INTEGER NOT NULL,
    folder_id   TEXT,
    process_key TEXT    NOT NULL,
    mode        TEXT    NOT NULL CHECK (mode IN ('run', 'terminal')),
    lifetime    TEXT,
    ended       TEXT,
    written     INTEGER NOT NULL CHECK (written IN (0, 1)),
    close_owed  INTEGER NOT NULL CHECK (close_owed IN (0, 1))
) STRICT;

CREATE INDEX opus_attached_of_an_athanor ON opus_attached (athanor_id);

-- Every folder a program keeps, by its own id. What the backends service has
-- and this does not name is kept by nobody any more, and is owed its removal
-- until the service has it no more. It goes with its athanor (`opus.purge`).
CREATE TABLE opus_folders (
    folder_id  TEXT NOT NULL PRIMARY KEY,
    athanor_id TEXT NOT NULL
) STRICT;

CREATE INDEX opus_folders_of_an_athanor ON opus_folders (athanor_id);

-- `reached` is how it is reached and `patterns` which of its tools it may
-- offer, both as JSON. `tools_digest` is of all it last said it offers.
-- `ask_id` is what it is asked by with nobody there, held at its `revision`.
CREATE TABLE opus_tool_servers (
    athanor_id   TEXT    NOT NULL,
    name         TEXT    NOT NULL,
    ask_id       TEXT    NOT NULL,
    reached      TEXT    NOT NULL,
    patterns     TEXT,
    revision     INTEGER NOT NULL,
    state        TEXT    NOT NULL CHECK (state IN ('unasked', 'connected', 'failing')),
    reason       TEXT,
    tools_digest TEXT,
    -- Which program last answered, or did not, for one that is a program.
    answered_by  TEXT,
    call_key     TEXT,
    PRIMARY KEY (athanor_id, name),
    UNIQUE (athanor_id, ask_id)
) STRICT;

CREATE UNIQUE INDEX opus_tool_servers_called ON opus_tool_servers (athanor_id, call_key);

-- What each of them offers, as it last declared it. All but `digest` is an
-- outsider's text.
CREATE TABLE opus_tools (
    athanor_id   TEXT NOT NULL,
    server       TEXT NOT NULL,
    tool         TEXT NOT NULL,
    description  TEXT,
    input_schema TEXT NOT NULL,
    digest       TEXT NOT NULL,
    PRIMARY KEY (athanor_id, server, tool)
) STRICT;

-- When each server is asked again what it offers, for whoever asks with
-- nobody's rows entered. One that nobody uses is due at no time. It goes
-- with its athanor (`opus.purge`).
CREATE TABLE opus_tool_asks (
    ask_id     TEXT    NOT NULL PRIMARY KEY,
    athanor_id TEXT    NOT NULL,
    person_id  TEXT    NOT NULL,
    revision   INTEGER NOT NULL,
    used_at    INTEGER NOT NULL,
    asked_at   INTEGER,
    due_at     INTEGER,
    failed     INTEGER NOT NULL
) STRICT;

CREATE INDEX opus_tool_asks_due ON opus_tool_asks (due_at);
CREATE INDEX opus_tool_asks_of_an_athanor ON opus_tool_asks (athanor_id);
