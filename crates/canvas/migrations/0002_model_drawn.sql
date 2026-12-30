-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

UPDATE canvas_assets
SET model = json_set(json_remove(model, '$.facts.triangles'), '$.facts.drawn',
                     2 * json_extract(model, '$.facts.triangles'))
WHERE model IS NOT NULL;
