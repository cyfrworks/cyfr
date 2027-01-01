-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What thinks for a turn, as its crew chose it and as that was when the turn
-- began (`crew::thinks_with`). None of a turn from before it was kept, nor where
-- there was no such program, or somebody was at its terminal.
ALTER TABLE aqua_turns ADD COLUMN thinks_with TEXT;
CREATE INDEX aqua_turns_answered ON aqua_turns (athanor_id, thinks_with, member, turn_id)
    WHERE ended = 'answered';
