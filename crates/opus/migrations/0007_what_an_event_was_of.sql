-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The place of the home's last record as each run, and each session of a
-- program, began: what it was started by is gone for it by a record of a later
-- place alone (`opus.standing`). One that was here before began before any.
ALTER TABLE opus_runs ADD COLUMN began_after INTEGER NOT NULL DEFAULT 0;
ALTER TABLE opus_attached ADD COLUMN began_after INTEGER NOT NULL DEFAULT 0;

-- What a schedule or a webhook said as it fired, and where, until whoever is
-- owed that record (`source_id`) has taken it.
CREATE TABLE opus_notes (
    athanor_id  TEXT NOT NULL,
    standing_id TEXT NOT NULL,
    source_id   TEXT NOT NULL,
    thread_id   TEXT NOT NULL,
    note        TEXT NOT NULL,
    PRIMARY KEY (athanor_id, standing_id, source_id)
) STRICT;
