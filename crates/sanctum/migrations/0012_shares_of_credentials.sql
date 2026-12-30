-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What is shared is a credential that runs send with their requests. A share
-- of a reagent could be used by nobody, and goes with what names it. One of a
-- bundle, which goes with no request, ends. So does every one of somebody whose
-- account is closed: it was left live, and would be used again once the account
-- were open. No answer names a share that ended.
DELETE FROM sanctum_answers WHERE share IN
    (SELECT share_id FROM sanctum_shares WHERE subject_kind <> 'entry');
DELETE FROM sanctum_share_uses WHERE share_id IN
    (SELECT share_id FROM sanctum_shares WHERE subject_kind <> 'entry');
DELETE FROM sanctum_shares WHERE subject_kind <> 'entry';
UPDATE sanctum_shares SET state = 'revoked' WHERE state = 'live' AND (
    subject IN (SELECT entry_id FROM sanctum_vault_entries WHERE kind = 'bundle')
    OR athanor_id IN (SELECT a.athanor_id FROM sanctum_athanors a
        JOIN sanctum_people p ON p.person_id = a.person_id
        WHERE p.paused = 2 AND p.read_at = 0));
DELETE FROM sanctum_answers WHERE share IN
    (SELECT share_id FROM sanctum_shares WHERE state = 'revoked');

ALTER TABLE sanctum_shares DROP COLUMN subject_kind;
ALTER TABLE sanctum_shares RENAME COLUMN subject TO entry_id;
-- Raised by every change to it: a request that was allowed by a share goes out
-- by it as it was.
ALTER TABLE sanctum_shares ADD COLUMN revision INTEGER NOT NULL DEFAULT 1;
