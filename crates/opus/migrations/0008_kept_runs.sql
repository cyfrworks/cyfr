-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- How long what a run left behind is kept.

-- The trees that are over, by when their root ended.
CREATE INDEX opus_runs_over ON opus_runs (athanor_id, ended_at)
    WHERE parent_id IS NULL AND ended_at IS NOT NULL;

-- The first tree of each athanor to go, for whoever forgets it with nobody
-- there and has entered nobody's rows: whose it is, its root, and when. An
-- athanor with none that is over has no row. `going` is set within the
-- transaction that forgets it, and never outside one: it goes on there as an
-- execution of its person's under its root's id. A row goes with its athanor
-- (`opus.purge`).
CREATE TABLE opus_kept (
    athanor_id TEXT    NOT NULL PRIMARY KEY,
    person_id  TEXT    NOT NULL,
    run_id     TEXT    NOT NULL,
    due_at     INTEGER NOT NULL,
    going      INTEGER NOT NULL CHECK (going IN (0, 1))
) STRICT;

CREATE INDEX opus_kept_due ON opus_kept (due_at);

-- What is over by now is due at once, and waits there for as long as it is
-- to be kept.
INSERT INTO opus_kept (athanor_id, person_id, run_id, due_at, going)
SELECT r.athanor_id, a.person_id, min(r.run_id), 0, 0
FROM opus_runs r JOIN opus_usage_athanors a ON a.athanor_id = r.athanor_id
WHERE r.parent_id IS NULL AND r.ended_at IS NOT NULL
GROUP BY r.athanor_id;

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
