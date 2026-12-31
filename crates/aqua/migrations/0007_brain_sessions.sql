-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The program that thinks for a turn, as its person calls it. `brain_session`
-- is what that program calls its session, and is a name of that program's
-- alone. None of a turn a model thinks for.
ALTER TABLE aqua_turns ADD COLUMN brain_program TEXT;

-- Which session of its program a turn went on in, by the step that began that
-- session: its program may call another one the same. None until the turn has
-- it.
ALTER TABLE aqua_turns ADD COLUMN brain_began TEXT;

-- Of a turn from before, the crew it began with says which program's session
-- it was in, and that program, its thread and the name are all that says which.
UPDATE aqua_turns SET brain_program = (
    SELECT json_extract(r.brain, '$.program.name') FROM aqua_crew_revisions r
    WHERE r.athanor_id = aqua_turns.athanor_id
        AND r.name = coalesce(aqua_turns.member, 'aqua')
        AND r.revision = json_extract(
            aqua_turns.crew_revisions, iif(aqua_turns.member IS NULL, '$[0]', '$[2]')
        )
);
UPDATE aqua_turns SET
    brain_began = thread_id || '/' || coalesce(brain_program, '') || '/' || brain_session
    WHERE brain_session IS NOT NULL;

-- What the turns of one session have read, answered from here alone: the row
-- of a turn has all that was said in it.
CREATE INDEX aqua_turns_by_session ON aqua_turns (athanor_id, brain_began, read_scopes)
    WHERE brain_began IS NOT NULL;
CREATE INDEX aqua_turns_by_name ON aqua_turns (athanor_id, brain_program, brain_session)
    WHERE brain_session IS NOT NULL;
