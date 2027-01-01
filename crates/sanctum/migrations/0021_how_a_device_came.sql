-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- A device keeps the listener it last came by. Nobody knows it of one that was
-- let in before, until it comes again.
ALTER TABLE sanctum_devices ADD COLUMN ingress TEXT;
