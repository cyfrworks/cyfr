-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What a call was answered, by the name its operation has for that: an answer
-- may say that nothing was done. None for one that was refused or never ended.
ALTER TABLE sanctum_decisions ADD COLUMN answered TEXT;
