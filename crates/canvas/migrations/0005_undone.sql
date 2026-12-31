-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Which nodes went, and by which revision: one of the same id that was added
-- since is another. Where an undo has a node gone again, `went` is the
-- revision that had removed it before, or 0 where none had.
CREATE TABLE canvas_gone_next (
    scope_id TEXT NOT NULL,
    thread_id TEXT NOT NULL,
    node TEXT NOT NULL,
    made INTEGER NOT NULL,
    revision INTEGER NOT NULL,
    person_id TEXT NOT NULL,
    by_hand INTEGER NOT NULL CHECK (by_hand IN (0, 1)),
    went INTEGER,
    PRIMARY KEY (scope_id, thread_id, node, made)
) STRICT, WITHOUT ROWID;

-- Which one of its id a node was that went before now is not looked for: it
-- is 0, and what undoes its removal says it.
INSERT INTO canvas_gone_next (scope_id, thread_id, node, made, revision, person_id, by_hand)
SELECT scope_id, thread_id, node, 0, revision, person_id, by_hand FROM canvas_gone;

DROP TABLE canvas_gone;
ALTER TABLE canvas_gone_next RENAME TO canvas_gone;
CREATE INDEX canvas_gone_by_revision ON canvas_gone (scope_id, thread_id, revision);
