-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Whether a card that a turn ended at was settled since. How each was is in
-- `state`, beside the call that waits at it.
ALTER TABLE aqua_turns ADD COLUMN is_settled INTEGER NOT NULL DEFAULT 0;
-- A call that waits ends with its card there, which no words in it can look
-- like: a quote within those is written with a stroke before it.
UPDATE aqua_turns SET (is_settled, state) = (
    SELECT 1, replace(
        aqua_turns.state,
        '},"card":"' || s.card_id || '"}',
        '},"card":"' || s.card_id || '","settled":"' || aqua_turns.settled_as || '"}'
    ) FROM aqua_steps s
    WHERE s.athanor_id = aqua_turns.athanor_id AND s.turn_id = aqua_turns.turn_id
        AND s.call_id = aqua_turns.settled_call
        AND instr(aqua_turns.state, '},"card":"' || s.card_id || '"}') > 0
    LIMIT 1
) WHERE settled_as IS NOT NULL AND EXISTS (
    SELECT 1 FROM aqua_steps s
    WHERE s.athanor_id = aqua_turns.athanor_id AND s.turn_id = aqua_turns.turn_id
        AND s.call_id = aqua_turns.settled_call
        AND instr(aqua_turns.state, '},"card":"' || s.card_id || '"}') > 0
);
ALTER TABLE aqua_turns DROP COLUMN settled_call;
ALTER TABLE aqua_turns DROP COLUMN settled_as;

-- The places of the messages a turn began with before the one at `asked`, as a
-- JSON list. None where that was not kept.
ALTER TABLE aqua_turns ADD COLUMN began_with TEXT;
-- The places of those up to `brain_heard` that its session was not told, as a
-- JSON list.
ALTER TABLE aqua_turns ADD COLUMN brain_missed TEXT NOT NULL DEFAULT '[]';

-- A card may have been settled by the end of what it asked about too. `record`
-- is the place of its person's yes among the home's records.
CREATE TABLE aqua_settled_next (
    athanor_id TEXT NOT NULL,
    card_id TEXT NOT NULL,
    settled_as TEXT NOT NULL CHECK (settled_as IN ('allowed', 'denied', 'unanswered', 'gone')),
    record INTEGER,
    at INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, card_id)
) STRICT, WITHOUT ROWID;

INSERT INTO aqua_settled_next (athanor_id, card_id, settled_as, at)
SELECT athanor_id, card_id, settled_as, at FROM aqua_settled;

DROP TABLE aqua_settled;
ALTER TABLE aqua_settled_next RENAME TO aqua_settled;
