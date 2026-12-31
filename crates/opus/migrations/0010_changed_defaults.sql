-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What the person of a run had changed of its entry's defaults as it began,
-- as a JSON object: the run is held to that until it ends.
ALTER TABLE opus_runs ADD COLUMN changes TEXT;

-- The digest of the bytes it runs. With that of its manifest it tells what
-- the run began with from anything made by the same name since.
ALTER TABLE opus_runs ADD COLUMN artifact TEXT;

-- The most bytes it may return, as its manifest said when it began: it ends
-- by that whatever became of its entry.
ALTER TABLE opus_runs ADD COLUMN most_output INTEGER;
