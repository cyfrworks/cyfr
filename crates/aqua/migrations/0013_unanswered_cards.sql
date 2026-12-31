-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- How a card was settled, by its word: `unanswered` is one that ran out, which
-- is neither its person's yes nor their no.
ALTER TABLE aqua_turns ADD COLUMN settled_as TEXT;
UPDATE aqua_turns SET settled_as = CASE settled_allowed WHEN 1 THEN 'allowed' ELSE 'denied' END
    WHERE settled_allowed IS NOT NULL;
ALTER TABLE aqua_turns DROP COLUMN settled_allowed;

CREATE TABLE aqua_settled_next (
    athanor_id TEXT NOT NULL,
    card_id TEXT NOT NULL,
    settled_as TEXT NOT NULL CHECK (settled_as IN ('allowed', 'denied', 'unanswered')),
    at INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, card_id)
) STRICT, WITHOUT ROWID;

INSERT INTO aqua_settled_next (athanor_id, card_id, settled_as, at)
SELECT athanor_id, card_id, CASE allowed WHEN 1 THEN 'allowed' ELSE 'denied' END, at
FROM aqua_settled;

DROP TABLE aqua_settled;
ALTER TABLE aqua_settled_next RENAME TO aqua_settled;
