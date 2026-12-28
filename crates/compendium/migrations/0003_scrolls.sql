-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- An entry may be a scroll. `scroll_files` is a scroll's: each of its files by
-- its path, with its size, its digest and whether it is run, so that nobody
-- reads its archive to tell what is in it.
ALTER TABLE compendium_versions ADD COLUMN scroll_files TEXT;

-- What its person changed of an entry's defaults, kept while none of its
-- versions runs: whichever they choose next has it again.
ALTER TABLE compendium_entries ADD COLUMN changes TEXT;
