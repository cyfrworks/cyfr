-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- How long what a run left behind is kept.

-- The trees that are over, by when their root ended.
CREATE INDEX opus_runs_over ON opus_runs (athanor_id, ended_at)
    WHERE parent_id IS NULL AND ended_at IS NOT NULL;

-- What a tree works with is there for as long as its root goes on: its lines,
-- its pins, its rates and what it holds of its budget. Every attempt an
-- earlier opening left ends as the home opens, so nothing works with what is
-- here now.
DELETE FROM opus_lines;
DELETE FROM opus_pins;
DELETE FROM opus_rates;

DROP TABLE opus_holds;

-- What a run's tree has taken of its budget. `held` is taken now, by the
-- attempt or the session `held_by`, and goes with it. `spent` is counted for
-- as long as the root goes on.
CREATE TABLE opus_holds (
    athanor_id TEXT    NOT NULL,
    root_id    TEXT    NOT NULL,
    kind       TEXT    NOT NULL CHECK (kind IN ('children', 'tool_calls', 'emits', 'emitted_bytes')),
    held_by    TEXT    NOT NULL,
    held       INTEGER NOT NULL,
    spent      INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, root_id, kind, held_by)
) STRICT;
