-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- How much memory what a person ran took, by day, as the home's Locus counted
-- it. The home keeps these itself: nobody is there when a counter comes, so
-- nobody's rows are entered to write one, and an administrator reads of
-- everyone's use with no right to enter anyone's rows.
--
-- A row is one counter: of one athanor, on one day, at one role of the Locus
-- (`runtime`, `builds`, `backends`), since one start of what counts there.
-- `boot` is that start's own name. `amount` is megabytes held times the
-- seconds they were held, all of it since that start, so that the same counter
-- read again says the same and one that begins again is a row of its own.
-- `subject` is what the backends service knows a program by, and empty for
-- what is no program's. Nothing a person wrote is here: a program's name is
-- read from its own row. It goes with its athanor (`opus.purge`).
CREATE TABLE opus_usage (
    athanor_id TEXT    NOT NULL,
    day        INTEGER NOT NULL,
    role       TEXT    NOT NULL,
    boot       TEXT    NOT NULL,
    kind       TEXT    NOT NULL CHECK (kind IN ('run', 'build', 'program', 'terminal', 'computer')),
    subject    TEXT    NOT NULL,
    amount     INTEGER NOT NULL CHECK (amount > 0),
    PRIMARY KEY (athanor_id, day, role, boot, kind, subject)
) STRICT;

CREATE INDEX opus_usage_of_a_day ON opus_usage (day, role);

-- The athanors this home has and whose each is: a counter of any other is not
-- kept. One is here from when it is made (`opus.usage`) until it is erased
-- (`opus.purge`).
CREATE TABLE opus_usage_athanors (
    athanor_id TEXT NOT NULL PRIMARY KEY,
    person_id  TEXT NOT NULL
) STRICT;

-- How far the report of each role was read, and of which start of what counts
-- there.
CREATE TABLE opus_usage_reports (
    role TEXT    NOT NULL PRIMARY KEY,
    boot TEXT    NOT NULL,
    seen INTEGER NOT NULL
) STRICT;
