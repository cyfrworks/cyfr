-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The place of the home's last record as each turn began, or was taken up
-- again at its card: what it was asked by is gone for it by a record of a
-- later place alone (`aqua.standing`, `aqua.seat`). One that was here before
-- began before any.
ALTER TABLE aqua_turns ADD COLUMN began_after INTEGER NOT NULL DEFAULT 0;
