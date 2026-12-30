-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What the turns a program thought for in one session have read, answered from
-- here alone: the row of a turn has all that was said in it.
CREATE INDEX aqua_turns_by_session ON aqua_turns (athanor_id, brain_session, read_scopes)
    WHERE brain_session IS NOT NULL;
