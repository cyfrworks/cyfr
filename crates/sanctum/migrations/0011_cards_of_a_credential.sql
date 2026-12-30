-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What waits for leave to use a credential ends with it. A card that asked
-- about one says in `stood` how that stood: one of before says nothing there,
-- and what it allowed once is used no more.
CREATE INDEX sanctum_cards_by_entry ON sanctum_cards (entry)
    WHERE state IN ('open', 'left') AND entry IS NOT NULL;
