-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The place in a thread up to which its person stopped what goes on there:
-- what was said by then begins no turn, whether one was going on or not.
ALTER TABLE aqua_threads ADD COLUMN stopped_at INTEGER;

UPDATE aqua_threads SET stopped_at = (
    SELECT max(t.stopped_at) FROM aqua_turns t
    WHERE t.athanor_id = aqua_threads.athanor_id AND t.thread_id = aqua_threads.thread_id
);

ALTER TABLE aqua_turns DROP COLUMN stopped_at;

-- Whoever takes over or ends a turn asks its own row what asked for it.
ALTER TABLE aqua_live DROP COLUMN standing_id;
