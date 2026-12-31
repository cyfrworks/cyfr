-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Every open card has its time, and the first that runs out is looked for. One
-- that a turn asked had none: its time is over.
UPDATE sanctum_cards SET deadline = 0
    WHERE state = 'open' AND deadline IS NULL AND kind IN ('line', 'ask');
CREATE INDEX sanctum_cards_by_end ON sanctum_cards (deadline)
    WHERE state = 'open' AND deadline IS NOT NULL;
