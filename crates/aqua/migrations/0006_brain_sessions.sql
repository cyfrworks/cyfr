-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Which session of its program a turn went on in, by the step that began that
-- session. `brain_session` is what the program calls it, and it may call
-- another one the same. None until the turn has it.
ALTER TABLE aqua_turns ADD COLUMN brain_began TEXT;

-- Of a turn from before, the name is all that says which one it was.
UPDATE aqua_turns SET brain_began = brain_session;

-- What the turns of one session have read, answered from here alone: the row
-- of a turn has all that was said in it.
CREATE INDEX aqua_turns_by_session ON aqua_turns (athanor_id, brain_began, read_scopes)
    WHERE brain_began IS NOT NULL;
