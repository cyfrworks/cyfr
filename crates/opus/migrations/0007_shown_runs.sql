-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What a person is shown of a run beside how it ended. `input` is the
-- beginning of what its function was called with, as JSON, `answered` which
-- case it returned, of a function that returns a `result`: `ok` or `err`, and
-- `thread_id` the thread of the turn it was started in, its own or that of
-- the run that asked for it. One of a turn has no `input`. No CHECK says any
-- of it, since adding one reads the whole table.
ALTER TABLE opus_runs ADD COLUMN input TEXT;
ALTER TABLE opus_runs ADD COLUMN answered TEXT;
ALTER TABLE opus_runs ADD COLUMN thread_id TEXT;
