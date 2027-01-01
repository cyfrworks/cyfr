-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- How often whom a program is signed in as may have become another: it was
-- changed, its folder was emptied, somebody left its terminal, or it said itself
-- that nobody is signed in. What was seen of it at one number says nothing of it
-- at the next.
ALTER TABLE opus_programs ADD COLUMN account_no INTEGER NOT NULL DEFAULT 0;
