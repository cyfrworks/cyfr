-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Where a card that tells of a device was put away: the devices and the
-- sessions of a browser's that each did so, for itself alone.
ALTER TABLE sanctum_cards ADD COLUMN put_away TEXT NOT NULL DEFAULT '';
