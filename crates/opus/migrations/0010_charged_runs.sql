-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What is kept of each tree of runs that is over, in bytes: what its runs were
-- called with, said and returned. It is counted once, charged to whoever's
-- they are, and given back as the tree begins to be deleted. `yields_bytes` is
-- all of it once nobody has the tree to read any more, and none before: so much
-- gives way to whoever's they are as they need the room. It has a table of its
-- own, since no column that is charged is added to one that has rows.
CREATE TABLE opus_kept (
    athanor_id   TEXT    NOT NULL,
    root_id      TEXT    NOT NULL,
    stored_bytes INTEGER NOT NULL CHECK (stored_bytes >= 0),
    yields_bytes INTEGER NOT NULL CHECK (yields_bytes >= 0),
    PRIMARY KEY (athanor_id, root_id)
) STRICT;

-- How far that count is, which takes as many commits as it needs: the bytes so
-- far and in the end, the run it is at, and the last event of that run it has.
ALTER TABLE opus_trees ADD COLUMN counted INTEGER NOT NULL DEFAULT 0;
ALTER TABLE opus_trees ADD COLUMN at_run TEXT NOT NULL DEFAULT '';
ALTER TABLE opus_trees ADD COLUMN at_seq INTEGER NOT NULL DEFAULT 0;
