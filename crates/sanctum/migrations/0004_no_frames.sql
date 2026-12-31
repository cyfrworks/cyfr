-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- No entry ships a page, so nothing opens a frame, asks its person for
-- anything from one or is shared to be opened in one.

DROP TABLE IF EXISTS sanctum_frames;

-- A card that a frame raised, whichever its kind, waited for a call that
-- nobody makes any more. What was answered goes with it.
DELETE FROM sanctum_card_events WHERE card_id IN
    (SELECT card_id FROM sanctum_cards WHERE kind = 'frame_request' OR frame IS NOT NULL);
DELETE FROM sanctum_cards WHERE kind = 'frame_request' OR frame IS NOT NULL;
DROP INDEX IF EXISTS sanctum_cards_to_call;
ALTER TABLE sanctum_cards DROP COLUMN stored_call;
ALTER TABLE sanctum_cards DROP COLUMN came_to;
ALTER TABLE sanctum_cards DROP COLUMN frame;

-- A share of a page is none, and neither is what was used or answered by it.
DELETE FROM sanctum_answers WHERE share IN
    (SELECT share_id FROM sanctum_shares WHERE subject_kind = 'tincture');
DELETE FROM sanctum_share_uses WHERE share_id IN
    (SELECT share_id FROM sanctum_shares WHERE subject_kind = 'tincture');
DELETE FROM sanctum_shares WHERE subject_kind = 'tincture';
