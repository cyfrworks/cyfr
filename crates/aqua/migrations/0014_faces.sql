-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The face its person chose for one of their crew, as JSON: names of the
-- parts and colours a release ships, and no drawing. None is the face its
-- name has.
ALTER TABLE aqua_crew_revisions ADD COLUMN avatar TEXT;
