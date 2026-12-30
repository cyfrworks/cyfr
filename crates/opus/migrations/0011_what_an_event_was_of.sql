-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The place of the home's last record as each run, and each session of a
-- program, began: what it was started by is gone for it by a record of a later
-- place alone (`opus.standing`). One that was here before began before any.
ALTER TABLE opus_runs ADD COLUMN began_after INTEGER NOT NULL DEFAULT 0;
ALTER TABLE opus_attached ADD COLUMN began_after INTEGER NOT NULL DEFAULT 0;

-- By which revision of its standing it was last decided when a schedule or a
-- feed is due, or that it is not: what is due by an earlier one is of a right
-- that was gone in between, and what is due without one is not claimed. What is
-- due as a home opens on this has none: it is armed then by its standing as it
-- stands, once nothing of that is unheard (`opus.triggers`).
CREATE TABLE opus_armed (
    athanor_id   TEXT    NOT NULL,
    standing_id  TEXT    NOT NULL,
    standing_rev INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, standing_id)
) STRICT;

-- What a schedule or a webhook said as it fired, where, and by which revision
-- of its standing, until whoever is owed that record (`source_id`, of the place
-- `owed`) has taken it, or its right was gone.
CREATE TABLE opus_notes (
    athanor_id   TEXT    NOT NULL,
    source_id    TEXT    NOT NULL,
    standing_id  TEXT    NOT NULL,
    standing_rev INTEGER NOT NULL,
    owed         INTEGER NOT NULL,
    thread_id    TEXT    NOT NULL,
    note         TEXT    NOT NULL,
    PRIMARY KEY (athanor_id, source_id)
) STRICT;
