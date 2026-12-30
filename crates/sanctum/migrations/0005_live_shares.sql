-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What somebody shares now is found without what they shared before, and the
-- standing answers that name a share without everybody else's.
CREATE INDEX sanctum_shares_by_state
    ON sanctum_shares (athanor_id, state, audience_kind, audience);
CREATE INDEX sanctum_answers_by_share ON sanctum_answers (share) WHERE share IS NOT NULL;
