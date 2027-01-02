-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- A session on a computer that isn't its person's goes on while a page of it is
-- open, and never past this time. Every other has none.
ALTER TABLE sanctum_sessions ADD COLUMN at_latest INTEGER;
