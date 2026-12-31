-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Where in a request a credential goes, as it is sealed for. No request that
-- the home asks for is given one that says no place.
ALTER TABLE sanctum_vault_entries ADD COLUMN placement TEXT;

-- An account whose person is at its provider's page was asked for without
-- it. It is asked for again.
UPDATE sanctum_vault_entries
    SET grant_hash = NULL, grant_attempt = NULL, grant_asked = NULL, grant_expires_at = NULL;
DELETE FROM sanctum_vault_entries WHERE state = 'authorizing';
