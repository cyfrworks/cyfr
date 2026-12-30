-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What something that is kept was made from is its `source_scopes`, a file and
-- one that is offered like anything else. `read_scopes` is what a run or a
-- turn has read so far.
ALTER TABLE opus_files RENAME COLUMN read_scopes TO source_scopes;
ALTER TABLE opus_file_offers RENAME COLUMN read_scopes TO source_scopes;

-- What a file is called, and where it is, was chosen from something as well.
-- That stays for as long as it is called so, whatever is written into it.
-- Whoever wrote a file from before gave it its name.
ALTER TABLE opus_files ADD COLUMN name_scopes TEXT NOT NULL DEFAULT '[]';
UPDATE opus_files SET name_scopes = source_scopes;

-- A file that was accepted is from the thread it was offered in.
ALTER TABLE opus_file_receipts ADD COLUMN source_scopes TEXT NOT NULL DEFAULT '[]';
