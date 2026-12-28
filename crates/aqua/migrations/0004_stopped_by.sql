-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The chat a turn was stopped from, which is told so whoever began it.
ALTER TABLE aqua_turns ADD COLUMN stopped_by TEXT;
