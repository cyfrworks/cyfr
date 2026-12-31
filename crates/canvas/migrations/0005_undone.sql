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

-- What undoes its removal says which one it was: `"node":{"id":"plan","made":7}`.
-- A quote within a text is written with a stroke before it, so that none of
-- these is part of one. One that is past undoing is no longer asked for.
INSERT INTO canvas_gone_next (scope_id, thread_id, node, made, revision, person_id, by_hand)
SELECT g.scope_id, g.thread_id, g.node,
    iif(instr(h.pieces, '"node":{"id":"' || g.node || '","made":') > 0,
        CAST(substr(h.pieces, instr(h.pieces, '"node":{"id":"' || g.node || '","made":')
            + length('"node":{"id":"' || g.node || '","made":'), 20) AS INTEGER),
        0),
    g.revision, g.person_id, g.by_hand
FROM canvas_gone g
LEFT JOIN canvas_history h
    ON h.scope_id = g.scope_id AND h.thread_id = g.thread_id AND h.revision = g.revision;

DROP TABLE canvas_gone;
ALTER TABLE canvas_gone_next RENAME TO canvas_gone;
CREATE INDEX canvas_gone_by_revision ON canvas_gone (scope_id, thread_id, revision);
