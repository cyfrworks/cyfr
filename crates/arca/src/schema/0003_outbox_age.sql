-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The oldest records of a kind, whatever place they were given: a clock may
-- have been set back since.
CREATE INDEX outbox_age ON outbox (kind, at);
