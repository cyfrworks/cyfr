-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What `changes` was written from, as a JSON list: every scope that the turn
-- which wrote it had read by then, and none for what a person wrote
-- themselves.
ALTER TABLE compendium_changes ADD COLUMN source_scopes TEXT NOT NULL DEFAULT '[]';
