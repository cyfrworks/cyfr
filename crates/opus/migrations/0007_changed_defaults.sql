-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What the person of a run had changed of its entry's defaults as it began,
-- as a JSON object: the run is held to that until it ends.
ALTER TABLE opus_runs ADD COLUMN changes TEXT;
