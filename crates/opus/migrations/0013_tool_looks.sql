-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- How often each server was asked what it offers, which numbers each time,
-- and the number of the last of which anything was kept. Whoever waits for
-- one is told by these alone whether it, or a later one, was heard.
ALTER TABLE opus_tool_asks ADD COLUMN looks INTEGER NOT NULL DEFAULT 0;
ALTER TABLE opus_tool_asks ADD COLUMN heard INTEGER NOT NULL DEFAULT 0;
