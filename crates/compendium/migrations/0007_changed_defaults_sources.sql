-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What `changes` was written from, as a JSON list: every scope that the turn
-- which wrote it had read by then, and none for what a person wrote
-- themselves.
ALTER TABLE compendium_changes ADD COLUMN source_scopes TEXT NOT NULL DEFAULT '[]';

-- The names of the changed defaults that are addresses, as JSON lists: those
-- of the version that runs, or that ran last where none does, and those of any
-- version that could run as they were changed, which is all their person was
-- told of. None is known of what was changed before.
ALTER TABLE compendium_changes ADD COLUMN used_addresses TEXT NOT NULL DEFAULT '[]';
ALTER TABLE compendium_changes ADD COLUMN told_addresses TEXT NOT NULL DEFAULT '[]';
