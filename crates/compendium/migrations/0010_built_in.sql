-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- How many reagents are built into a version, counted from its bytes as it is
-- stored. Of a version that is here already, its own build says it.
ALTER TABLE compendium_versions ADD COLUMN libraries INTEGER NOT NULL DEFAULT 0;
UPDATE compendium_versions
SET libraries = coalesce(json_array_length(provenance, '$.libraries'), 0);
