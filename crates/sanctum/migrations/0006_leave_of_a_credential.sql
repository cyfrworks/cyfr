-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- How the credential a card asked about stood. What its person allows is the
-- use of that one: one that stands otherwise since is asked about anew. A card
-- of before says nothing of it, and what it allowed once is used no more.
ALTER TABLE sanctum_cards ADD COLUMN entry_bound TEXT;
-- Whatever waits for a credential ends with it.
CREATE INDEX sanctum_cards_by_entry ON sanctum_cards (entry)
    WHERE state IN ('open', 'left') AND entry IS NOT NULL;

-- Whoever is at a provider's page asked for an account in the place of what
-- their card showed, which nothing says of those who are there now. They ask
-- again: an account that was there stays, and one that was not is not.
DELETE FROM sanctum_vault_entries WHERE state = 'authorizing';
UPDATE sanctum_vault_entries
    SET grant_hash = NULL, grant_attempt = NULL, grant_asked = NULL, grant_expires_at = NULL
    WHERE grant_hash IS NOT NULL;
