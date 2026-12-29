-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- An entry may be a scroll. `scroll_files` is a scroll's: each of its files by
-- its path, with its size, its digest and whether it is run, so that nobody
-- reads its archive to tell what is in it.
ALTER TABLE compendium_versions ADD COLUMN scroll_files TEXT;

-- What an entry leaves behind while none of its versions runs. `changes` is
-- what its person changed of the defaults, which whichever they choose next
-- has again. `activation_revision` is the revision its last activation stood
-- at: the next one goes on from it, so no two of an entry's are ever alike.
ALTER TABLE compendium_entries ADD COLUMN changes TEXT;
ALTER TABLE compendium_entries ADD COLUMN activation_revision INTEGER;
