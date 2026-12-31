-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Where the disk of each athanor is that a Locus keeps, and what it was last
-- said to be. `node_id` is the node of the hosting group that the home was
-- given a place on for it, and none is the home's own Locus: one that keeps a
-- folder is looked for there alone. `disk_incarnation` is the disk's own
-- identity and `checkpoint_seq` the last checkpoint of the VM that has it, as
-- its Locus signed for them: none until one did. It goes with its athanor
-- (`opus.purge`).
CREATE TABLE opus_disks (
    athanor_id       TEXT NOT NULL PRIMARY KEY,
    node_id          TEXT,
    disk_incarnation TEXT,
    checkpoint_seq   INTEGER CHECK (checkpoint_seq >= 0),
    CHECK ((disk_incarnation IS NULL) = (checkpoint_seq IS NULL))
) STRICT;

-- Whatever a folder is kept in by now is with the home's own Locus: there was
-- no other.
INSERT INTO opus_disks (athanor_id) SELECT DISTINCT athanor_id FROM opus_folders;

-- The nodes that may have something which is nobody's any more: a folder that no
-- program keeps, or the disk of an athanor that was erased. It is owed its
-- removal until the node has none. It is not said whose it was. `rev` rises with
-- each that is left there: whoever had the node be rid of all it had by one `rev`
-- knows nothing of what was left since.
CREATE TABLE opus_disks_left (
    node_id TEXT    NOT NULL PRIMARY KEY,
    rev     INTEGER NOT NULL DEFAULT 1
) STRICT;
