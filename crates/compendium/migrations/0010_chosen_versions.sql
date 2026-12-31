-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Every version that is or ever was the one its athanor runs, for as long as
-- its entry is there. What its person always allows its tool holds for these
-- and for no other. Of the versions that are here, the ones that run are known
-- to have been chosen.
CREATE TABLE compendium_chosen (
    athanor_id TEXT NOT NULL,
    entry      TEXT NOT NULL,
    version    TEXT NOT NULL,
    PRIMARY KEY (athanor_id, entry, version)
) STRICT;
INSERT INTO compendium_chosen (athanor_id, entry, version)
    SELECT athanor_id, entry, version FROM compendium_activations;

-- A version that was let in by a signature says by whose key. Of those that are
-- here it is not known: they are of no key there is, and so another tool than
-- one that is signed by a key, or by none.
UPDATE compendium_versions SET
    provenance = substr(provenance, 1, length(provenance) - 1)
        || ',"signer":"sha256:0000000000000000000000000000000000000000000000000000000000000000"}',
    stored_bytes = stored_bytes + length(
        ',"signer":"sha256:0000000000000000000000000000000000000000000000000000000000000000"')
    WHERE json_extract(provenance, '$.signature') IS NOT NULL;
