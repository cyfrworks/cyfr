-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The place of the home's last record as each turn began, or was taken up
-- again at its card: what it was asked by is gone for it by a record of a
-- later place alone (`aqua.standing`, `aqua.seat`). One that was here before
-- began before any.
ALTER TABLE aqua_turns ADD COLUMN began_after INTEGER NOT NULL DEFAULT 0;

-- By which revision of itself what is in `standing_id` said a message, or
-- asked for a turn: one that was suspended since has none of that done, though
-- it was given back. What was here before was said by none that acts.
ALTER TABLE aqua_messages ADD COLUMN standing_rev INTEGER;
ALTER TABLE aqua_turns ADD COLUMN standing_rev INTEGER;
UPDATE aqua_messages SET standing_rev = 0 WHERE standing_id IS NOT NULL;
UPDATE aqua_turns SET standing_rev = 0 WHERE standing_id IS NOT NULL;
