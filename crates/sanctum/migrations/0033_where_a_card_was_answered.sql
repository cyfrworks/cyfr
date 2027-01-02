-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The device, the session or the chat that a card was answered by. What was allowed once
-- there and nobody did yet ends with it. One that was answered before says none.
ALTER TABLE sanctum_cards ADD COLUMN answered_through TEXT;
