-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What something that is kept was made from is its `source_scopes`, a file and
-- one that is offered like anything else. `read_scopes` is what a run or a
-- turn has read so far.
ALTER TABLE opus_files RENAME COLUMN read_scopes TO source_scopes;
ALTER TABLE opus_file_offers RENAME COLUMN read_scopes TO source_scopes;

-- What a file is called was chosen from something as well, and so was what
-- each folder on its path is called: a list for each, the outermost first, which
-- ends its line, and none for `data/`. Either stays for as long as that is
-- called so, whatever is written into the file. Of a folder every file in it
-- says the same, for as long as there is one. Whoever wrote a file from before
-- gave it its name. Who named a folder from before nobody knows: it counts as
-- its person's.
ALTER TABLE opus_files ADD COLUMN name_scopes TEXT NOT NULL DEFAULT '[]';
ALTER TABLE opus_files ADD COLUMN folder_scopes TEXT NOT NULL DEFAULT '';
UPDATE opus_files SET name_scopes = source_scopes;
UPDATE opus_files SET folder_scopes = replace(
    printf('%.*c', length(folder) - length(replace(folder, '/', '')) - 1, '-'), '-', '[]
'
) WHERE folder <> 'data/';

-- A file that was accepted is from the thread it was offered in.
ALTER TABLE opus_file_receipts ADD COLUMN source_scopes TEXT NOT NULL DEFAULT '[]';
