-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The home's last record as a person's account was last closed. What they had
-- asked for by then is over, though the account is served and read again since.
-- Of one that is closed already nothing says when: all there is came before.
ALTER TABLE sanctum_people ADD COLUMN closed_after INTEGER;
UPDATE sanctum_people SET closed_after = 0 WHERE paused = 2 AND read_at = 0;
