-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Stored model JSON has just one triangles key, in facts.
UPDATE canvas_assets
SET model = replace(model -> '$',
                    '"triangles":' || (model -> '$.facts.triangles'),
                    '"drawn":' || (2 * json_extract(model, '$.facts.triangles')))
WHERE model IS NOT NULL;
