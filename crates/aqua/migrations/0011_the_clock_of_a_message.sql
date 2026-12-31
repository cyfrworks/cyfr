-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- How far the clock of whoever sent a message to their Aqua is from UTC, in
-- minutes, where that is known.
ALTER TABLE aqua_messages ADD COLUMN zone INTEGER;
