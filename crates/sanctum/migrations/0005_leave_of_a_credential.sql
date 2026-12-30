-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The revision of the credential a card asked about. What its person allows is
-- the use of that one: one that was entered since is asked about anew. A card
-- of before says none, and what it allowed once is used no more.
ALTER TABLE sanctum_cards ADD COLUMN entry_revision INTEGER;
