-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The runs of a home, each with the one attempt it has open, and what each
-- guarded call of one has come to.

-- A run's attempt: who answers for it, who holds it and until when, and how
-- it ended. It is the home's own row, found by the run's id before anyone's
-- rows are entered, and it says nothing a run was given or returned.
-- `opening` is the opening that gave it out, whose calls alone are its.
-- `closed_digest` is of the outcome its runner closed it with, and
-- `closed_answer` what that close was answered.
CREATE TABLE opus_attempts (
    run_id        TEXT    NOT NULL PRIMARY KEY,
    opening       TEXT    NOT NULL,
    person_id     TEXT    NOT NULL,
    standing_id   TEXT,
    fence         INTEGER NOT NULL,
    runner        TEXT,
    claim_until   INTEGER NOT NULL,
    lease_until   INTEGER NOT NULL,
    ended         TEXT CHECK (ended IN ('completed', 'failed', 'stopped', 'lapsed', 'uncertain')),
    refusal       TEXT,
    closed_digest TEXT,
    closed_answer TEXT CHECK (closed_answer IN ('posted', 'too_large')),
    kill_owed     INTEGER NOT NULL CHECK (kill_owed IN (0, 1))
) STRICT;

-- A post of a run whose effect nobody knows, in the order it was learned.
-- It is kept whether or not the run's rows can still be entered.
CREATE TABLE opus_uncertain (
    run_id   TEXT    NOT NULL REFERENCES opus_attempts (run_id),
    n        INTEGER NOT NULL,
    op       TEXT    NOT NULL,
    post_key TEXT    NOT NULL,
    PRIMARY KEY (run_id, n)
) STRICT;

-- A run as its person sees it: what it runs, at its version, and what its
-- function returned.
CREATE TABLE opus_runs (
    athanor_id TEXT NOT NULL,
    run_id     TEXT NOT NULL,
    entry      TEXT NOT NULL,
    function   TEXT NOT NULL,
    call_key   TEXT,
    output     TEXT,
    PRIMARY KEY (athanor_id, run_id)
) STRICT;

-- One guarded call of a run, by its number.
CREATE TABLE opus_lines (
    athanor_id TEXT    NOT NULL,
    run_id     TEXT    NOT NULL,
    ask_no     INTEGER NOT NULL,
    digest     TEXT    NOT NULL,
    state      TEXT    NOT NULL CHECK (state IN ('open', 'yes', 'no', 'allowed', 'spent', 'denied')),
    card_id    TEXT,
    pin_id     TEXT,
    PRIMARY KEY (athanor_id, run_id, ask_no)
) STRICT;

-- A pin a run was given: where it goes, and until when.
CREATE TABLE opus_pins (
    athanor_id TEXT    NOT NULL,
    run_id     TEXT    NOT NULL,
    pin_id     TEXT    NOT NULL,
    ask_no     INTEGER NOT NULL,
    url        TEXT    NOT NULL,
    address    TEXT    NOT NULL,
    expires_at INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, run_id, pin_id)
) STRICT;

-- What a run said while it ran, in order.
CREATE TABLE opus_run_events (
    athanor_id TEXT    NOT NULL,
    run_id     TEXT    NOT NULL,
    seq        INTEGER NOT NULL,
    event      TEXT    NOT NULL,
    PRIMARY KEY (athanor_id, run_id, seq)
) STRICT;

-- One bucket of a run's rate: when its window began, and how often it was
-- taken in it.
CREATE TABLE opus_rates (
    athanor_id TEXT    NOT NULL,
    run_id     TEXT    NOT NULL,
    bucket     TEXT    NOT NULL,
    began      INTEGER NOT NULL,
    taken      INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, run_id, bucket)
) STRICT;

-- Where Opus's consumer of records stands, and what it gave up on. The
-- store writes both.
CREATE TABLE opus_cursors (
    consumer TEXT    NOT NULL PRIMARY KEY,
    seq      INTEGER NOT NULL
) STRICT;

CREATE TABLE opus_parked (
    consumer TEXT    NOT NULL,
    seq      INTEGER NOT NULL,
    at       INTEGER NOT NULL,
    PRIMARY KEY (consumer, seq)
) STRICT;
