-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The place, among the home's decisions, of the last message that said where a
-- chat goes on. One that is sent again has the place it had, and takes the chat
-- back nowhere. A chat that was followed before this was kept has none until
-- its person writes there.
ALTER TABLE emissary_bridge_cursors ADD COLUMN said INTEGER;
