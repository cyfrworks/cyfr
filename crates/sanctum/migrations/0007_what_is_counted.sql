-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- How often anyone did anything is counted in memory alone.
DROP TABLE sanctum_rates;

-- How many more calls of its caller a decision stands for: those of the same
-- name that came after it, by `ended_at`, ended in the same class and were
-- counted and not written down.
ALTER TABLE sanctum_decisions ADD COLUMN more INTEGER NOT NULL DEFAULT 0;
