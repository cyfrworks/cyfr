-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- How many bytes a version's row keeps beside its artifact: what it says of
-- itself, its WIT, its functions, its files and where it is from. Its person is
-- charged for them as for the artifact.
ALTER TABLE compendium_versions ADD COLUMN stored_bytes INTEGER NOT NULL DEFAULT 0;

UPDATE compendium_versions SET stored_bytes = octet_length(manifest)
    + octet_length(provenance)
    + coalesce(octet_length(wit), 0)
    + coalesce(octet_length(functions), 0)
    + coalesce(octet_length(scroll_files), 0);
