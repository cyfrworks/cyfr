-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Which of its accounts a program may be signed in to, as a number that is
-- given once: it has another from when it is changed, its folder is emptied, or
-- somebody comes to its terminal or leaves it. What was seen of it at one number
-- says nothing of it at the next.
ALTER TABLE opus_programs ADD COLUMN account_no INTEGER NOT NULL DEFAULT 0;
UPDATE opus_programs SET account_no = revision;
