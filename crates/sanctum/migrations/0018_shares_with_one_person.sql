-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- A share with one person ends as they are removed, or as their account is
-- closed. One with somebody who went before that ended it was left live, and
-- would be used again once they were back. No answer names a share that ended.
UPDATE sanctum_shares SET state = 'revoked', revision = revision + 1
    WHERE state = 'live' AND audience_kind = 'person' AND audience IN (
        SELECT person_id FROM sanctum_people
        WHERE state = 'denied' OR (paused = 2 AND read_at = 0));
DELETE FROM sanctum_answers WHERE share IN
    (SELECT share_id FROM sanctum_shares WHERE state = 'revoked');
