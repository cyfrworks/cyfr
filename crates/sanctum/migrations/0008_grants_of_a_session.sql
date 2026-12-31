-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- A grant is of the session that asked for it, and one from before that was
-- kept says no session. Its person has ten minutes to come back with what it
-- waits for, so none is worth reading: each account that waits is asked for
-- again.
UPDATE sanctum_vault_entries
    SET grant_hash = NULL, grant_attempt = NULL, grant_asked = NULL, grant_expires_at = NULL;
