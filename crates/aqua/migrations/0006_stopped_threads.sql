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

-- What was said for somebody by something that has to wait, once a turn has
-- answered what was said after it: it is to be answered still, in its place.
ALTER TABLE aqua_messages ADD COLUMN waits INTEGER NOT NULL DEFAULT 0;

-- The place among the home's records of what asked for each. It says whether
-- an account was closed since, which no clock can. What was there before has
-- none, and is before every closing that is written down.
ALTER TABLE aqua_messages ADD COLUMN record INTEGER NOT NULL DEFAULT 0;
ALTER TABLE aqua_turns ADD COLUMN record INTEGER NOT NULL DEFAULT 0;
