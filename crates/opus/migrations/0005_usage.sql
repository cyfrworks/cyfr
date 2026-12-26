-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- How much memory what a person ran took, by day, as the machine that ran it
-- counted. `amount` is megabytes held times the seconds they were held.
CREATE TABLE opus_usage (
    athanor_id TEXT    NOT NULL,
    machine    TEXT    NOT NULL,
    day        INTEGER NOT NULL,
    kind       TEXT    NOT NULL CHECK (kind IN ('run', 'build', 'program', 'terminal', 'computer')),
    subject    TEXT    NOT NULL,
    program    TEXT,
    amount     INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, machine, day, kind, subject)
) STRICT;

-- The same of everyone, by day alone: nobody's rows are entered to say how
-- much there was in all. It goes with its athanor (`opus.purge`).
CREATE TABLE opus_usage_days (
    day        INTEGER NOT NULL,
    athanor_id TEXT    NOT NULL,
    amount     INTEGER NOT NULL,
    PRIMARY KEY (day, athanor_id)
) STRICT;

-- How far each machine's own record was read, and of which start of it.
CREATE TABLE opus_usage_machines (
    machine TEXT    NOT NULL PRIMARY KEY,
    boot    TEXT    NOT NULL,
    seen    INTEGER NOT NULL
) STRICT;
