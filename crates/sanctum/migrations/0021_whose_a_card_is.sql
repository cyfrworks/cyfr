-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The one device, or the one session of a browser's, that alone is asked a card:
-- a change that only takes authority away is its beginner's to sign for or to
-- call off. One that waits already for such a change says nobody's, and is over.
ALTER TABLE sanctum_cards ADD COLUMN asked_of TEXT;
UPDATE sanctum_cards SET deadline = 0
    WHERE state = 'open' AND kind = 'fresh_confirmation'
    AND asker IN ('pairing.remove', 'athanor.erase');

-- The card that a call waits for, or answers, where that is asked of one alone:
-- nobody else is told of the call until that card is over.
ALTER TABLE sanctum_decisions ADD COLUMN card_id TEXT;

-- What a device ended by that is let in no more, for whoever comes with its key
-- again: JSON. Of one that ended before nothing is known.
ALTER TABLE sanctum_devices ADD COLUMN ended_by TEXT;

-- Where its person answered it, as they know that: JSON.
ALTER TABLE sanctum_cards ADD COLUMN answered_on TEXT;
