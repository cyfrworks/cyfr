-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- When a person's account was last closed. What went on for them by then is
-- over, though the account is served and read again since.
ALTER TABLE sanctum_people ADD COLUMN closed_at INTEGER NOT NULL DEFAULT 0;
