-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- How many bytes a version's row keeps beside its artifact: what it says of
-- itself, its WIT, its functions, its files and where it is from. Its person is
-- charged for them as for the artifact.
ALTER TABLE compendium_versions ADD COLUMN stored_bytes INTEGER NOT NULL DEFAULT 0 CHECK (stored_bytes >= 0);

UPDATE compendium_versions SET stored_bytes = length(CAST(manifest AS BLOB))
    + length(CAST(provenance AS BLOB))
    + coalesce(length(CAST(wit AS BLOB)), 0)
    + coalesce(length(CAST(functions AS BLOB)), 0)
    + coalesce(length(CAST(scroll_files AS BLOB)), 0);
