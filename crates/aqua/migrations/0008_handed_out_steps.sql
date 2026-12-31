-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Whether the call of a step was handed out, written before it goes: one that
-- is made again after that may have been done, whatever a clock says. Of one
-- that is pending already nobody knows.
ALTER TABLE aqua_steps ADD COLUMN handed_out INTEGER NOT NULL DEFAULT 0;
UPDATE aqua_steps SET handed_out = 1 WHERE outcome = 'pending';
