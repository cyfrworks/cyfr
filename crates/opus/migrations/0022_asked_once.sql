-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Whether a session is there for one question to its program, which its person
-- hears the answer of and never sees: it counts among those that the program may
-- have open, is listed nowhere, and goes as it ends.
ALTER TABLE opus_sessions ADD COLUMN once INTEGER NOT NULL DEFAULT 0;
