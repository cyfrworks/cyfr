-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What a person always allows is allowed to a tool, whichever version of it
-- asks. An answer that names one version's manifest says of no tool whose it is,
-- and is asked about again. A person's Aqua has no versions, what a signature
-- left names its definition, and one for any caller names none: those stay.
-- Nobody could always deny anything.
DELETE FROM sanctum_answers WHERE verdict = 'deny'
    OR (definition IS NULL AND caller <> 'any' AND named <> 'Your Aqua');
ALTER TABLE sanctum_answers DROP COLUMN verdict;

-- The tool that asked a line. None where a version did that nobody chose.
ALTER TABLE sanctum_cards ADD COLUMN tool TEXT;
UPDATE sanctum_cards SET tool = manifest WHERE asker LIKE 'turn:%';

-- What a run asked that is over says of no tool either, and could not be allowed
-- by its card any more. It is withdrawn: the next run asks.
INSERT INTO sanctum_card_events (seq, athanor_id, card_id, revision, state, verdict, deadline)
    SELECT (SELECT last FROM sanctum_card_places) + (SELECT count(*) FROM sanctum_cards b
            WHERE b.state = 'left' AND b.asker LIKE 'run:%' AND b.seq <= c.seq),
        c.athanor_id, c.card_id, c.revision + 1, 'withdrawn', c.verdict, c.deadline
    FROM sanctum_cards c WHERE c.state = 'left' AND c.asker LIKE 'run:%';
UPDATE sanctum_cards SET state = 'withdrawn', revision = revision + 1,
    seq = (SELECT max(e.seq) FROM sanctum_card_events e WHERE e.card_id = sanctum_cards.card_id)
    WHERE state = 'left' AND asker LIKE 'run:%';
UPDATE sanctum_card_places SET last = (SELECT max(seq) FROM sanctum_card_events)
    WHERE last < (SELECT max(seq) FROM sanctum_card_events);
