-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The runs of a home, each with its attempt, and what each guarded call of
-- one has come to.

-- A run as its person sees it: what it runs, at its version, who started it,
-- how it ended and what its function returned. `root_id` is the run its whole
-- tree is counted against, itself for one nobody's run asked for.
-- `read_scopes` is every scope whose rows it was shown, as a JSON list.
-- `call_key` is what it was asked for under, and for one a run asked for
-- `call_digest` is of all that was asked, so that a repeat is known from
-- another call under the same key. `connection` is the credential its
-- requests were said to use, by its person's name for it.
CREATE TABLE opus_runs (
    athanor_id  TEXT    NOT NULL,
    run_id      TEXT    NOT NULL,
    entry       TEXT    NOT NULL,
    manifest    TEXT    NOT NULL,
    function    TEXT    NOT NULL,
    origin      TEXT    NOT NULL CHECK (origin IN ('interactive', 'programmatic', 'schedule', 'webhook', 'feed')),
    standing_id TEXT,
    parent_id   TEXT,
    root_id     TEXT    NOT NULL,
    depth       INTEGER NOT NULL,
    call_key    TEXT,
    call_digest TEXT,
    connection  TEXT,
    read_scopes TEXT    NOT NULL,
    started_at  INTEGER NOT NULL,
    ended       TEXT CHECK (ended IN ('completed', 'failed', 'stopped', 'lapsed', 'uncertain')),
    refusal     TEXT,
    output      TEXT,
    ended_at    INTEGER,
    PRIMARY KEY (athanor_id, run_id)
) STRICT;

CREATE UNIQUE INDEX opus_runs_called ON opus_runs (athanor_id, call_key);
CREATE INDEX opus_runs_of_a_tree ON opus_runs (athanor_id, root_id, run_id);
-- Those that go on, however many there were.
CREATE INDEX opus_runs_open ON opus_runs (athanor_id, run_id) WHERE ended IS NULL;

-- An attempt of a run. `holds_credential` is set before a runner is shown a
-- credential, and never cleared.
CREATE TABLE opus_attempts (
    athanor_id       TEXT    NOT NULL,
    run_id           TEXT    NOT NULL,
    generation       INTEGER NOT NULL,
    opening          TEXT    NOT NULL,
    state            TEXT    NOT NULL CHECK (state IN ('assigned', 'attached', 'open', 'complete', 'fail', 'exited', 'lost')),
    holds_credential INTEGER NOT NULL CHECK (holds_credential IN (0, 1)),
    PRIMARY KEY (athanor_id, run_id, generation)
) STRICT;

-- The attempts that are open, by their run's id alone. A host call names a
-- run before anyone's rows are entered, and what ends an attempt nobody
-- renews enters nobody's: this is the home's own list for both. It says who
-- answers for the run, who holds it and until when, and nothing a run was
-- given, asked or returned.
--
-- `deadline` is when its runner stops it, by the clock its wire holds times
-- to: none until it is given out, and never later for one a run asked for
-- than that run's own.
--
-- `ended` is how one ended, and `written` whether its athanor's rows say so
-- too: they cannot while its person is let in no more. `settling` is set
-- within the transaction that writes an end down, and never outside one.
-- `closed_digest` is of the outcome its runner closed it with and
-- `closed_answer` what that close was answered: as it was posted, that it was
-- too large, that it could not be masked, or, for one that was masked, that
-- the same close is not answered twice. A row stays until its end is
-- written, its worker service was told and `kept_until` has passed, and goes
-- with its athanor (`opus.purge`).
CREATE TABLE opus_live (
    run_id        TEXT    NOT NULL PRIMARY KEY,
    athanor_id    TEXT    NOT NULL,
    person_id     TEXT    NOT NULL,
    standing_id   TEXT,
    generation    INTEGER NOT NULL,
    opening       TEXT    NOT NULL,
    runner        TEXT,
    claim_until   INTEGER NOT NULL,
    lease_until   INTEGER NOT NULL,
    deadline      INTEGER,
    settling      INTEGER NOT NULL CHECK (settling IN (0, 1)),
    ended         TEXT CHECK (ended IN ('completed', 'failed', 'stopped', 'lapsed', 'uncertain')),
    refusal       TEXT,
    written       INTEGER NOT NULL CHECK (written IN (0, 1)),
    closed_digest TEXT,
    closed_answer TEXT CHECK (closed_answer IN ('posted', 'too_large', 'unmasked', 'masked')),
    kill_owed     INTEGER NOT NULL CHECK (kill_owed IN (0, 1)),
    kept_until    INTEGER NOT NULL
) STRICT;

CREATE INDEX opus_live_of_an_athanor ON opus_live (athanor_id, written);

-- A post of a run that asks somebody else, written down before it is sent.
-- One whose answer came is `known`. Any other was sent, perhaps, and nobody
-- knows what came of it: that is what a run that has ended says of it.
CREATE TABLE opus_uncertain (
    athanor_id TEXT    NOT NULL,
    run_id     TEXT    NOT NULL,
    op         TEXT    NOT NULL,
    post_key   TEXT    NOT NULL,
    state      TEXT    NOT NULL CHECK (state IN ('sent', 'unknown', 'known')),
    -- In the order they were made.
    n          INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, run_id, op, post_key)
) STRICT;

-- One guarded call of a run, by its number. The runner numbers its own from
-- 1, and the home what the run is about to say where others read, past every
-- number a runner can name.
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

CREATE INDEX opus_lines_at_a_card ON opus_lines (athanor_id, card_id, run_id);

-- A pin a run was given: where it goes, and until when. `origin` is a
-- scheme, a host and a port: what is asked there can hold a credential the
-- run was shown.
CREATE TABLE opus_pins (
    athanor_id TEXT    NOT NULL,
    run_id     TEXT    NOT NULL,
    pin_id     TEXT    NOT NULL,
    ask_no     INTEGER NOT NULL,
    origin     TEXT    NOT NULL,
    address    TEXT    NOT NULL,
    expires_at INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, run_id, pin_id)
) STRICT;

-- What a run said and each state it went into, in order: `event` is a JSON
-- object of its own, and `state` a state, with the card of one that waits.
CREATE TABLE opus_run_events (
    athanor_id TEXT    NOT NULL,
    run_id     TEXT    NOT NULL,
    seq        INTEGER NOT NULL,
    event      TEXT,
    state      TEXT CHECK (state IN ('running', 'parked', 'completed', 'failed', 'stopped', 'lapsed', 'uncertain')),
    card_id    TEXT,
    PRIMARY KEY (athanor_id, run_id, seq),
    CHECK ((event IS NULL) <> (state IS NULL))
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

-- What a run's tree has taken of its budget. `held` is taken now, by the
-- attempt or the session `held_by`, and goes with it. `spent` is counted for
-- as long as the root is there.
CREATE TABLE opus_holds (
    athanor_id TEXT    NOT NULL,
    root_id    TEXT    NOT NULL,
    kind       TEXT    NOT NULL CHECK (kind IN ('children', 'tool_calls', 'emits')),
    held_by    TEXT    NOT NULL,
    held       INTEGER NOT NULL,
    spent      INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, root_id, kind, held_by)
) STRICT;

-- Where each of Opus's consumers of records stands, and what it gave up on.
-- The store writes both.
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
