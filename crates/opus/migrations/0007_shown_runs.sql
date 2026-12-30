-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What a person is shown of a run beside how it ended. `input` is the
-- beginning of what its function was called with, as JSON, and `answered`
-- which case it returned, of a function that returns one of two.
ALTER TABLE opus_runs ADD COLUMN input TEXT;
ALTER TABLE opus_runs ADD COLUMN answered TEXT CHECK (answered IN ('ok', 'err'));
