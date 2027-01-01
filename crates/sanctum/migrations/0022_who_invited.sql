-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Who invited a person, for whoever came in by an invitation: the home tells
-- them whom to ask (`athanor.get`). An invitation itself is gone once it is
-- used.
ALTER TABLE sanctum_people ADD COLUMN invited_by TEXT REFERENCES sanctum_people (person_id);
