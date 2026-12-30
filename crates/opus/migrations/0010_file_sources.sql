-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What something that is kept was made from is its `source_scopes`, a file and
-- one that is offered like anything else. `read_scopes` is what a run or a
-- turn has read so far.
ALTER TABLE opus_files RENAME COLUMN read_scopes TO source_scopes;
ALTER TABLE opus_file_offers RENAME COLUMN read_scopes TO source_scopes;
