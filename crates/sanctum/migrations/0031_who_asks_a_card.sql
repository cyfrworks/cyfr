-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Every version whose code asks a card, from the one that began to the one that
-- makes the call: each by its manifest and the tool it is, `/` between the two and a
-- space between two of them. A version that nobody chose has nothing behind its `/`.
-- A card that nothing but a person asks has none. A card that waits or was answered
-- says of one version alone that it asked, and stays so.
ALTER TABLE sanctum_cards ADD COLUMN code TEXT NOT NULL DEFAULT '';
UPDATE sanctum_cards SET code = manifest || '/' || coalesce(tool, '') WHERE manifest IS NOT NULL;
ALTER TABLE sanctum_cards DROP COLUMN manifest;
ALTER TABLE sanctum_cards DROP COLUMN tool;
