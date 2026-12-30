-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What somebody shares now is found without what they shared before, and the
-- standing answers that name a share without everybody else's.
CREATE INDEX sanctum_shares_by_state
    ON sanctum_shares (athanor_id, state, audience_kind, audience);
CREATE INDEX sanctum_answers_by_share ON sanctum_answers (share) WHERE share IS NOT NULL;

-- A share with a thread is for those its owner sits with, and ends as they
-- leave. One whose owner has no seat there, or whose thread is not open, was
-- left live, and would be used again once they sat there. No answer names a
-- share that ended.
UPDATE sanctum_shares SET state = 'revoked'
    WHERE state = 'live' AND audience_kind = 'thread' AND NOT EXISTS (
        SELECT 1 FROM sanctum_athanors a
            JOIN sanctum_seats s ON s.person_id = a.person_id
            JOIN sanctum_shared_threads t ON t.shared_thread_id = s.shared_thread_id
        WHERE a.athanor_id = sanctum_shares.athanor_id
            AND t.shared_thread_id = sanctum_shares.audience AND t.state = 'open');
DELETE FROM sanctum_answers WHERE share IN
    (SELECT share_id FROM sanctum_shares WHERE state = 'revoked');
