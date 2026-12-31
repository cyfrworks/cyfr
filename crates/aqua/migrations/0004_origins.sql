-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The chat a turn was stopped from, which is told so whoever began it.
ALTER TABLE aqua_turns ADD COLUMN stopped_by TEXT;

-- What began every turn that put the card or changed it: a paired chat, a
-- schedule or a webhook. None once anything else did, or its person.
ALTER TABLE aqua_cards ADD COLUMN standing_id TEXT;
