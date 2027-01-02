-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- A delivery is known by what its sender calls it. What it said was kept beside
-- that by its digest, which nothing read.
ALTER TABLE opus_deliveries DROP COLUMN digest;
